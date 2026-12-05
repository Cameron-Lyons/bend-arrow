import Base
import ./file_bytes.bend as F
import ./arrow_layout.bend as L
import ./ipc_write.bend as Writer
import ./ipc_read.bend as Reader
import ./table.bend as T
import ./sql.bend as SQL

def Entries() -> Data:
  List<&2, SQL.Entry>

type Snapshot is Data:
  Snapshot{revision: U32, entries: Entries}

def pack(entries: Entries) -> F.Outcome(List<&2, List<&2, T.Cell>>):
  match entries:
    case Nil{}: Done{Nil{}}
    case SQL.Entry{name, t} <> tail:
      do Result<&1, &1, U32 & String, List<&2, List<&2, T.Cell>>>:
        blob : F.Bytes <- Writer.encode(t)
        rest : List<&2, List<&2, T.Cell>> <- pack(tail)
        return [T.Utf8{name}, T.Bytes{blob}] <> rest

def serialize(entries: Entries) -> F.Outcome(F.Bytes):
  do Result<&1, &1, U32 & String, F.Bytes>:
    rows : List<&2, List<&2, T.Cell>> <- pack(entries)
    Writer.encode(T.Table{[T.Column{"name", "VARCHAR"}, T.Column{"stream", "BLOB"}], rows})

def unpack(rows: List<&2, List<&2, T.Cell>>) -> F.Outcome(Entries):
  match rows:
    case Nil{}: Done{Nil{}}
    case (T.Utf8{name} <> T.Bytes{blob} <> Nil{}) <> tail:
      do Result<&1, &1, U32 & String, Entries>:
        table : T.Table <- Reader.decode(blob)
        rest : Entries <- unpack(tail)
        return SQL.Entry{name, table} <> rest
    case _: Fail{(T.err_inval(), "invalid Bend database catalog")}

# Each commit names the revision it was based on. Within an append-only file
# the first complete record for that revision wins, even across connections.
type Id is Data:
  Id{high: U32, low: U32}

type Scan is Data:
  Scan{revision: U32, payload: F.Bytes, accepted: Bool, recognized: Bool}

# Length and FNV-1a cover the base revision, nonce and payload together. A
# mixed or truncated frame is discarded before it can change the snapshot.
type Digest is Data:
  Digest{length: U32, hash: U32}

def digest(bytes: F.Bytes, length: U32, hash: U32) -> Digest:
  match bytes:
    case Nil{}: Digest{length, hash}
    case h <> t: digest(t, U32.inc(length), (U32.xor(hash, h) * 16777619 : U32))

def matches(d: Digest, size: U32, checksum: U32) -> Bool:
  Digest{n, h} = d
  U32.is_eq(n, size) && U32.is_eq(h, checksum)

