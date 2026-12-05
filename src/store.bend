import Base
import ./file_bytes.bend as F
import ./posix_store.bend as PS
import ./store_codec.bend as SC
import ./catalog_meta.bend as CM
import ./table.bend as T
import ./sql.bend as SQL

# Crash-safe transactional .benddb storage backed by native POSIX fsync(2),
# flock(2) on <path>.lock, atomic rename(2), unlink(2), and directory fsync.
# All pure framing, delta encoding, and WAL replay live in src/store_codec.bend.

def Entries() -> Data:
  SC.Entries

def Snapshot() -> Data:
  SC.Snapshot

def Id() -> Data:
  SC.Id

def Scan() -> Data:
  SC.Scan

def Frame() -> Data:
  SC.Frame

def Cursor() -> Data:
  SC.Cursor

def serialize(entries: Entries) -> F.Outcome(F.Bytes):
  SC.serialize(entries)

def scan(bytes: F.Bytes, cursor: SC.Cursor, wanted: SC.Id) -> F.Outcome(SC.Cursor):
  SC.scan(bytes, cursor, wanted)

def latest(cursor: SC.Cursor) -> F.Outcome(SC.Scan):
  SC.latest(cursor)

def record(base: U32, nonce: SC.Id, payload: F.Bytes) -> F.Bytes:
  SC.record(base, nonce, payload)

def checkpoint(target_rev: U32, nonce: SC.Id, payload: F.Bytes) -> F.Bytes:
  SC.checkpoint(target_rev, nonce, payload)

def delta_frame(base: U32, nonce: SC.Id, payload: F.Bytes) -> F.Bytes:
  SC.delta_frame(base, nonce, payload)

def compact_checkpoint(target_rev: U32, nonce: SC.Id, payload: F.Bytes) -> F.Bytes:
  SC.compact_checkpoint(target_rev, nonce, payload)

# --- Advisory POSIX flock(2) on <path>.lock ---

def lock_path(path: String) -> String:
  path ++ ".lock"

def run_locked(-R: Type, pair: File & F.Outcome(Unit), action: Unit -> IO(R), on_err: (U32 & String) -> R) -> IO(R):
  (lf, locked) = pair
  match locked:
    case Fail{err}:
      do IO<R>:
        File.close(lf)
        return on_err(err)
    case Done{_}:
      do IO<R>:
        res : R <- action(Unit{})
        PS.unlock_and_close(lf)
        return res

def open_write_lock(-R: Type, opened: F.Outcome(File), action: Unit -> IO(R), on_err: (U32 & String) -> R) -> IO(R):
  match opened:
    case Fail{err}: IO.pure(R, on_err(err))
    case Done{lf}:
      do IO<R>:
        pair : File & F.Outcome(Unit) <- PS.flock_ex(lf)
        run_locked(R, pair, action, on_err)

def with_write_lock(-R: Type, path: String, action: Unit -> IO(R), on_err: (U32 & String) -> R) -> IO(R):
  do IO<R>:
    opened : F.Outcome(File) <- File.open(lock_path(path), "a")
    open_write_lock(R, opened, action, on_err)

def run_read_locked(-R: Type, pair: File & F.Outcome(Unit), action: Unit -> IO(F.Outcome(R))) -> IO(F.Outcome(R)):
  (lf, locked) = pair
  match locked:
    case Fail{err}:
      do IO<F.Outcome(R)>:
        File.close(lf)
        return Fail{err}
    case Done{_}:
      do IO<F.Outcome(R)>:
        res : F.Outcome(R) <- action(Unit{})
        PS.unlock_and_close(lf)
        return res

# Readers take LOCK_SH when <path>.lock exists; if no lockfile exists (e.g. a
# read-only directory or legacy .benddb), read directly since frames are
# checksummed and checkpoints replace atomically via rename(2).
def open_read_lock(-R: Type, opened: F.Outcome(File), action: Unit -> IO(F.Outcome(R))) -> IO(F.Outcome(R)):
  match opened:
    case Fail{_}: action(Unit{})
    case Done{lf}:
      do IO<F.Outcome(R)>:
        pair : File & F.Outcome(Unit) <- PS.flock_sh(lf)
        run_read_locked(R, pair, action)

