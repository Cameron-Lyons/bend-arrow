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
    case _: Fail{(22, "invalid Bend database catalog")}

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

def identified(s: Scan) -> Scan:
  Scan{rev, payload, mine, _} = s
  Scan{rev, payload, mine, True{}}

def accept_v2(ok: Bool, body: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match ok:
    case True{}: apply_record(body, old, wanted)
    case False{}: identified(old)

def accept(bytes: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match bytes:
    case 66 <> 68 <> 66 <> 50 <> a <> b <> c <> d <> e <> f <> g <> h <> +body:
      ok = matches(digest(body, 0, 2166136261), L.le32_word(a, b, c, d), L.le32_word(e, f, g, h))
      accept_v2(ok, body, old, wanted)
    # Read complete records from the original framing.
    case 66 <> 68 <> 66 <> 49 <> body: apply_record(body, identified(old), wanted)
    case 66 <> 68 <> 66 <> 50 <> _: identified(old)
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

def has_magic(bytes: F.Bytes) -> Bool:
  match bytes:
    case 66 <> 68 <> 66 <> 49 <> _: True{}
    case 66 <> 68 <> 66 <> 50 <> _: True{}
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
    case _ Start{}: Fail{(22, "unrecognized database file")}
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

def finish_record(result: Digest & F.Bytes) -> F.Bytes:
  (Digest{n, h}, escaped_rev) = result
  prefix_rev = escape_rev(L.u32(h), escape_rev(L.u32(n), 50 <> 66 <> 68 <> 66 <> 255 <> Nil{}))
  prefix = List.reverse(&2, U32, prefix_rev)
  body_escaped = List.reverse(&2, U32, 254 <> escaped_rev)
  List.append(&2, U32, prefix, body_escaped)

def record(base: U32, nonce: Id, payload: F.Bytes) -> F.Bytes:
  Id{hi, lo} = nonce
  header_and_body = List.concat(&2, U32, [L.u32(base), L.u32(hi), L.u32(lo), payload])
  finish_record(escape_and_digest(header_and_body, 0, 2166136261, Nil{}))

def partial_header(prefix: F.Bytes) -> Bool:
  match prefix:
    case Nil{}: True{}
    case 66 <> Nil{}: True{}
    case 66 <> 68 <> Nil{}: True{}
    case 66 <> 68 <> 66 <> Nil{}: True{}
    case 66 <> 68 <> 66 <> 49 <> _: True{}
    case 66 <> 68 <> 66 <> 50 <> _: True{}
    case _: False{}

def recognizable(f: Frame) -> Bool:
  match f:
    case Start{}: True{}
    case InFrame{acc}: partial_header(List.reverse(&2, U32, acc))
    case Escaped{acc}: partial_header(List.reverse(&2, U32, acc))
    case Between{}: False{}

def latest(cursor: Cursor) -> F.Outcome(Scan):
  match cursor:
    case Cursor{f, Scan{0, p, seen, False{}}}:
      Bool.pick(F.Outcome(Scan), recognizable(f), Done{Scan{0, p, seen, False{}}}, Fail{(22, "unrecognized or damaged database")})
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
    case 0n: F.closed(Scan, (file, Fail{(75, "database file exceeds scan limit")}))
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
    case _: Fail{(22, "unexpected Bend database schema")}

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
    case Done{_}: Unwritten{(5, "database append was interrupted")}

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