def apply_record(body: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match body:
    case a <> b <> c <> d <> e <> f <> g <> h <> i <> j <> k <> l <> payload:
      Scan{+rev, prior, +seen, _} = old
      Id{high, low} = wanted
      mine = U32.is_eq(L.le32_word(e, f, g, h), high) && U32.is_eq(L.le32_word(i, j, k, l), low)
      fresh = U32.is_eq(rev, L.le32_word(a, b, c, d))
      Bool.pick(Scan, fresh, Scan{U32.inc(rev), payload, seen || mine, True{}}, Scan{rev, prior, seen, True{}})
    case _: old

def apply_checkpoint(body: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match body:
    case a <> b <> c <> d <> e <> f <> g <> h <> i <> j <> k <> l <> payload:
      Scan{+rev, prior, +seen, _} = old
      Id{high, low} = wanted
      +target = L.le32_word(a, b, c, d)
      mine = U32.is_eq(L.le32_word(e, f, g, h), high) && U32.is_eq(L.le32_word(i, j, k, l), low)
      fresh = U32.is_zero(rev) && U32.is_ne(target, 0)
      Bool.pick(Scan, fresh, Scan{target, payload, seen || mine, True{}}, Scan{rev, prior, seen, True{}})
    case _: old

def identified(s: Scan) -> Scan:
  Scan{rev, payload, mine, _} = s
  Scan{rev, payload, mine, True{}}

def accept_v2(ok: Bool, body: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match ok:
    case True{}: apply_record(body, old, wanted)
    case False{}: identified(old)

def accept_v3(ok: Bool, body: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match ok:
    case True{}: apply_checkpoint(body, old, wanted)
    case False{}: identified(old)

def accept_checked(is_v3: Bool, ok: Bool, body: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match is_v3:
    case True{}: accept_v3(ok, body, old, wanted)
    case False{}: accept_v2(ok, body, old, wanted)

def accept_v23(is_v3: Bool, rest: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match rest:
    case a <> b <> c <> d <> e <> f <> g <> h <> +body:
      ok = matches(digest(body, 0, 2166136261), L.le32_word(a, b, c, d), L.le32_word(e, f, g, h))
      accept_checked(is_v3, ok, body, old, wanted)
    case _: identified(old)

def accept_ver(is_v1: Bool, is_v2: Bool, is_v3: Bool, rest: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match is_v1 is_v2 is_v3:
    case True{} _ _: apply_record(rest, identified(old), wanted)
    case _ True{} _: accept_v23(False{}, rest, old, wanted)
    case _ _ True{}: accept_v23(True{}, rest, old, wanted)
    case _ _ _: old

def accept_magic(ok: Bool, +ver: U32, rest: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match ok:
    case True{}: accept_ver(U32.is_eq(ver, 49), U32.is_eq(ver, 50), U32.is_eq(ver, 51), rest, old, wanted)
    case False{}: old

def accept(bytes: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match bytes:
    case a <> b <> c <> ver <> rest:
      accept_magic(U32.is_eq(a, 66) && U32.is_eq(b, 68) && U32.is_eq(c, 66), ver, rest, old, wanted)
    case _: old

type Frame is Data:
  Start{}
  Between{}
  InFrame{reversed: F.Bytes}
  Escaped{reversed: F.Bytes}

# A start marker abandons the previous partial record. Between frames any
# remaining suffix of an interrupted append is discarded.
type Cursor is Data:
  Cursor{frame: Frame, snapshot: Scan}

def valid_version(+v: U32) -> Bool:
  U32.is_eq(v, 49) || U32.is_eq(v, 50) || U32.is_eq(v, 51)

def has_magic(bytes: F.Bytes) -> Bool:
  match bytes:
    case a <> b <> c <> v <> _: U32.is_eq(a, 66) && U32.is_eq(b, 68) && U32.is_eq(c, 66) && valid_version(v)
    case _: False{}

# Remember the file signature even when no complete commit has survived yet.
def abandoned(frame: Frame, +prior: Scan) -> Scan:
  match frame prior:
    case _ Scan{_, _, _, True{}}: prior
    case InFrame{acc} _: Bool.pick(Scan, has_magic(List.reverse(&2, U32, acc)), identified(prior), prior)
    case Escaped{acc} _: Bool.pick(Scan, has_magic(List.reverse(&2, U32, acc)), identified(prior), prior)
    case _ _: prior

# Carry the frame and snapshot through each chunk. Allocate a cursor only
# when handing the scan back to the file reader.
def scan_bytes(bytes: F.Bytes, frame: Frame, prior: Scan, +wanted: Id) -> F.Outcome(Cursor):
  match bytes frame:
    case Nil{} f: Done{Cursor{f, prior}}
    case 255 <> t f: scan_bytes(t, InFrame{Nil{}}, abandoned(f, prior), wanted)
    case _ Start{}: Fail{(T.err_inval(), "unrecognized database file")}
    case _ <> t Between{}: scan_bytes(t, Between{}, prior, wanted)
    case +h <> t Escaped{acc}:
      next = Bool.pick(Frame, U32.is_le(h, 2), InFrame{(253 + h : U32) <> acc}, Between{})
      scan_bytes(t, next, prior, wanted)
    case 253 <> t InFrame{acc}: scan_bytes(t, Escaped{acc}, prior, wanted)
    case 254 <> t InFrame{acc}:
      scan_bytes(t, Between{}, accept(List.reverse(&2, U32, acc), prior, wanted), wanted)
    case h <> t InFrame{acc}: scan_bytes(t, InFrame{h <> acc}, prior, wanted)

def scan(bytes: F.Bytes, cursor: Cursor, wanted: Id) -> F.Outcome(Cursor):
  Cursor{frame, prior} = cursor
  scan_bytes(bytes, frame, prior, wanted)

def escape_rev(bytes: F.Bytes, acc: F.Bytes) -> F.Bytes:
  match bytes:
    case Nil{}: acc
    case 253 <> tail: escape_rev(tail, 0 <> 253 <> acc)
    case 254 <> tail: escape_rev(tail, 1 <> 253 <> acc)
    case 255 <> tail: escape_rev(tail, 2 <> 253 <> acc)
    case byte <> tail: escape_rev(tail, byte <> acc)

def escape_and_digest(bytes: F.Bytes, length: U32, hash: U32, acc: F.Bytes) -> Digest & F.Bytes:
  match bytes:
    case Nil{}: (Digest{length, hash}, acc)
    case 253 <> tail: escape_and_digest(tail, U32.inc(length), (U32.xor(hash, 253) * 16777619 : U32), 0 <> 253 <> acc)
    case 254 <> tail: escape_and_digest(tail, U32.inc(length), (U32.xor(hash, 254) * 16777619 : U32), 1 <> 253 <> acc)
    case 255 <> tail: escape_and_digest(tail, U32.inc(length), (U32.xor(hash, 255) * 16777619 : U32), 2 <> 253 <> acc)
    case +byte <> tail: escape_and_digest(tail, U32.inc(length), (U32.xor(hash, byte) * 16777619 : U32), byte <> acc)

def finish_framed(version_byte: U32, result: Digest & F.Bytes) -> F.Bytes:
  (Digest{n, h}, escaped_rev) = result
  prefix_rev = escape_rev(L.u32(h), escape_rev(L.u32(n), version_byte <> 66 <> 68 <> 66 <> 255 <> Nil{}))
  prefix = List.reverse(&2, U32, prefix_rev)
  body_escaped = List.reverse(&2, U32, 254 <> escaped_rev)
  List.append(&2, U32, prefix, body_escaped)

def record(base: U32, nonce: Id, payload: F.Bytes) -> F.Bytes:
  Id{hi, lo} = nonce
  header_and_body = List.concat(&2, U32, [L.u32(base), L.u32(hi), L.u32(lo), payload])
  finish_framed(50, escape_and_digest(header_and_body, 0, 2166136261, Nil{}))

def checkpoint(target_rev: U32, nonce: Id, payload: F.Bytes) -> F.Bytes:
  Id{hi, lo} = nonce
  header_and_body = List.concat(&2, U32, [L.u32(target_rev), L.u32(hi), L.u32(lo), payload])
  finish_framed(51, escape_and_digest(header_and_body, 0, 2166136261, Nil{}))

def partial_header(prefix: F.Bytes) -> Bool:
  match prefix:
    case Nil{}: True{}
    case a <> Nil{}: U32.is_eq(a, 66)
    case a <> b <> Nil{}: U32.is_eq(a, 66) && U32.is_eq(b, 68)
    case a <> b <> c <> Nil{}: U32.is_eq(a, 66) && U32.is_eq(b, 68) && U32.is_eq(c, 66)
    case a <> b <> c <> v <> _: U32.is_eq(a, 66) && U32.is_eq(b, 68) && U32.is_eq(c, 66) && valid_version(v)

def recognizable(f: Frame) -> Bool:
  match f:
    case Start{}: True{}
    case InFrame{acc}: partial_header(List.reverse(&2, U32, acc))
    case Escaped{acc}: partial_header(List.reverse(&2, U32, acc))
    case Between{}: False{}

def latest(cursor: Cursor) -> F.Outcome(Scan):
  match cursor:
    case Cursor{f, Scan{0, p, seen, False{}}}:
      Bool.pick(F.Outcome(Scan), recognizable(f), Done{Scan{0, p, seen, False{}}}, Fail{(T.err_inval(), "unrecognized or damaged database")})
    case Cursor{_, result}: Done{result}

# Scan incrementally. Only the current record and the latest accepted snapshot
# need to be kept, regardless of the total length of the append log.
def scan_chunk(bytes: F.Outcome(F.Bytes), cursor: Cursor, wanted: Id) -> F.Outcome(Maybe<&2, Cursor>):
  match bytes:
    case Fail{err}: Fail{err}
    case Done{Nil{}}: Done{None{}}
    case Done{xs}:
      do Result<&1, &1, U32 & String, Maybe<&2, Cursor>>:
        next : Cursor <- scan(xs, cursor, wanted)
        return Some{next}

def after_chunk(step: F.Outcome(Maybe<&2, Cursor>), file: File, cursor: Cursor, more: File -> Cursor -> IO(F.Outcome(Scan))) -> IO(F.Outcome(Scan)):
  match step:
    case Fail{err}: F.closed(Scan, (file, Fail{err}))
    case Done{None{}}: F.closed(Scan, (file, latest(cursor)))
    case Done{Some{next}}: more(file, next)

def read_part(part: File & F.Outcome(F.Bytes), +cursor: Cursor, +wanted: Id, more: File -> Cursor -> IO(F.Outcome(Scan))) -> IO(F.Outcome(Scan)):
  (file, bytes) = part
  after_chunk(scan_chunk(bytes, cursor, wanted), file, cursor, more)

def read_next(fuel: Nat, file: File, cursor: Cursor, +wanted: Id) -> IO(F.Outcome(Scan)):
  match fuel:
    case 0n: F.closed(Scan, (file, Fail{(T.err_overflow(), "database file exceeds scan limit")}))
    case 1n+rest:
      do IO<F.Outcome(Scan)>:
        part : File & F.Outcome(F.Bytes) <- File.read_bytes(file, 32768)
        read_part(part, cursor, wanted, f => c => read_next(rest, f, c, wanted))

def scan_sized(file: File, size: F.Outcome(U32), wanted: Id) -> IO(F.Outcome(Scan)):
  match size:
    case Fail{err}: F.closed(Scan, (file, Fail{err}))
    case Done{n}: read_next(64n+U32.to_nat(n), file, Cursor{Start{}, Scan{0, Nil{}, False{}, False{}}}, wanted)

def scan_with_size(pair: File & F.Outcome(U32), wanted: Id) -> IO(F.Outcome(Scan)):
  (file, size) = pair
  scan_sized(file, size, wanted)

def scan_opened(opened: F.Outcome(File), wanted: Id) -> IO(F.Outcome(Scan)):
  match opened:
    case Fail{err}: IO.pure(F.Outcome(Scan), Fail{err})
    case Done{file}:
      do IO<F.Outcome(Scan)>:
        pair : File & F.Outcome(U32) <- File.size(file)
        scan_with_size(pair, wanted)

def scan_file(path: String, id: Id) -> IO(F.Outcome(Scan)):
  do IO<F.Outcome(Scan)>:
    opened : F.Outcome(File) <- File.open(path, "r")
    scan_opened(opened, id)

def unpack_catalog(t: T.Table) -> F.Outcome(Entries):
  match t:
    case T.Table{T.Column{"name", "VARCHAR"} <> T.Column{"stream", "BLOB"} <> Nil{}, rows}: unpack(rows)
    case _: Fail{(T.err_inval(), "unexpected Bend database schema")}

def snapshot(s: Scan) -> F.Outcome(Snapshot):
  match s:
    case Scan{0, _, _, _}: Done{Snapshot{0, Nil{}}}
    case Scan{rev, bytes, _, _}:
      do Result<&1, &1, U32 & String, Snapshot>:
        t : T.Table <- Reader.decode(bytes)
        entries : Entries <- unpack_catalog(t)
        return Snapshot{rev, entries}

def loaded(r: F.Outcome(Scan)) -> F.Outcome(Snapshot):
  Result.bind(&1, &1, U32 & String, Scan, Snapshot, r, snapshot)

def load(path: String) -> IO(F.Outcome(Snapshot)):
  do IO<F.Outcome(Snapshot)>:
    r : F.Outcome(Scan) <- scan_file(path, Id{0, 0})
    return loaded(r)

type Commit is Type:
  Saved{}
  Conflict{}
  Unwritten{error: U32 & String}
  Uncertain{nonce: Id, reason: String}

def absent(written: F.Outcome(Unit)) -> Commit:
  match written:
    case Fail{err}: Unwritten{err}
    case Done{_}: Unwritten{(T.err_io(), "database append was interrupted")}

def verified(r: F.Outcome(Scan), written: F.Outcome(Unit), base: U32, id: Id) -> Commit:
  match r:
    case Fail{(_, message)}: Uncertain{id, message}
    case Done{Scan{_, _, True{}, _}}: Saved{}
    case Done{Scan{rev, _, False{}, _}}: Bool.pick(Commit, U32.is_eq(rev, base), absent(written), Conflict{})

def verify_again(r: F.Outcome(Scan), written: F.Outcome(Unit), path: String, base: U32, +id: Id) -> IO(Commit):
  match r:
    case Fail{_}:
      do IO<Commit>:
        retry : F.Outcome(Scan) <- scan_file(path, id)
        return verified(retry, written, base, id)
    case ok: IO.pure(Commit, verified(ok, written, base, id))

def verify_path(written: F.Outcome(Unit), +path: String, +base: U32, +id: Id) -> IO(Commit):
  do IO<Commit>:
    r : F.Outcome(Scan) <- scan_file(path, id)
    verify_again(r, written, path, base, id)

def append_opened(opened: F.Outcome(File), bytes: F.Bytes, path: String, +base: U32, +id: Id) -> IO(Commit):
  match opened:
    case Fail{err}: IO.pure(Commit, Unwritten{err})
    case Done{f}:
      do IO<Commit>:
        written : F.Outcome(Unit) <- F.write_opened(Done{f}, record(base, id, bytes))
        verify_path(written, path, base, id)

def append_prepared(encoded: F.Outcome(F.Bytes), nonce: F.Outcome(Id), +path: String, base: U32) -> IO(Commit):
  match encoded nonce:
    case Fail{err} _: IO.pure(Commit, Unwritten{err})
    case _ Fail{err}: IO.pure(Commit, Unwritten{err})
    case Done{bytes} Done{id}:
      do IO<Commit>:
        opened : F.Outcome(File) <- File.open(path, "a")
        append_opened(opened, bytes, path, base, id)

def random_id(a: F.Outcome(U32), b: F.Outcome(U32)) -> F.Outcome(Id):
  do Result<&1, &1, U32 & String, Id>:
    x : U32 <- a
    y : U32 <- b
    return Id{x, y}

def commit(path: String, base: U32, entries: Entries) -> IO(Commit):
  do IO<Commit>:
    a : F.Outcome(U32) <- IO.random_u32()
    b : F.Outcome(U32) <- IO.random_u32()
    append_prepared(serialize(entries), random_id(a, b), path, base)

def resume_retry(retry: Bool, id: Id, path: String, base: U32, entries: Entries) -> IO(Commit):
  match retry:
    case True{}: append_prepared(serialize(entries), Done{id}, path, base)
    case False{}: IO.pure(Commit, Conflict{})

def resume_after(r: F.Outcome(Scan), id: Id, path: String, +base: U32, entries: Entries) -> IO(Commit):
  match r:
    case Fail{(_, message)}: IO.pure(Commit, Uncertain{id, message})
    case Done{Scan{_, _, True{}, _}}: IO.pure(Commit, Saved{})
    case Done{Scan{rev, _, False{}, _}}:
      resume_retry(U32.is_eq(rev, base), id, path, base, entries)

def resume(+id: Id, +path: String, +base: U32, entries: Entries) -> IO(Commit):
  do IO<Commit>:
    r : F.Outcome(Scan) <- scan_file(path, id)
    resume_after(r, id, path, base, entries)

# Bend 2.0.40 Base.File exposes open/read/write/size/close without File.rename,
# File.remove, or File.sync. Compaction writes a single BDB3 checkpoint frame to
# an exclusively created sibling temp file, closes it, and atomically replaces
# the target via same-directory mv -f -- (rename(2)), cleaning up via rm -f --
# on error. Durability across sudden power loss depends on OS writeback.
def remove_temp(tmp: String) -> IO(Unit):
  do IO<Unit>:
    _ : Result<&1, &1, U32 & String, U32 & (String & String)> <- Process.run("rm", ["-f", "--", tmp], "", 4096, 10000)
    return Unit{}

def cleanup_fail(-A: Type, tmp: String, err: U32 & String) -> IO(F.Outcome(A)):
  do IO<F.Outcome(A)>:
    remove_temp(tmp)
    return Fail{err}

def rename_status(r: Result<&1, &1, U32 & String, U32 & (String & String)>, tmp: String, next_rev: U32) -> IO(F.Outcome(U32)):
  match r:
    case Done{Tuple{0, _}}: IO.pure(F.Outcome(U32), Done{next_rev})
    case Done{Tuple{_, Tuple{_, stderr}}}:
      cleanup_fail(U32, tmp, (T.err_io(), "failed to replace database file during compaction: " ++ stderr))
    case Fail{err}: cleanup_fail(U32, tmp, err)

def replace_file(+tmp: String, path: String, next_rev: U32) -> IO(F.Outcome(U32)):
  do IO<F.Outcome(U32)>:
    r : Result<&1, &1, U32 & String, U32 & (String & String)> <- Process.run("mv", ["-f", "--", tmp, path], "", 4096, 30000)
    rename_status(r, tmp, next_rev)

def compact_after_write(written: F.Outcome(Unit), tmp: String, path: String, next_rev: U32) -> IO(F.Outcome(U32)):
  match written:
    case Fail{err}: cleanup_fail(U32, tmp, err)
    case Done{_}: replace_file(tmp, path, next_rev)

def compact_write_opened(opened: F.Outcome(File), frame: F.Bytes, +tmp: String, path: String, next_rev: U32) -> IO(F.Outcome(U32)):
  match opened:
    case Fail{err}: IO.pure(F.Outcome(U32), Fail{err})
    case Done{f}:
      do IO<F.Outcome(U32)>:
        written : F.Outcome(Unit) <- F.write_opened(Done{f}, frame)
        compact_after_write(written, tmp, path, next_rev)

def compact_prepared(encoded: F.Outcome(F.Bytes), nonce: F.Outcome(Id), +path: String, +next_rev: U32) -> IO(F.Outcome(U32)):
  match encoded nonce:
    case Fail{err} _: IO.pure(F.Outcome(U32), Fail{err})
    case _ Fail{err}: IO.pure(F.Outcome(U32), Fail{err})
    case Done{bytes} Done{Id{+hi, +lo}}:
      +tmp = path ++ ".compact." ++ U32.hex(hi) ++ U32.hex(lo)
      frame = checkpoint(next_rev, Id{hi, lo}, bytes)
      do IO<F.Outcome(U32)>:
        opened : F.Outcome(File) <- File.open(tmp, "x")
        compact_write_opened(opened, frame, tmp, path, next_rev)

def compact_writable(opened: F.Outcome(File), path: String, next_rev: U32, entries: Entries) -> IO(F.Outcome(U32)):
  match opened:
    case Fail{err}: IO.pure(F.Outcome(U32), Fail{err})
    case Done{f}:
      do IO<F.Outcome(U32)>:
        File.close(f)
        a : F.Outcome(U32) <- IO.random_u32()
        b : F.Outcome(U32) <- IO.random_u32()
        compact_prepared(serialize(entries), random_id(a, b), path, next_rev)

def compact_checked(overflow: Bool, +path: String, revision: U32, entries: Entries) -> IO(F.Outcome(U32)):
  match overflow:
    case True{}: IO.pure(F.Outcome(U32), Fail{(T.err_overflow(), "database revision limit exceeded")})
    case False{}:
      do IO<F.Outcome(U32)>:
        opened : F.Outcome(File) <- File.open(path, "r+")
        compact_writable(opened, path, U32.inc(revision), entries)

def compact_at(+path: String, +revision: U32, entries: Entries) -> IO(F.Outcome(U32)):
  compact_checked(U32.is_eq(revision, 4294967295), path, revision, entries)

def compact_done(r: F.Outcome(U32), entries: Entries) -> F.Outcome(Snapshot):
  match r:
    case Fail{err}: Fail{err}
    case Done{rev}: Done{Snapshot{rev, entries}}

def compact_loaded(path: String, snap: F.Outcome(Snapshot), +entries: Entries) -> IO(F.Outcome(Snapshot)):
  match snap:
    case Fail{err}: IO.pure(F.Outcome(Snapshot), Fail{err})
    case Done{Snapshot{rev, _}}:
      do IO<F.Outcome(Snapshot)>:
        r : F.Outcome(U32) <- compact_at(path, rev, entries)
        return compact_done(r, entries)

def compact(+path: String, entries: Entries) -> IO(F.Outcome(Snapshot)):
  do IO<F.Outcome(Snapshot)>:
    snap : F.Outcome(Snapshot) <- load(path)
    compact_loaded(path, snap, entries)