def with_read_lock(-R: Type, path: String, action: Unit -> IO(F.Outcome(R))) -> IO(F.Outcome(R)):
  do IO<F.Outcome(R)>:
    opened : F.Outcome(File) <- File.open(lock_path(path), "r")
    open_read_lock(R, opened, action)

# --- Incremental File Scanner ---

def scan_chunk(bytes: F.Outcome(F.Bytes), cursor: SC.Cursor, wanted: SC.Id) -> F.Outcome(Maybe<&2, SC.Cursor>):
  match bytes:
    case Fail{err}: Fail{err}
    case Done{Nil{}}: Done{None{}}
    case Done{xs}:
      do Result<&1, &1, U32 & String, Maybe<&2, SC.Cursor>>:
        next : SC.Cursor <- SC.scan(xs, cursor, wanted)
        return Some{next}

def after_chunk(step: F.Outcome(Maybe<&2, SC.Cursor>), file: File, cursor: SC.Cursor, more: File -> SC.Cursor -> IO(F.Outcome(SC.Scan))) -> IO(F.Outcome(SC.Scan)):
  match step:
    case Fail{err}: F.closed(SC.Scan, (file, Fail{err}))
    case Done{None{}}: F.closed(SC.Scan, (file, SC.latest(cursor)))
    case Done{Some{next}}: more(file, next)

def read_part(part: File & F.Outcome(F.Bytes), +cursor: SC.Cursor, +wanted: SC.Id, more: File -> SC.Cursor -> IO(F.Outcome(SC.Scan))) -> IO(F.Outcome(SC.Scan)):
  (file, bytes) = part
  after_chunk(scan_chunk(bytes, cursor, wanted), file, cursor, more)

def read_next(fuel: Nat, file: File, cursor: SC.Cursor, +wanted: SC.Id) -> IO(F.Outcome(SC.Scan)):
  match fuel:
    case 0n: F.closed(SC.Scan, (file, Fail{(T.err_overflow(), "database file exceeds scan limit")}))
    case 1n+rest:
      do IO<F.Outcome(SC.Scan)>:
        part : File & F.Outcome(F.Bytes) <- File.read_bytes(file, 32768)
        read_part(part, cursor, wanted, f => c => read_next(rest, f, c, wanted))

def scan_sized(file: File, size: F.Outcome(U32), wanted: SC.Id) -> IO(F.Outcome(SC.Scan)):
  match size:
    case Fail{err}: F.closed(SC.Scan, (file, Fail{err}))
    case Done{n}: read_next(64n+U32.to_nat(n), file, SC.initial_cursor(), wanted)

def scan_with_size(pair: File & F.Outcome(U32), wanted: SC.Id) -> IO(F.Outcome(SC.Scan)):
  (file, size) = pair
  scan_sized(file, size, wanted)

def scan_opened(opened: F.Outcome(File), wanted: SC.Id) -> IO(F.Outcome(SC.Scan)):
  match opened:
    case Fail{err}: IO.pure(F.Outcome(SC.Scan), Fail{err})
    case Done{file}:
      do IO<F.Outcome(SC.Scan)>:
        pair : File & F.Outcome(U32) <- File.size(file)
        scan_with_size(pair, wanted)

def scan_file_unlocked(path: String, id: SC.Id) -> IO(F.Outcome(SC.Scan)):
  do IO<F.Outcome(SC.Scan)>:
    opened : F.Outcome(File) <- File.open(path, "r")
    scan_opened(opened, id)

def scan_file(+path: String, id: SC.Id) -> IO(F.Outcome(SC.Scan)):
  with_read_lock(SC.Scan, path, _ => scan_file_unlocked(path, id))

def materialize_result(r: F.Outcome(SC.Scan)) -> F.Outcome(SC.Loaded):
  Result.bind(&1, &1, U32 & String, SC.Scan, SC.Loaded, r, SC.materialize)

def snapshot_result(r: F.Outcome(SC.Scan)) -> F.Outcome(SC.Snapshot):
  Result.bind(&1, &1, U32 & String, SC.Scan, SC.Snapshot, r, SC.snapshot)

def load_state(path: String) -> IO(F.Outcome(SC.Loaded)):
  do IO<F.Outcome(SC.Loaded)>:
    r : F.Outcome(SC.Scan) <- scan_file(path, SC.Id{0, 0})
    return materialize_result(r)

def load(path: String) -> IO(F.Outcome(SC.Snapshot)):
  do IO<F.Outcome(SC.Snapshot)>:
    r : F.Outcome(SC.Scan) <- scan_file(path, SC.Id{0, 0})
    return snapshot_result(r)

# --- Durable Transactional Commit (BDB4 Incremental WAL + BDB2 Legacy) ---

type Commit is Type:
  Saved{}
  Conflict{}
  Unwritten{error: U32 & String}
  Uncertain{nonce: SC.Id, reason: String}

def random_id(a: F.Outcome(U32), b: F.Outcome(U32)) -> F.Outcome(SC.Id):
  do Result<&1, &1, U32 & String, SC.Id>:
    x : U32 <- a
    y : U32 <- b
    return SC.Id{x, y}

def absent(written: F.Outcome(Unit)) -> Commit:
  match written:
    case Fail{err}: Unwritten{err}
    case Done{_}: Unwritten{(T.err_io(), "database append was interrupted")}

def verified(r: F.Outcome(SC.Scan), written: F.Outcome(Unit), base: U32, id: SC.Id) -> Commit:
  match r:
    case Fail{(_, message)}: Uncertain{id, message}
    case Done{SC.Scan{_, _, _, True{}, _}}: Saved{}
    case Done{SC.Scan{rev, _, _, False{}, _}}: Bool.pick(Commit, U32.is_eq(rev, base), absent(written), Conflict{})

def sync_dir_if_first(is_first: Bool, path: String) -> IO(F.Outcome(Unit)):
  match is_first:
    case True{}: PS.sync_parent(path)
    case False{}: IO.pure(F.Outcome(Unit), Done{Unit{}})

def after_dir_sync(res: F.Outcome(Unit), id: SC.Id) -> Commit:
  match res:
    case Done{_}: Saved{}
    case Fail{(_, msg)}: Uncertain{id, msg}

def after_write(written: F.Outcome(Unit), +path: String, +base: U32, +id: SC.Id) -> IO(Commit):
  match written:
    case Done{_}:
      do IO<Commit>:
        ds : F.Outcome(Unit) <- sync_dir_if_first(U32.is_zero(base), path)
        return after_dir_sync(ds, id)
    case Fail{err}:
      do IO<Commit>:
        r : F.Outcome(SC.Scan) <- scan_file_unlocked(path, id)
        return verified(r, Fail{err}, base, id)

def write_frame_opened(opened: F.Outcome(File), frame: F.Bytes, path: String, base: U32, id: SC.Id) -> IO(Commit):
  match opened:
    case Fail{err}: IO.pure(Commit, Unwritten{err})
    case Done{f}:
      do IO<Commit>:
        written : F.Outcome(Unit) <- PS.write_and_fsync(f, frame)
        after_write(written, path, base, id)

def append_checked(match_rev: Bool, +path: String, base: U32, id: SC.Id, frame: F.Bytes) -> IO(Commit):
  match match_rev:
    case False{}: IO.pure(Commit, Conflict{})
    case True{}:
      do IO<Commit>:
        opened : F.Outcome(File) <- File.open(path, "a")
        write_frame_opened(opened, frame, path, base, id)

def commit_after_scan(scanned: F.Outcome(SC.Scan), is_resume: Bool, path: String, +base: U32, +id: SC.Id, frame: F.Bytes) -> IO(Commit):
  match scanned:
    case Fail{(_, msg)}:
      match is_resume:
        case True{}: IO.pure(Commit, Uncertain{id, msg})
        case False{}: IO.pure(Commit, Unwritten{(T.err_io(), msg)})
    case Done{SC.Scan{_, _, _, True{}, _}}: IO.pure(Commit, Saved{})
    case Done{SC.Scan{rev, _, _, False{}, _}}:
      append_checked(U32.is_eq(rev, base), path, base, id, frame)

def locked_append(+path: String, base: U32, +id: SC.Id, frame: F.Bytes, is_resume: Bool) -> IO(Commit):
  do IO<Commit>:
    scanned : F.Outcome(SC.Scan) <- scan_file_unlocked(path, id)
    commit_after_scan(scanned, is_resume, path, base, id, frame)

# Verify target path is writable (creating empty file if absent) before taking
# <path>.lock so read-only files fail cleanly with EACCES without side effects.
def precheck_writable(opened: F.Outcome(File), +path: String, base: U32, id: SC.Id, frame: F.Bytes, is_resume: Bool) -> IO(Commit):
  match opened:
    case Fail{err}: IO.pure(Commit, Unwritten{err})
    case Done{f}:
      do IO<Commit>:
        File.close(f)
        with_write_lock(Commit, path, _ => locked_append(path, base, id, frame, is_resume), err => Unwritten{err})

def append_frame(frame_res: F.Outcome(F.Bytes), nonce: F.Outcome(SC.Id), +path: String, base: U32, is_resume: Bool) -> IO(Commit):
  match frame_res nonce:
    case Fail{err} _: IO.pure(Commit, Unwritten{err})
    case _ Fail{err}: IO.pure(Commit, Unwritten{err})
    case Done{frame} Done{id}:
      do IO<Commit>:
        opened : F.Outcome(File) <- File.open(path, "a")
        precheck_writable(opened, path, base, id, frame, is_resume)

def prepare_delta_frame(encoded: F.Outcome(F.Bytes), base: U32, id: SC.Id) -> F.Outcome(F.Bytes):
  match encoded:
    case Fail{err}: Fail{err}
    case Done{payload}: Done{SC.delta_frame(base, id, payload)}

def prepare_ipc_frame(encoded: F.Outcome(F.Bytes), base: U32, id: SC.Id) -> F.Outcome(F.Bytes):
  match encoded:
    case Fail{err}: Fail{err}
    case Done{payload}: Done{SC.record(base, id, payload)}

def append_prepared(encoded: F.Outcome(F.Bytes), nonce: F.Outcome(SC.Id), +path: String, +base: U32) -> IO(Commit):
  match nonce:
    case Fail{err}: IO.pure(Commit, Unwritten{err})
    case Done{+id}: append_frame(prepare_ipc_frame(encoded, base, id), Done{id}, path, base, False{})

def commit_deltas_with_nonce(encoded: F.Outcome(F.Bytes), nonce: F.Outcome(SC.Id), +path: String, +base: U32, is_resume: Bool) -> IO(Commit):
  match nonce:
    case Fail{err}: IO.pure(Commit, Unwritten{err})
    case Done{+id}: append_frame(prepare_delta_frame(encoded, base, id), Done{id}, path, base, is_resume)

def commit_deltas(path: String, base: U32, deltas: CM.Deltas) -> IO(Commit):
  do IO<Commit>:
    a : F.Outcome(U32) <- IO.random_u32()
    b : F.Outcome(U32) <- IO.random_u32()
    commit_deltas_with_nonce(SC.encode_deltas(deltas), random_id(a, b), path, base, False{})

def resume_deltas(+id: SC.Id, +path: String, +base: U32, deltas: CM.Deltas) -> IO(Commit):
  commit_deltas_with_nonce(SC.encode_deltas(deltas), Done{id}, path, base, True{})

def commit(path: String, base: U32, entries: Entries) -> IO(Commit):
  do IO<Commit>:
    a : F.Outcome(U32) <- IO.random_u32()
    b : F.Outcome(U32) <- IO.random_u32()
    append_prepared(SC.serialize(entries), random_id(a, b), path, base)

def resume(+id: SC.Id, +path: String, +base: U32, entries: Entries) -> IO(Commit):
  append_frame(prepare_ipc_frame(SC.serialize(entries), base, id), Done{id}, path, base, True{})

# --- Crash-Safe Atomic Compaction (VACUUM) via fsync + rename + fsync_dir ---

def cleanup_fail(-A: Type, tmp: String, err: U32 & String) -> IO(F.Outcome(A)):
  do IO<F.Outcome(A)>:
    PS.unlink_quiet(tmp)
    return Fail{err}

def after_dir_compact(res: F.Outcome(Unit), out: SC.Loaded) -> F.Outcome(SC.Loaded):
  match res:
    case Fail{err}: Fail{err}
    case Done{_}: Done{out}

def after_rename(renamed: F.Outcome(Unit), tmp: String, path: String, out: SC.Loaded) -> IO(F.Outcome(SC.Loaded)):
  match renamed:
    case Fail{err}: cleanup_fail(SC.Loaded, tmp, err)
    case Done{_}:
      do IO<F.Outcome(SC.Loaded)>:
        ds : F.Outcome(Unit) <- PS.sync_parent(path)
        return after_dir_compact(ds, out)

def after_compact_write(written: F.Outcome(Unit), +tmp: String, +path: String, out: SC.Loaded) -> IO(F.Outcome(SC.Loaded)):
  match written:
    case Fail{err}: cleanup_fail(SC.Loaded, tmp, err)
    case Done{_}:
      do IO<F.Outcome(SC.Loaded)>:
        renamed : F.Outcome(Unit) <- PS.rename(tmp, path)
        after_rename(renamed, tmp, path, out)

def write_compact_temp(opened: F.Outcome(File), frame: F.Bytes, tmp: String, path: String, out: SC.Loaded) -> IO(F.Outcome(SC.Loaded)):
  match opened:
    case Fail{err}: IO.pure(F.Outcome(SC.Loaded), Fail{err})
    case Done{f}:
      do IO<F.Outcome(SC.Loaded)>:
        written : F.Outcome(Unit) <- PS.write_and_fsync(f, frame)
        after_compact_write(written, tmp, path, out)

def compact_write_prepared(encoded: F.Outcome(F.Bytes), nonce: F.Outcome(SC.Id), +path: String, +next_rev: U32, state: SC.CatalogState) -> IO(F.Outcome(SC.Loaded)):
  match encoded nonce:
    case Fail{err} _: IO.pure(F.Outcome(SC.Loaded), Fail{err})
    case _ Fail{err}: IO.pure(F.Outcome(SC.Loaded), Fail{err})
    case Done{bytes} Done{SC.Id{+hi, +lo}}:
      +tmp = path ++ ".compact." ++ U32.hex(hi) ++ U32.hex(lo)
      frame = SC.compact_checkpoint(next_rev, SC.Id{hi, lo}, bytes)
      do IO<F.Outcome(SC.Loaded)>:
        opened : F.Outcome(File) <- File.open(tmp, "x")
        write_compact_temp(opened, frame, tmp, path, SC.Loaded{next_rev, state})

def compact_checked(overflow: Bool, path: String, revision: U32, +state: SC.CatalogState) -> IO(F.Outcome(SC.Loaded)):
  match overflow:
    case True{}: IO.pure(F.Outcome(SC.Loaded), Fail{(T.err_overflow(), "database revision limit exceeded")})
    case False{}:
      SC.CatalogState{entries, metas} = state
      do IO<F.Outcome(SC.Loaded)>:
        a : F.Outcome(U32) <- IO.random_u32()
        b : F.Outcome(U32) <- IO.random_u32()
        compact_write_prepared(SC.encode_catalog_compact(entries, metas), random_id(a, b), path, U32.inc(revision), state)

def compact_scanned_latest(loaded: F.Outcome(SC.Loaded), path: String) -> IO(F.Outcome(SC.Loaded)):
  match loaded:
    case Fail{err}: IO.pure(F.Outcome(SC.Loaded), Fail{err})
    case Done{SC.Loaded{+rev, state}}: compact_checked(U32.is_eq(rev, 4294967295), path, rev, state)

def compact_latest_locked(+path: String) -> IO(F.Outcome(SC.Loaded)):
  do IO<F.Outcome(SC.Loaded)>:
    r : F.Outcome(SC.Scan) <- scan_file_unlocked(path, SC.Id{0, 0})
    compact_scanned_latest(materialize_result(r), path)

def compact_latest_writable(opened: F.Outcome(File), +path: String) -> IO(F.Outcome(SC.Loaded)):
  match opened:
    case Fail{err}: IO.pure(F.Outcome(SC.Loaded), Fail{err})
    case Done{f}:
      do IO<F.Outcome(SC.Loaded)>:
        File.close(f)
        with_write_lock(F.Outcome(SC.Loaded), path, _ => compact_latest_locked(path), err => Fail{err})

# Race-free VACUUM: verifies writability, acquires LOCK_EX, materializes the
# latest committed state on disk, writes an fsync'd BDB5 checkpoint temp file,
# atomically renames it into place, and fsyncs the parent directory.
def compact_latest(+path: String) -> IO(F.Outcome(SC.Loaded)):
  do IO<F.Outcome(SC.Loaded)>:
    opened : F.Outcome(File) <- File.open(path, "r+")
    compact_latest_writable(opened, path)

def compact_loaded_explicit(scanned: F.Outcome(SC.Scan), path: String, entries: Entries, metas: CM.MetaList) -> IO(F.Outcome(SC.Loaded)):
  match scanned:
    case Fail{err}: IO.pure(F.Outcome(SC.Loaded), Fail{err})
    case Done{SC.Scan{+rev, _, _, _, _}}:
      compact_checked(U32.is_eq(rev, 4294967295), path, rev, SC.CatalogState{entries, metas})

def compact_explicit_locked(+path: String, entries: Entries, metas: CM.MetaList) -> IO(F.Outcome(SC.Loaded)):
  do IO<F.Outcome(SC.Loaded)>:
    r : F.Outcome(SC.Scan) <- scan_file_unlocked(path, SC.Id{0, 0})
    compact_loaded_explicit(r, path, entries, metas)

def compact_explicit_writable(opened: F.Outcome(File), +path: String, entries: Entries, metas: CM.MetaList) -> IO(F.Outcome(SC.Loaded)):
  match opened:
    case Fail{err}: IO.pure(F.Outcome(SC.Loaded), Fail{err})
    case Done{f}:
      do IO<F.Outcome(SC.Loaded)>:
        File.close(f)
        with_write_lock(F.Outcome(SC.Loaded), path, _ => compact_explicit_locked(path, entries, metas), err => Fail{err})

def loaded_to_snap(r: F.Outcome(SC.Loaded)) -> F.Outcome(SC.Snapshot):
  match r:
    case Fail{err}: Fail{err}
    case Done{SC.Loaded{rev, SC.CatalogState{entries, _}}}: Done{SC.Snapshot{rev, entries}}

def compact(+path: String, entries: Entries) -> IO(F.Outcome(SC.Snapshot)):
  do IO<F.Outcome(SC.Snapshot)>:
    opened : F.Outcome(File) <- File.open(path, "r+")
    r : F.Outcome(SC.Loaded) <- compact_explicit_writable(opened, path, entries, Nil{})
    return loaded_to_snap(r)
