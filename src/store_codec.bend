import Base
import ./file_bytes.bend as F
import ./arrow_layout.bend as L
import ./ipc_write.bend as Writer
import ./ipc_read.bend as Reader
import ./table.bend as T
import ./utf8.bend as Utf8
import ./sql.bend as SQL
import ./catalog_meta.bend as CM

# Pure .benddb WAL & checkpoint framing, compact binary delta/snapshot codec,
# and deterministic WAL replay engine. Zero foreign effects.
# All integer dispatch uses Bool comparisons or small ADTs (no flat U32 match
# tables) to keep Bend's compiler memory and stack usage minimal.
#
# Frame versions:
#   BDB1 (49): legacy v1 full-snapshot Arrow IPC frame
#   BDB2 (50): legacy v2 FNV-1a checksummed full-snapshot Arrow IPC frame
#   BDB3 (51): legacy v3 FNV-1a checksummed Arrow IPC checkpoint frame
#   BDB4 (52): v4 FNV-1a checksummed incremental WAL delta frame
#   BDB5 (53): v5 FNV-1a checksummed compact binary checkpoint frame (with constraints)

def Entries() -> Data:
  List<&2, SQL.Entry>

type CatalogState is Data:
  CatalogState{entries: Entries, metas: CM.MetaList}

type Loaded is Data:
  Loaded{revision: U32, state: CatalogState}

type Snapshot is Data:
  Snapshot{revision: U32, entries: Entries}

# --- Legacy Arrow IPC Catalog Serialization (BDB1/BDB2/BDB3) ---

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

def unpack_catalog(t: T.Table) -> F.Outcome(Entries):
  match t:
    case T.Table{T.Column{n1, k1} <> T.Column{n2, k2} <> Nil{}, rows}:
      ok = String.eq(n1, "name") && String.eq(k1, "VARCHAR") && String.eq(n2, "stream") && String.eq(k2, "BLOB")
      Bool.pick(F.Outcome(Entries), ok, unpack(rows), Fail{(T.err_inval(), "unexpected Bend database schema")})
    case _: Fail{(T.err_inval(), "unexpected Bend database schema")}

# --- Frame Checksum, Escaping & Scanner ---

type Id is Data:
  Id{high: U32, low: U32}

type BaseKind is Data:
  BaseEmpty{}
  BaseIpc{payload: F.Bytes}
  BaseCompact{payload: F.Bytes}

type Scan is Data:
  Scan{revision: U32, base: BaseKind, deltas_rev: List<&2, F.Bytes>, accepted: Bool, recognized: Bool}

type Digest is Data:
  Digest{length: U32, hash: U32}

def digest(bytes: F.Bytes, length: U32, hash: U32) -> Digest:
  match bytes:
    case Nil{}: Digest{length, hash}
    case h <> t: digest(t, U32.inc(length), (U32.xor(hash, h) * 16777619 : U32))

def matches(d: Digest, size: U32, checksum: U32) -> Bool:
  Digest{n, h} = d
  U32.is_eq(n, size) && U32.is_eq(h, checksum)

def identified(s: Scan) -> Scan:
  Scan{rev, base, ds, mine, _} = s
  Scan{rev, base, ds, mine, True{}}

def apply_ipc_record(body: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match body:
    case a <> b <> c <> d <> e <> f <> g <> h <> i <> j <> k <> l <> payload:
      Scan{+rev, base, ds, +seen, _} = old
      Id{high, low} = wanted
      mine = U32.is_eq(L.le32_word(e, f, g, h), high) && U32.is_eq(L.le32_word(i, j, k, l), low)
      fresh = U32.is_eq(rev, L.le32_word(a, b, c, d))
      Bool.pick(Scan, fresh, Scan{U32.inc(rev), BaseIpc{payload}, Nil{}, seen || mine, True{}}, Scan{rev, base, ds, seen, True{}})
    case _: old

def apply_checkpoint(is_compact: Bool, body: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match body:
    case a <> b <> c <> d <> e <> f <> g <> h <> i <> j <> k <> l <> +payload:
      Scan{+rev, base, ds, +seen, _} = old
      Id{high, low} = wanted
      +target = L.le32_word(a, b, c, d)
      mine = U32.is_eq(L.le32_word(e, f, g, h), high) && U32.is_eq(L.le32_word(i, j, k, l), low)
      fresh = U32.is_zero(rev) && U32.is_ne(target, 0)
      new_base = Bool.pick(BaseKind, is_compact, BaseCompact{payload}, BaseIpc{payload})
      Bool.pick(Scan, fresh, Scan{target, new_base, Nil{}, seen || mine, True{}}, Scan{rev, base, ds, seen, True{}})
    case _: old

def apply_delta_record(body: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match body:
    case a <> b <> c <> d <> e <> f <> g <> h <> i <> j <> k <> l <> payload:
      Scan{+rev, +base, +ds, +seen, _} = old
      Id{high, low} = wanted
      mine = U32.is_eq(L.le32_word(e, f, g, h), high) && U32.is_eq(L.le32_word(i, j, k, l), low)
      fresh = U32.is_eq(rev, L.le32_word(a, b, c, d))
      Bool.pick(Scan, fresh, Scan{U32.inc(rev), base, payload <> ds, seen || mine, True{}}, Scan{rev, base, ds, seen, True{}})
    case _: old

type FrameVer is Data:
  FV1{}
  FV2{}
  FV3{}
  FV4{}
  FV5{}
  FVBad{}

def classify_ver(+v: U32) -> FrameVer:
  Bool.pick(FrameVer, U32.is_eq(v, 49), FV1{},
    Bool.pick(FrameVer, U32.is_eq(v, 50), FV2{},
      Bool.pick(FrameVer, U32.is_eq(v, 51), FV3{},
        Bool.pick(FrameVer, U32.is_eq(v, 52), FV4{},
          Bool.pick(FrameVer, U32.is_eq(v, 53), FV5{}, FVBad{})))))

def dispatch_checked(ok: Bool, ver: FrameVer, body: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match ok ver:
    case False{} _: identified(old)
    case True{} FV2{}: apply_ipc_record(body, old, wanted)
    case True{} FV3{}: apply_checkpoint(False{}, body, old, wanted)
    case True{} FV4{}: apply_delta_record(body, old, wanted)
    case True{} FV5{}: apply_checkpoint(True{}, body, old, wanted)
    case True{} _: identified(old)

def accept_checksummed(ver: FrameVer, rest: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match rest:
    case a <> b <> c <> d <> e <> f <> g <> h <> +body:
      ok = matches(digest(body, 0, 2166136261), L.le32_word(a, b, c, d), L.le32_word(e, f, g, h))
      dispatch_checked(ok, ver, body, old, wanted)
    case _: identified(old)

def accept_ver(ver: FrameVer, rest: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match ver:
    case FV1{}: apply_ipc_record(rest, identified(old), wanted)
    case FV2{}: accept_checksummed(FV2{}, rest, old, wanted)
    case FV3{}: accept_checksummed(FV3{}, rest, old, wanted)
    case FV4{}: accept_checksummed(FV4{}, rest, old, wanted)
    case FV5{}: accept_checksummed(FV5{}, rest, old, wanted)
    case FVBad{}: old

def accept_magic(ok: Bool, ver: U32, rest: F.Bytes, old: Scan, wanted: Id) -> Scan:
  match ok:
    case True{}: accept_ver(classify_ver(ver), rest, old, wanted)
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

type Cursor is Data:
  Cursor{frame: Frame, snapshot: Scan}

def empty_scan() -> Scan:
  Scan{0, BaseEmpty{}, Nil{}, False{}, False{}}

def initial_cursor() -> Cursor:
  Cursor{Start{}, empty_scan()}

def valid_version(+v: U32) -> Bool:
  U32.is_ge(v, 49) && U32.is_le(v, 53)

def has_magic(bytes: F.Bytes) -> Bool:
  match bytes:
    case a <> b <> c <> v <> _: U32.is_eq(a, 66) && U32.is_eq(b, 68) && U32.is_eq(c, 66) && valid_version(v)
    case _: False{}

def abandoned(frame: Frame, +prior: Scan) -> Scan:
  match frame prior:
    case _ Scan{_, _, _, _, True{}}: prior
    case InFrame{acc} _: Bool.pick(Scan, has_magic(List.reverse(&2, U32, acc)), identified(prior), prior)
    case Escaped{acc} _: Bool.pick(Scan, has_magic(List.reverse(&2, U32, acc)), identified(prior), prior)
    case _ _: prior

type ByteClass is Data:
  B253{}
  B254{}
  B255{}
  BPlain{}

def classify_byte(+h: U32) -> ByteClass:
  Bool.pick(ByteClass, U32.is_eq(h, 255), B255{},
    Bool.pick(ByteClass, U32.is_eq(h, 254), B254{},
      Bool.pick(ByteClass, U32.is_eq(h, 253), B253{}, BPlain{})))

type ScanStep is Data:
  StepOk{frame: Frame, scan: Scan}
  StepBad{}

def step_scan_byte(cls: ByteClass, +h: U32, frame: Frame, prior: Scan, wanted: Id) -> ScanStep:
  match cls frame:
    case B255{} f: StepOk{InFrame{Nil{}}, abandoned(f, prior)}
    case _ Start{}: StepBad{}
    case _ Between{}: StepOk{Between{}, prior}
    case _ Escaped{acc}:
      StepOk{Bool.pick(Frame, U32.is_le(h, 2), InFrame{(253 + h : U32) <> acc}, Between{}), prior}
    case B253{} InFrame{acc}: StepOk{Escaped{acc}, prior}
    case B254{} InFrame{acc}: StepOk{Between{}, accept(List.reverse(&2, U32, acc), prior, wanted)}
    case BPlain{} InFrame{acc}: StepOk{InFrame{h <> acc}, prior}

def scan_step_go(step: ScanStep, more: Frame -> Scan -> F.Outcome(Cursor)) -> F.Outcome(Cursor):
  match step:
    case StepBad{}: Fail{(T.err_inval(), "unrecognized database file")}
    case StepOk{nf, ns}: more(nf, ns)

def scan_bytes(bytes: F.Bytes, frame: Frame, prior: Scan, +wanted: Id) -> F.Outcome(Cursor):
  match bytes:
    case Nil{}: Done{Cursor{frame, prior}}
    case +h <> t:
      scan_step_go(step_scan_byte(classify_byte(h), h, frame, prior, wanted), nf => ns => scan_bytes(t, nf, ns, wanted))

def scan(bytes: F.Bytes, cursor: Cursor, wanted: Id) -> F.Outcome(Cursor):
  Cursor{frame, prior} = cursor
  scan_bytes(bytes, frame, prior, wanted)

def escape_byte_acc(cls: ByteClass, byte: U32, acc: F.Bytes) -> F.Bytes:
  match cls:
    case B253{}: 0 <> 253 <> acc
    case B254{}: 1 <> 253 <> acc
    case B255{}: 2 <> 253 <> acc
    case BPlain{}: byte <> acc

def escape_rev(bytes: F.Bytes, acc: F.Bytes) -> F.Bytes:
  match bytes:
    case Nil{}: acc
    case +byte <> tail: escape_rev(tail, escape_byte_acc(classify_byte(byte), byte, acc))

def escape_and_digest(bytes: F.Bytes, length: U32, hash: U32, acc: F.Bytes) -> Digest & F.Bytes:
  match bytes:
    case Nil{}: (Digest{length, hash}, acc)
    case +byte <> tail:
      escape_and_digest(tail, U32.inc(length), (U32.xor(hash, byte) * 16777619 : U32), escape_byte_acc(classify_byte(byte), byte, acc))

def finish_framed(version_byte: U32, result: Digest & F.Bytes) -> F.Bytes:
  (Digest{n, h}, escaped_rev) = result
  prefix_rev = escape_rev(L.u32(h), escape_rev(L.u32(n), version_byte <> 66 <> 68 <> 66 <> 255 <> Nil{}))
  prefix = List.reverse(&2, U32, prefix_rev)
  body_escaped = List.reverse(&2, U32, 254 <> escaped_rev)
  List.append(&2, U32, prefix, body_escaped)

def build_frame(version_byte: U32, rev_word: U32, nonce: Id, payload: F.Bytes) -> F.Bytes:
  Id{hi, lo} = nonce
  header_and_body = List.concat(&2, U32, [L.u32(rev_word), L.u32(hi), L.u32(lo), payload])
  finish_framed(version_byte, escape_and_digest(header_and_body, 0, 2166136261, Nil{}))

def record(base: U32, nonce: Id, payload: F.Bytes) -> F.Bytes:
  build_frame(50, base, nonce, payload)

def checkpoint(target_rev: U32, nonce: Id, payload: F.Bytes) -> F.Bytes:
  build_frame(51, target_rev, nonce, payload)

def delta_frame(base: U32, nonce: Id, payload: F.Bytes) -> F.Bytes:
  build_frame(52, base, nonce, payload)

def compact_checkpoint(target_rev: U32, nonce: Id, payload: F.Bytes) -> F.Bytes:
  build_frame(53, target_rev, nonce, payload)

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

def latest_check(is_zero: Bool, f: Frame, rev: U32, b: BaseKind, ds: List<&2, F.Bytes>, seen: Bool, rec: Bool) -> F.Outcome(Scan):
  match is_zero rec:
    case True{} False{}:
      Bool.pick(F.Outcome(Scan), recognizable(f), Done{Scan{0, b, ds, seen, False{}}}, Fail{(T.err_inval(), "unrecognized or damaged database")})
    case _ _: Done{Scan{rev, b, ds, seen, rec}}

def latest(cursor: Cursor) -> F.Outcome(Scan):
  Cursor{f, Scan{+rev, b, ds, seen, rec}} = cursor
  latest_check(U32.is_zero(rev), f, rev, b, ds, seen, rec)

# --- Compact Binary Encoder (accumulates reversed bytes) ---

def push_rev(xs: F.Bytes, acc: F.Bytes) -> F.Bytes:
  match xs:
    case Nil{}: acc
    case h <> t: push_rev(t, h <> acc)

def push_u32(+n: U32, acc: F.Bytes) -> F.Bytes:
  ((n >> 24n) .&. 255 : U32) <> ((n >> 16n) .&. 255 : U32) <> ((n >> 8n) .&. 255 : U32) <> (n .&. 255 : U32) <> acc

def list_len_u32(-A: Data, xs: List<&2, A>, n: U32) -> U32:
  match xs:
    case Nil{}: n
    case _ <> t: list_len_u32(A, t, U32.inc(n))

def push_bytes(+bs: F.Bytes, acc: F.Bytes) -> F.Bytes:
  push_rev(bs, push_u32(list_len_u32(U32, bs, 0), acc))

def push_str(s: String, acc: F.Bytes) -> F.Outcome(F.Bytes):
  do Result<&1, &1, U32 & String, F.Bytes>:
    bs : F.Bytes <- Utf8.encode(s)
    return push_bytes(bs, acc)

type EncMode is Data:
  EncOne{}
  EncList{}
  EncMap{}

def enc_cell_mode(fuel: Nat, mode: EncMode, cell: T.Cell, cells: List<&2, T.Cell>, entries: List<&2, T.MapEntry>, acc: F.Bytes) -> F.Outcome(F.Bytes):
  match fuel:
    case 0n: Fail{(T.err_inval(), "WAL cell nesting exceeds limit")}
    case Succ{+f}:
      match mode:
        case EncOne{}:
          match cell:
            case T.Null{}: Done{0 <> acc}
            case T.Boolean{False{}}: Done{1 <> acc}
            case T.Boolean{True{}}: Done{2 <> acc}
            case T.Signed{hi, lo}: Done{push_u32(lo, push_u32(hi, 3 <> acc))}
            case T.Unsigned{hi, lo}: Done{push_u32(lo, push_u32(hi, 4 <> acc))}
            case T.Float{x}: Done{push_u32(F32.bits(x), 5 <> acc)}
            case T.Double{hi, lo}: Done{push_u32(lo, push_u32(hi, 6 <> acc))}
            case T.Utf8{s}: push_str(s, 7 <> acc)
            case T.Bytes{bs}: Done{push_bytes(bs, 8 <> acc)}
            case T.WideSigned{a, b, c, d}: Done{push_u32(d, push_u32(c, push_u32(b, push_u32(a, 9 <> acc))))}
            case T.WideUnsigned{a, b, c, d}: Done{push_u32(d, push_u32(c, push_u32(b, push_u32(a, 10 <> acc))))}
            case T.Date32{days}: Done{push_u32(days, 11 <> acc)}
            case T.Timestamp{hi, lo}: Done{push_u32(lo, push_u32(hi, 12 <> acc))}
            case T.Decimal128{a, b, c, d}: Done{push_u32(d, push_u32(c, push_u32(b, push_u32(a, 13 <> acc))))}
            case T.ListVal{+xs}: enc_cell_mode(f, EncList{}, T.Null{}, xs, Nil{}, push_u32(list_len_u32(T.Cell, xs, 0), 14 <> acc))
            case T.StructVal{+xs}: enc_cell_mode(f, EncList{}, T.Null{}, xs, Nil{}, push_u32(list_len_u32(T.Cell, xs, 0), 15 <> acc))
            case T.MapVal{+ms}: enc_cell_mode(f, EncMap{}, T.Null{}, Nil{}, ms, push_u32(list_len_u32(T.MapEntry, ms, 0), 16 <> acc))
        case EncList{}:
          match cells:
            case Nil{}: Done{acc}
            case h <> t:
              do Result<&1, &1, U32 & String, F.Bytes>:
                next : F.Bytes <- enc_cell_mode(f, EncOne{}, h, Nil{}, Nil{}, acc)
                enc_cell_mode(Succ{f}, EncList{}, cell, t, entries, next)
        case EncMap{}:
          match entries:
            case Nil{}: Done{acc}
            case (k, v) <> t:
              do Result<&1, &1, U32 & String, F.Bytes>:
                a1 : F.Bytes <- enc_cell_mode(f, EncOne{}, k, Nil{}, Nil{}, acc)
                a2 : F.Bytes <- enc_cell_mode(f, EncOne{}, v, Nil{}, Nil{}, a1)
                enc_cell_mode(Succ{f}, EncMap{}, cell, cells, t, a2)

def push_cell(c: T.Cell, acc: F.Bytes) -> F.Outcome(F.Bytes):
  enc_cell_mode(128n, EncOne{}, c, Nil{}, Nil{}, acc)

def push_cells(cells: List<&2, T.Cell>, acc: F.Bytes) -> F.Outcome(F.Bytes):
  match cells:
    case Nil{}: Done{acc}
    case c <> rest:
      do Result<&1, &1, U32 & String, F.Bytes>:
        next : F.Bytes <- push_cell(c, acc)
        push_cells(rest, next)

def push_row(+row: List<&2, T.Cell>, acc: F.Bytes) -> F.Outcome(F.Bytes):
  push_cells(row, push_u32(list_len_u32(T.Cell, row, 0), acc))

def push_rows(rows: T.Rows, acc: F.Bytes) -> F.Outcome(F.Bytes):
  match rows:
    case Nil{}: Done{acc}
    case r <> rest:
      do Result<&1, &1, U32 & String, F.Bytes>:
        next : F.Bytes <- push_row(r, acc)
        push_rows(rest, next)

def push_rows_block(+rows: T.Rows, acc: F.Bytes) -> F.Outcome(F.Bytes):
  push_rows(rows, push_u32(list_len_u32(List<&2, T.Cell>, rows, 0), acc))

def push_columns(cols: List<&2, T.Column>, acc: F.Bytes) -> F.Outcome(F.Bytes):
  match cols:
    case Nil{}: Done{acc}
    case T.Column{name, typ} <> rest:
      do Result<&1, &1, U32 & String, F.Bytes>:
        a1 : F.Bytes <- push_str(name, acc)
        a2 : F.Bytes <- push_str(typ, a1)
        push_columns(rest, a2)

def push_bools(bs: List<&2, Bool>, acc: F.Bytes) -> F.Bytes:
  match bs:
    case Nil{}: acc
    case b <> rest: push_bools(rest, Bool.to_u32(b) <> acc)

def push_defaults(ds: List<&2, Maybe<&2, T.Cell>>, acc: F.Bytes) -> F.Outcome(F.Bytes):
  match ds:
    case Nil{}: Done{acc}
    case None{} <> rest: push_defaults(rest, 0 <> acc)
    case Some{c} <> rest:
      do Result<&1, &1, U32 & String, F.Bytes>:
        next : F.Bytes <- push_cell(c, 1 <> acc)
        push_defaults(rest, next)

def push_nats(ns: List<&2, Nat>, acc: F.Bytes) -> F.Bytes:
  match ns:
    case Nil{}: acc
    case n <> rest: push_nats(rest, push_u32(U32.from_nat(n), acc))

def push_nat_list(+ns: List<&2, Nat>, acc: F.Bytes) -> F.Bytes:
  push_nats(ns, push_u32(list_len_u32(Nat, ns, 0), acc))

def push_unique_keys(uks: List<&2, List<&2, Nat>>, acc: F.Bytes) -> F.Bytes:
  match uks:
    case Nil{}: acc
    case k <> rest: push_unique_keys(rest, push_nat_list(k, acc))

def push_pk(pk: Maybe<&2, List<&2, Nat>>, acc: F.Bytes) -> F.Bytes:
  match pk:
    case None{}: 0 <> acc
    case Some{ks}: push_nat_list(ks, 1 <> acc)

def push_constraints(c: CM.TableConstraints, acc: F.Bytes) -> F.Outcome(F.Bytes):
  CM.TableConstraints{+nn, +ds, +uks, pk} = c
  +a1 = push_bools(nn, push_u32(list_len_u32(Bool, nn, 0), acc))
  do Result<&1, &1, U32 & String, F.Bytes>:
    a2 : F.Bytes <- push_defaults(ds, push_u32(list_len_u32(Maybe<&2, T.Cell>, ds, 0), a1))
    a3 : F.Bytes = push_unique_keys(uks, push_u32(list_len_u32(List<&2, Nat>, uks, 0), a2))
    return push_pk(pk, a3)

def push_u32s(xs: List<&2, U32>, acc: F.Bytes) -> F.Bytes:
  match xs:
    case Nil{}: acc
    case x <> rest: push_u32s(rest, push_u32(x, acc))

def push_cell_patches(cps: List<&2, CM.CellPatch>, acc: F.Outcome(F.Bytes)) -> F.Outcome(F.Bytes):
  match cps acc:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{a}: Done{a}
    case CM.CellPatch{col, val} <> rest Done{a}:
      push_cell_patches(rest, push_cell(val, push_u32(col, a)))

def push_row_patches(rps: List<&2, CM.RowPatch>, acc: F.Bytes) -> F.Outcome(F.Bytes):
  match rps:
    case Nil{}: Done{acc}
    case CM.RowPatch{idx, +cps} <> rest:
      do Result<&1, &1, U32 & String, F.Bytes>:
        a1 : F.Bytes <- push_cell_patches(cps, Done{push_u32(list_len_u32(CM.CellPatch, cps, 0), push_u32(idx, acc))})
        push_row_patches(rest, a1)

def push_delta_op(op: CM.DeltaOp, acc: F.Bytes) -> F.Outcome(F.Bytes):
  match op:
    case CM.DeltaCreate{name, +cols, constraints, rows}:
      do Result<&1, &1, U32 & String, F.Bytes>:
        a1 : F.Bytes <- push_str(name, 1 <> acc)
        a2 : F.Bytes <- push_columns(cols, push_u32(list_len_u32(T.Column, cols, 0), a1))
        a3 : F.Bytes <- push_constraints(constraints, a2)
        push_rows_block(rows, a3)
    case CM.DeltaDrop{name}: push_str(name, 2 <> acc)
    case CM.DeltaInsert{name, rows}:
      do Result<&1, &1, U32 & String, F.Bytes>:
        a1 : F.Bytes <- push_str(name, 3 <> acc)
        push_rows_block(rows, a1)
    case CM.DeltaDelete{name, +indices}:
      do Result<&1, &1, U32 & String, F.Bytes>:
        a1 : F.Bytes <- push_str(name, 4 <> acc)
        return push_u32s(indices, push_u32(list_len_u32(U32, indices, 0), a1))
    case CM.DeltaUpdate{name, +patches}:
      do Result<&1, &1, U32 & String, F.Bytes>:
        a1 : F.Bytes <- push_str(name, 5 <> acc)
        push_row_patches(patches, push_u32(list_len_u32(CM.RowPatch, patches, 0), a1))

def push_delta_ops(ops: CM.Deltas, acc: F.Bytes) -> F.Outcome(F.Bytes):
  match ops:
    case Nil{}: Done{acc}
    case op <> rest:
      do Result<&1, &1, U32 & String, F.Bytes>:
        next : F.Bytes <- push_delta_op(op, acc)
        push_delta_ops(rest, next)

def encode_deltas(+ops: CM.Deltas) -> F.Outcome(F.Bytes):
  do Result<&1, &1, U32 & String, F.Bytes>:
    rev : F.Bytes <- push_delta_ops(ops, push_u32(list_len_u32(CM.DeltaOp, ops, 0), Nil{}))
    return List.reverse(&2, U32, rev)

def push_catalog_entries(entries: Entries, +metas: CM.MetaList, acc: F.Bytes) -> F.Outcome(F.Bytes):
  match entries:
    case Nil{}: Done{acc}
    case SQL.Entry{+name, T.Table{+cols, rows}} <> rest:
      +c = CM.get_constraints(metas, name, cols)
      do Result<&1, &1, U32 & String, F.Bytes>:
        a1 : F.Bytes <- push_str(name, acc)
        a2 : F.Bytes <- push_columns(cols, push_u32(list_len_u32(T.Column, cols, 0), a1))
        a3 : F.Bytes <- push_constraints(c, a2)
        a4 : F.Bytes <- push_rows_block(rows, a3)
        push_catalog_entries(rest, metas, a4)

def encode_catalog_compact(+entries: Entries, metas: CM.MetaList) -> F.Outcome(F.Bytes):
  do Result<&1, &1, U32 & String, F.Bytes>:
    rev : F.Bytes <- push_catalog_entries(entries, metas, push_u32(list_len_u32(SQL.Entry, entries, 0), Nil{}))
    return List.reverse(&2, U32, rev)

# --- Compact Binary Decoder (bounds-checked, count-bomb safe, zero U32 matches) ---

type Dec<A: Data> is Data:
  Dec{val: A, rest: F.Bytes}

def dv(-A: Data, p: Dec<A>) -> A:
  Dec{a, _} = p
  a

def dr(-A: Data, p: Dec<A>) -> F.Bytes:
  Dec{_, b} = p
  b

def branch_zero(-A: Type, z: Bool, on_zero: Unit -> A, on_pos: Unit -> A) -> A:
  match z:
    case True{}: on_zero(Unit{})
    case False{}: on_pos(Unit{})

def take_u32_go(bs: F.Bytes, +n: U32, +acc: F.Bytes) -> F.Outcome(Dec<F.Bytes>):
  match bs:
    case Nil{}:
      branch_zero(F.Outcome(Dec<F.Bytes>), U32.is_zero(n),
        _ => Done{Dec{List.reverse(&2, U32, acc), Nil{}}},
        _ => Fail{(T.err_inval(), "truncated WAL payload")})
    case +h <> +t:
      branch_zero(F.Outcome(Dec<F.Bytes>), U32.is_zero(n),
        _ => Done{Dec{List.reverse(&2, U32, acc), h <> t}},
        _ => take_u32_go(t, (n - 1 : U32), h <> acc))

def read_u8(bs: F.Bytes) -> F.Outcome(Dec<U32>):
  match bs:
    case h <> t: Done{Dec{h, t}}
    case Nil{}: Fail{(T.err_inval(), "truncated WAL payload")}

def read_u32(bs: F.Bytes) -> F.Outcome(Dec<U32>):
  match bs:
    case a <> b <> c <> d <> t: Done{Dec{L.le32_word(a, b, c, d), t}}
    case _: Fail{(T.err_inval(), "truncated WAL u32")}

def read_bytes(bs: F.Bytes) -> F.Outcome(Dec<F.Bytes>):
  do Result<&1, &1, U32 & String, Dec<F.Bytes>>:
    +p : Dec<U32> <- read_u32(bs)
    take_u32_go(dr(U32, p), dv(U32, p), Nil{})

def read_str(bs: F.Bytes) -> F.Outcome(Dec<String>):
  do Result<&1, &1, U32 & String, Dec<String>>:
    +p : Dec<F.Bytes> <- read_bytes(bs)
    s : String <- Utf8.decode(dv(F.Bytes, p))
    return Dec{s, dr(F.Bytes, p)}

type CellTag is Data:
  CTNull{}
  CTFalse{}
  CTTrue{}
  CTSigned{}
  CTUnsigned{}
  CTFloat{}
  CTDouble{}
  CTUtf8{}
  CTBytes{}
  CTWideSigned{}
  CTWideUnsigned{}
  CTDate32{}
  CTTimestamp{}
  CTDecimal128{}
  CTList{}
  CTStruct{}
  CTMap{}
  CTBad{}

def classify_cell_hi(+tag: U32) -> CellTag:
  Bool.pick(CellTag, U32.is_eq(tag, 9), CTWideSigned{},
    Bool.pick(CellTag, U32.is_eq(tag, 10), CTWideUnsigned{},
      Bool.pick(CellTag, U32.is_eq(tag, 11), CTDate32{},
        Bool.pick(CellTag, U32.is_eq(tag, 12), CTTimestamp{},
          Bool.pick(CellTag, U32.is_eq(tag, 13), CTDecimal128{},
            Bool.pick(CellTag, U32.is_eq(tag, 14), CTList{},
              Bool.pick(CellTag, U32.is_eq(tag, 15), CTStruct{},
                Bool.pick(CellTag, U32.is_eq(tag, 16), CTMap{}, CTBad{}))))))))

def classify_cell_lo(+tag: U32) -> CellTag:
  Bool.pick(CellTag, U32.is_eq(tag, 0), CTNull{},
    Bool.pick(CellTag, U32.is_eq(tag, 1), CTFalse{},
      Bool.pick(CellTag, U32.is_eq(tag, 2), CTTrue{},
        Bool.pick(CellTag, U32.is_eq(tag, 3), CTSigned{},
          Bool.pick(CellTag, U32.is_eq(tag, 4), CTUnsigned{},
            Bool.pick(CellTag, U32.is_eq(tag, 5), CTFloat{},
              Bool.pick(CellTag, U32.is_eq(tag, 6), CTDouble{},
                Bool.pick(CellTag, U32.is_eq(tag, 7), CTUtf8{}, CTBytes{}))))))))

def classify_cell_tag(+tag: U32) -> CellTag:
  Bool.pick(CellTag, U32.is_le(tag, 8), classify_cell_lo(tag), classify_cell_hi(tag))

type DecCellOut is Data:
  DecOne{cell: T.Cell, rest: F.Bytes}
  DecMany{cells: List<&2, T.Cell>, rest: F.Bytes}
  DecPairs{pairs: List<&2, T.MapEntry>, rest: F.Bytes}

def dec_cell_unwrap_one(r: DecCellOut) -> F.Outcome(Dec<T.Cell>):
  match r:
    case DecOne{c, rest}: Done{Dec{c, rest}}
    case _: Fail{(T.err_inval(), "internal WAL cell decoder error")}

def dec_cell_unwrap_many(r: DecCellOut) -> F.Outcome(Dec<List<&2, T.Cell>>):
  match r:
    case DecMany{cs, rest}: Done{Dec{cs, rest}}
    case _: Fail{(T.err_inval(), "internal WAL cell list decoder error")}

def dec_cell_unwrap_pairs(r: DecCellOut) -> F.Outcome(Dec<List<&2, T.MapEntry>>):
  match r:
    case DecPairs{ps, rest}: Done{Dec{ps, rest}}
    case _: Fail{(T.err_inval(), "internal WAL map decoder error")}

def read_two_u32(bs: F.Bytes, build: U32 -> U32 -> T.Cell) -> F.Outcome(DecCellOut):
  do Result<&1, &1, U32 & String, DecCellOut>:
    +p1 : Dec<U32> <- read_u32(bs)
    +p2 : Dec<U32> <- read_u32(dr(U32, p1))
    return DecOne{build(dv(U32, p1), dv(U32, p2)), dr(U32, p2)}

def read_four_u32(bs: F.Bytes, build: U32 -> U32 -> U32 -> U32 -> T.Cell) -> F.Outcome(DecCellOut):
  do Result<&1, &1, U32 & String, DecCellOut>:
    +p1 : Dec<U32> <- read_u32(bs)
    +p2 : Dec<U32> <- read_u32(dr(U32, p1))
    +p3 : Dec<U32> <- read_u32(dr(U32, p2))
    +p4 : Dec<U32> <- read_u32(dr(U32, p3))
    return DecOne{build(dv(U32, p1), dv(U32, p2), dv(U32, p3), dv(U32, p4)), dr(U32, p4)}

def dec_cell_tag(tag: CellTag, bs: F.Bytes, on_list: F.Bytes -> F.Outcome(DecCellOut), on_struct: F.Bytes -> F.Outcome(DecCellOut), on_map: F.Bytes -> F.Outcome(DecCellOut)) -> F.Outcome(DecCellOut):
  match tag:
    case CTNull{}: Done{DecOne{T.Null{}, bs}}
    case CTFalse{}: Done{DecOne{T.Boolean{False{}}, bs}}
    case CTTrue{}: Done{DecOne{T.Boolean{True{}}, bs}}
    case CTSigned{}: read_two_u32(bs, a => b => T.Signed{a, b})
    case CTUnsigned{}: read_two_u32(bs, a => b => T.Unsigned{a, b})
    case CTFloat{}:
      do Result<&1, &1, U32 & String, DecCellOut>:
        +p1 : Dec<U32> <- read_u32(bs)
        return DecOne{T.Float{T.float_bits(dv(U32, p1))}, dr(U32, p1)}
    case CTDouble{}: read_two_u32(bs, a => b => T.Double{a, b})
    case CTUtf8{}:
      do Result<&1, &1, U32 & String, DecCellOut>:
        +p1 : Dec<String> <- read_str(bs)
        return DecOne{T.Utf8{dv(String, p1)}, dr(String, p1)}
    case CTBytes{}:
      do Result<&1, &1, U32 & String, DecCellOut>:
        +p1 : Dec<F.Bytes> <- read_bytes(bs)
        return DecOne{T.Bytes{dv(F.Bytes, p1)}, dr(F.Bytes, p1)}
    case CTWideSigned{}: read_four_u32(bs, a => b => c => d => T.WideSigned{a, b, c, d})
    case CTWideUnsigned{}: read_four_u32(bs, a => b => c => d => T.WideUnsigned{a, b, c, d})
    case CTDate32{}:
      do Result<&1, &1, U32 & String, DecCellOut>:
        +p1 : Dec<U32> <- read_u32(bs)
        return DecOne{T.Date32{dv(U32, p1)}, dr(U32, p1)}
    case CTTimestamp{}: read_two_u32(bs, a => b => T.Timestamp{a, b})
    case CTDecimal128{}: read_four_u32(bs, a => b => c => d => T.Decimal128{a, b, c, d})
    case CTList{}: on_list(bs)
    case CTStruct{}: on_struct(bs)
    case CTMap{}: on_map(bs)
    case CTBad{}: Fail{(T.err_inval(), "unknown WAL cell tag")}

type DecMode is Data:
  DecMOne{}
  DecMList{}
  DecMMap{}

def dec_cell_mode(fuel: Nat, mode: DecMode, +count: U32, +bs: F.Bytes, +cacc: List<&2, T.Cell>, +pacc: List<&2, T.MapEntry>) -> F.Outcome(DecCellOut):
  match fuel:
    case 0n: Fail{(T.err_inval(), "WAL payload exceeds decoder budget")}
    case Succ{+f}:
      match mode:
        case DecMOne{}:
          do Result<&1, &1, U32 & String, DecCellOut>:
            +pt : Dec<U32> <- read_u8(bs)
            dec_cell_tag(classify_cell_tag(dv(U32, pt)), dr(U32, pt),
              b1 => do Result<&1, &1, U32 & String, DecCellOut>:
                +pc : Dec<U32> <- read_u32(b1)
                out : DecCellOut <- dec_cell_mode(f, DecMList{}, dv(U32, pc), dr(U32, pc), Nil{}, Nil{})
                +pm : Dec<List<&2, T.Cell>> <- dec_cell_unwrap_many(out)
                return DecOne{T.ListVal{dv(List<&2, T.Cell>, pm)}, dr(List<&2, T.Cell>, pm)},
              b2 => do Result<&1, &1, U32 & String, DecCellOut>:
                +pc : Dec<U32> <- read_u32(b2)
                out : DecCellOut <- dec_cell_mode(f, DecMList{}, dv(U32, pc), dr(U32, pc), Nil{}, Nil{})
                +pm : Dec<List<&2, T.Cell>> <- dec_cell_unwrap_many(out)
                return DecOne{T.StructVal{dv(List<&2, T.Cell>, pm)}, dr(List<&2, T.Cell>, pm)},
              b3 => do Result<&1, &1, U32 & String, DecCellOut>:
                +pc : Dec<U32> <- read_u32(b3)
                out : DecCellOut <- dec_cell_mode(f, DecMMap{}, dv(U32, pc), dr(U32, pc), Nil{}, Nil{})
                +pm : Dec<List<&2, T.MapEntry>> <- dec_cell_unwrap_pairs(out)
                return DecOne{T.MapVal{dv(List<&2, T.MapEntry>, pm)}, dr(List<&2, T.MapEntry>, pm)})
        case DecMList{}:
          branch_zero(F.Outcome(DecCellOut), U32.is_zero(count),
            _ => Done{DecMany{List.reverse(&2, T.Cell, cacc), bs}},
            _ => do Result<&1, &1, U32 & String, DecCellOut>:
              out : DecCellOut <- dec_cell_mode(f, DecMOne{}, 0, bs, Nil{}, Nil{})
              +p1 : Dec<T.Cell> <- dec_cell_unwrap_one(out)
              dec_cell_mode(f, DecMList{}, (count - 1 : U32), dr(T.Cell, p1), dv(T.Cell, p1) <> cacc, Nil{}))
        case DecMMap{}:
          branch_zero(F.Outcome(DecCellOut), U32.is_zero(count),
            _ => Done{DecPairs{List.reverse(&2, T.MapEntry, pacc), bs}},
            _ => do Result<&1, &1, U32 & String, DecCellOut>:
              o1 : DecCellOut <- dec_cell_mode(f, DecMOne{}, 0, bs, Nil{}, Nil{})
              +p1 : Dec<T.Cell> <- dec_cell_unwrap_one(o1)
              o2 : DecCellOut <- dec_cell_mode(f, DecMOne{}, 0, dr(T.Cell, p1), Nil{}, Nil{})
              +p2 : Dec<T.Cell> <- dec_cell_unwrap_one(o2)
              dec_cell_mode(f, DecMMap{}, (count - 1 : U32), dr(T.Cell, p2), Nil{}, (dv(T.Cell, p1), dv(T.Cell, p2)) <> pacc))

def read_cell(fuel: Nat, bs: F.Bytes) -> F.Outcome(Dec<T.Cell>):
  do Result<&1, &1, U32 & String, Dec<T.Cell>>:
    out : DecCellOut <- dec_cell_mode(fuel, DecMOne{}, 0, bs, Nil{}, Nil{})
    dec_cell_unwrap_one(out)

def read_row_cells(fuel: Nat, +count: U32, +bs: F.Bytes, +acc: List<&2, T.Cell>) -> F.Outcome(Dec<List<&2, T.Cell>>):
  match fuel:
    case 0n: Fail{(T.err_inval(), "WAL row exceeds decoder budget")}
    case Succ{+f}:
      branch_zero(F.Outcome(Dec<List<&2, T.Cell>>), U32.is_zero(count),
        _ => Done{Dec{List.reverse(&2, T.Cell, acc), bs}},
        _ => do Result<&1, &1, U32 & String, Dec<List<&2, T.Cell>>>:
          +p1 : Dec<T.Cell> <- read_cell(1n+f, bs)
          read_row_cells(f, (count - 1 : U32), dr(T.Cell, p1), dv(T.Cell, p1) <> acc))

def read_rows(fuel: Nat, +count: U32, +bs: F.Bytes, +acc: T.Rows) -> F.Outcome(Dec<T.Rows>):
  match fuel:
    case 0n: Fail{(T.err_inval(), "WAL rows exceed decoder budget")}
    case Succ{+f}:
      branch_zero(F.Outcome(Dec<T.Rows>), U32.is_zero(count),
        _ => Done{Dec{List.reverse(&2, List<&2, T.Cell>, acc), bs}},
        _ => do Result<&1, &1, U32 & String, Dec<T.Rows>>:
          +p1 : Dec<U32> <- read_u32(bs)
          +p2 : Dec<List<&2, T.Cell>> <- read_row_cells(1n+f, dv(U32, p1), dr(U32, p1), Nil{})
          read_rows(f, (count - 1 : U32), dr(List<&2, T.Cell>, p2), dv(List<&2, T.Cell>, p2) <> acc))

def read_rows_block(fuel: Nat, bs: F.Bytes) -> F.Outcome(Dec<T.Rows>):
  do Result<&1, &1, U32 & String, Dec<T.Rows>>:
    +p1 : Dec<U32> <- read_u32(bs)
    read_rows(fuel, dv(U32, p1), dr(U32, p1), Nil{})

def read_columns(fuel: Nat, +count: U32, +bs: F.Bytes, +acc: List<&2, T.Column>) -> F.Outcome(Dec<List<&2, T.Column>>):
  match fuel:
    case 0n: Fail{(T.err_inval(), "WAL columns exceed decoder budget")}
    case Succ{+f}:
      branch_zero(F.Outcome(Dec<List<&2, T.Column>>), U32.is_zero(count),
        _ => Done{Dec{List.reverse(&2, T.Column, acc), bs}},
        _ => do Result<&1, &1, U32 & String, Dec<List<&2, T.Column>>>:
          +p1 : Dec<String> <- read_str(bs)
          +p2 : Dec<String> <- read_str(dr(String, p1))
          read_columns(f, (count - 1 : U32), dr(String, p2), T.Column{dv(String, p1), dv(String, p2)} <> acc))

def read_bool_byte(+b: U32) -> F.Outcome(Bool):
  Bool.pick(F.Outcome(Bool), U32.is_zero(b), Done{False{}},
    Bool.pick(F.Outcome(Bool), U32.is_eq(b, 1), Done{True{}}, Fail{(T.err_inval(), "invalid WAL boolean flag")}))

def read_bools(fuel: Nat, +count: U32, +bs: F.Bytes, +acc: List<&2, Bool>) -> F.Outcome(Dec<List<&2, Bool>>):
  match fuel:
    case 0n: Fail{(T.err_inval(), "WAL bool list exceeds decoder budget")}
    case Succ{+f}:
      branch_zero(F.Outcome(Dec<List<&2, Bool>>), U32.is_zero(count),
        _ => Done{Dec{List.reverse(&2, Bool, acc), bs}},
        _ => do Result<&1, &1, U32 & String, Dec<List<&2, Bool>>>:
          +p1 : Dec<U32> <- read_u8(bs)
          flag : Bool <- read_bool_byte(dv(U32, p1))
          read_bools(f, (count - 1 : U32), dr(U32, p1), flag <> acc))

def read_default_one_opt(is_some: Bool, fuel: Nat, bs: F.Bytes) -> F.Outcome(Dec<Maybe<&2, T.Cell>>):
  match is_some:
    case False{}: Fail{(T.err_inval(), "invalid WAL default tag")}
    case True{}:
      do Result<&1, &1, U32 & String, Dec<Maybe<&2, T.Cell>>>:
        +p1 : Dec<T.Cell> <- read_cell(fuel, bs)
        return Dec{Some{dv(T.Cell, p1)}, dr(T.Cell, p1)}

def read_default_one(fuel: Nat, +tag: U32, +bs: F.Bytes) -> F.Outcome(Dec<Maybe<&2, T.Cell>>):
  branch_zero(F.Outcome(Dec<Maybe<&2, T.Cell>>), U32.is_zero(tag),
    _ => Done{Dec{None{}, bs}},
    _ => read_default_one_opt(U32.is_eq(tag, 1), fuel, bs))

def read_defaults(fuel: Nat, +count: U32, +bs: F.Bytes, +acc: List<&2, Maybe<&2, T.Cell>>) -> F.Outcome(Dec<List<&2, Maybe<&2, T.Cell>>>):
  match fuel:
    case 0n: Fail{(T.err_inval(), "WAL defaults exceed decoder budget")}
    case Succ{+f}:
      branch_zero(F.Outcome(Dec<List<&2, Maybe<&2, T.Cell>>>), U32.is_zero(count),
        _ => Done{Dec{List.reverse(&2, Maybe<&2, T.Cell>, acc), bs}},
        _ => do Result<&1, &1, U32 & String, Dec<List<&2, Maybe<&2, T.Cell>>>>:
          +p1 : Dec<U32> <- read_u8(bs)
          +p2 : Dec<Maybe<&2, T.Cell>> <- read_default_one(1n+f, dv(U32, p1), dr(U32, p1))
          read_defaults(f, (count - 1 : U32), dr(Maybe<&2, T.Cell>, p2), dv(Maybe<&2, T.Cell>, p2) <> acc))

def read_nats(fuel: Nat, +count: U32, +bs: F.Bytes, +acc: List<&2, Nat>) -> F.Outcome(Dec<List<&2, Nat>>):
  match fuel:
    case 0n: Fail{(T.err_inval(), "WAL index list exceeds decoder budget")}
    case Succ{+f}:
      branch_zero(F.Outcome(Dec<List<&2, Nat>>), U32.is_zero(count),
        _ => Done{Dec{List.reverse(&2, Nat, acc), bs}},
        _ => do Result<&1, &1, U32 & String, Dec<List<&2, Nat>>>:
          +p1 : Dec<U32> <- read_u32(bs)
          _ : Unit <- Bool.pick(F.Outcome(Unit), U32.is_le(dv(U32, p1), 65536), Done{Unit{}}, Fail{(T.err_inval(), "WAL column index exceeds limit")})
          read_nats(f, (count - 1 : U32), dr(U32, p1), U32.to_nat(dv(U32, p1)) <> acc))

def read_nat_list(fuel: Nat, bs: F.Bytes) -> F.Outcome(Dec<List<&2, Nat>>):
  do Result<&1, &1, U32 & String, Dec<List<&2, Nat>>>:
    +p1 : Dec<U32> <- read_u32(bs)
    read_nats(fuel, dv(U32, p1), dr(U32, p1), Nil{})

def read_unique_keys(fuel: Nat, +count: U32, +bs: F.Bytes, +acc: List<&2, List<&2, Nat>>) -> F.Outcome(Dec<List<&2, List<&2, Nat>>>):
  match fuel:
    case 0n: Fail{(T.err_inval(), "WAL unique keys exceed decoder budget")}
    case Succ{+f}:
      branch_zero(F.Outcome(Dec<List<&2, List<&2, Nat>>>), U32.is_zero(count),
        _ => Done{Dec{List.reverse(&2, List<&2, Nat>, acc), bs}},
        _ => do Result<&1, &1, U32 & String, Dec<List<&2, List<&2, Nat>>>>:
          +p1 : Dec<List<&2, Nat>> <- read_nat_list(1n+f, bs)
          read_unique_keys(f, (count - 1 : U32), dr(List<&2, Nat>, p1), dv(List<&2, Nat>, p1) <> acc))

def read_pk_opt(is_some: Bool, fuel: Nat, bs: F.Bytes) -> F.Outcome(Dec<Maybe<&2, List<&2, Nat>>>):
  match is_some:
    case False{}: Fail{(T.err_inval(), "invalid WAL primary key tag")}
    case True{}:
      do Result<&1, &1, U32 & String, Dec<Maybe<&2, List<&2, Nat>>>>:
        +p1 : Dec<List<&2, Nat>> <- read_nat_list(fuel, bs)
        return Dec{Some{dv(List<&2, Nat>, p1)}, dr(List<&2, Nat>, p1)}

def read_pk(fuel: Nat, +tag: U32, +bs: F.Bytes) -> F.Outcome(Dec<Maybe<&2, List<&2, Nat>>>):
  branch_zero(F.Outcome(Dec<Maybe<&2, List<&2, Nat>>>), U32.is_zero(tag),
    _ => Done{Dec{None{}, bs}},
    _ => read_pk_opt(U32.is_eq(tag, 1), fuel, bs))

def read_constraints(+fuel: Nat, bs: F.Bytes) -> F.Outcome(Dec<CM.TableConstraints>):
  do Result<&1, &1, U32 & String, Dec<CM.TableConstraints>>:
    +p1 : Dec<U32> <- read_u32(bs)
    +p2 : Dec<List<&2, Bool>> <- read_bools(fuel, dv(U32, p1), dr(U32, p1), Nil{})
    +p3 : Dec<U32> <- read_u32(dr(List<&2, Bool>, p2))
    +p4 : Dec<List<&2, Maybe<&2, T.Cell>>> <- read_defaults(fuel, dv(U32, p3), dr(U32, p3), Nil{})
    +p5 : Dec<U32> <- read_u32(dr(List<&2, Maybe<&2, T.Cell>>, p4))
    +p6 : Dec<List<&2, List<&2, Nat>>> <- read_unique_keys(fuel, dv(U32, p5), dr(U32, p5), Nil{})
    +p7 : Dec<U32> <- read_u8(dr(List<&2, List<&2, Nat>>, p6))
    +p8 : Dec<Maybe<&2, List<&2, Nat>>> <- read_pk(fuel, dv(U32, p7), dr(U32, p7))
    return Dec{CM.TableConstraints{dv(List<&2, Bool>, p2), dv(List<&2, Maybe<&2, T.Cell>>, p4), dv(List<&2, List<&2, Nat>>, p6), dv(Maybe<&2, List<&2, Nat>>, p8)}, dr(Maybe<&2, List<&2, Nat>>, p8)}

def read_u32s(fuel: Nat, +count: U32, +bs: F.Bytes, +acc: List<&2, U32>) -> F.Outcome(Dec<List<&2, U32>>):
  match fuel:
    case 0n: Fail{(T.err_inval(), "WAL u32 list exceeds decoder budget")}
    case Succ{+f}:
      branch_zero(F.Outcome(Dec<List<&2, U32>>), U32.is_zero(count),
        _ => Done{Dec{List.reverse(&2, U32, acc), bs}},
        _ => do Result<&1, &1, U32 & String, Dec<List<&2, U32>>>:
          +p1 : Dec<U32> <- read_u32(bs)
          read_u32s(f, (count - 1 : U32), dr(U32, p1), dv(U32, p1) <> acc))

def read_cell_patches(fuel: Nat, +count: U32, +bs: F.Bytes, +acc: List<&2, CM.CellPatch>) -> F.Outcome(Dec<List<&2, CM.CellPatch>>):
  match fuel:
    case 0n: Fail{(T.err_inval(), "WAL cell patches exceed decoder budget")}
    case Succ{+f}:
      branch_zero(F.Outcome(Dec<List<&2, CM.CellPatch>>), U32.is_zero(count),
        _ => Done{Dec{List.reverse(&2, CM.CellPatch, acc), bs}},
        _ => do Result<&1, &1, U32 & String, Dec<List<&2, CM.CellPatch>>>:
          +p1 : Dec<U32> <- read_u32(bs)
          +p2 : Dec<T.Cell> <- read_cell(1n+f, dr(U32, p1))
          read_cell_patches(f, (count - 1 : U32), dr(T.Cell, p2), CM.CellPatch{dv(U32, p1), dv(T.Cell, p2)} <> acc))

def read_row_patches(fuel: Nat, +count: U32, +bs: F.Bytes, +acc: List<&2, CM.RowPatch>) -> F.Outcome(Dec<List<&2, CM.RowPatch>>):
  match fuel:
    case 0n: Fail{(T.err_inval(), "WAL row patches exceed decoder budget")}
    case Succ{+f}:
      branch_zero(F.Outcome(Dec<List<&2, CM.RowPatch>>), U32.is_zero(count),
        _ => Done{Dec{List.reverse(&2, CM.RowPatch, acc), bs}},
        _ => do Result<&1, &1, U32 & String, Dec<List<&2, CM.RowPatch>>>:
          +p1 : Dec<U32> <- read_u32(bs)
          +p2 : Dec<U32> <- read_u32(dr(U32, p1))
          +p3 : Dec<List<&2, CM.CellPatch>> <- read_cell_patches(1n+f, dv(U32, p2), dr(U32, p2), Nil{})
          read_row_patches(f, (count - 1 : U32), dr(List<&2, CM.CellPatch>, p3), CM.RowPatch{dv(U32, p1), dv(List<&2, CM.CellPatch>, p3)} <> acc))

type DeltaTag is Data:
  DTCreate{}
  DTDrop{}
  DTInsert{}
  DTDelete{}
  DTUpdate{}
  DTBad{}

def classify_delta_tag(+tag: U32) -> DeltaTag:
  Bool.pick(DeltaTag, U32.is_eq(tag, 1), DTCreate{},
    Bool.pick(DeltaTag, U32.is_eq(tag, 2), DTDrop{},
      Bool.pick(DeltaTag, U32.is_eq(tag, 3), DTInsert{},
        Bool.pick(DeltaTag, U32.is_eq(tag, 4), DTDelete{},
          Bool.pick(DeltaTag, U32.is_eq(tag, 5), DTUpdate{}, DTBad{})))))

def read_delta_tag(+fuel: Nat, tag: DeltaTag, bs: F.Bytes) -> F.Outcome(Dec<CM.DeltaOp>):
  match tag:
    case DTCreate{}:
      do Result<&1, &1, U32 & String, Dec<CM.DeltaOp>>:
        +p1 : Dec<String> <- read_str(bs)
        +p2 : Dec<U32> <- read_u32(dr(String, p1))
        +p3 : Dec<List<&2, T.Column>> <- read_columns(fuel, dv(U32, p2), dr(U32, p2), Nil{})
        +p4 : Dec<CM.TableConstraints> <- read_constraints(fuel, dr(List<&2, T.Column>, p3))
        +p5 : Dec<T.Rows> <- read_rows_block(fuel, dr(CM.TableConstraints, p4))
        return Dec{CM.DeltaCreate{dv(String, p1), dv(List<&2, T.Column>, p3), dv(CM.TableConstraints, p4), dv(T.Rows, p5)}, dr(T.Rows, p5)}
    case DTDrop{}:
      do Result<&1, &1, U32 & String, Dec<CM.DeltaOp>>:
        +p1 : Dec<String> <- read_str(bs)
        return Dec{CM.DeltaDrop{dv(String, p1)}, dr(String, p1)}
    case DTInsert{}:
      do Result<&1, &1, U32 & String, Dec<CM.DeltaOp>>:
        +p1 : Dec<String> <- read_str(bs)
        +p2 : Dec<T.Rows> <- read_rows_block(fuel, dr(String, p1))
        return Dec{CM.DeltaInsert{dv(String, p1), dv(T.Rows, p2)}, dr(T.Rows, p2)}
    case DTDelete{}:
      do Result<&1, &1, U32 & String, Dec<CM.DeltaOp>>:
        +p1 : Dec<String> <- read_str(bs)
        +p2 : Dec<U32> <- read_u32(dr(String, p1))
        +p3 : Dec<List<&2, U32>> <- read_u32s(fuel, dv(U32, p2), dr(U32, p2), Nil{})
        return Dec{CM.DeltaDelete{dv(String, p1), dv(List<&2, U32>, p3)}, dr(List<&2, U32>, p3)}
    case DTUpdate{}:
      do Result<&1, &1, U32 & String, Dec<CM.DeltaOp>>:
        +p1 : Dec<String> <- read_str(bs)
        +p2 : Dec<U32> <- read_u32(dr(String, p1))
        +p3 : Dec<List<&2, CM.RowPatch>> <- read_row_patches(fuel, dv(U32, p2), dr(U32, p2), Nil{})
        return Dec{CM.DeltaUpdate{dv(String, p1), dv(List<&2, CM.RowPatch>, p3)}, dr(List<&2, CM.RowPatch>, p3)}
    case DTBad{}: Fail{(T.err_inval(), "unknown WAL delta operation tag")}

def read_delta_ops(fuel: Nat, +count: U32, +bs: F.Bytes, +acc: CM.Deltas) -> F.Outcome(Dec<CM.Deltas>):
  match fuel:
    case 0n: Fail{(T.err_inval(), "WAL delta list exceeds decoder budget")}
    case Succ{+f}:
      branch_zero(F.Outcome(Dec<CM.Deltas>), U32.is_zero(count),
        _ => Done{Dec{List.reverse(&2, CM.DeltaOp, acc), bs}},
        _ => do Result<&1, &1, U32 & String, Dec<CM.Deltas>>:
          +p1 : Dec<U32> <- read_u8(bs)
          +p2 : Dec<CM.DeltaOp> <- read_delta_tag(1n+f, classify_delta_tag(dv(U32, p1)), dr(U32, p1))
          read_delta_ops(f, (count - 1 : U32), dr(CM.DeltaOp, p2), dv(CM.DeltaOp, p2) <> acc))

def expect_eof(-A: Data, pair: Dec<A>) -> F.Outcome(A):
  match pair:
    case Dec{val, Nil{}}: Done{val}
    case _: Fail{(T.err_inval(), "trailing bytes in WAL payload")}

def decode_deltas(+bs: F.Bytes) -> F.Outcome(CM.Deltas):
  +fuel : Nat = Succ{List.length(&2, U32, bs)}
  do Result<&1, &1, U32 & String, CM.Deltas>:
    +p1 : Dec<U32> <- read_u32(bs)
    pair : Dec<CM.Deltas> <- read_delta_ops(fuel, dv(U32, p1), dr(U32, p1), Nil{})
    expect_eof(CM.Deltas, pair)

def read_catalog_entries(fuel: Nat, +count: U32, +bs: F.Bytes, +eacc: Entries, +macc: CM.MetaList) -> F.Outcome(Dec<CatalogState>):
  match fuel:
    case 0n: Fail{(T.err_inval(), "WAL checkpoint exceeds decoder budget")}
    case Succ{+f}:
      branch_zero(F.Outcome(Dec<CatalogState>), U32.is_zero(count),
        _ => Done{Dec{CatalogState{List.reverse(&2, SQL.Entry, eacc), List.reverse(&2, CM.TableMeta, macc)}, bs}},
        _ => do Result<&1, &1, U32 & String, Dec<CatalogState>>:
          +p1 : Dec<String> <- read_str(bs)
          +p2 : Dec<U32> <- read_u32(dr(String, p1))
          +p3 : Dec<List<&2, T.Column>> <- read_columns(1n+f, dv(U32, p2), dr(U32, p2), Nil{})
          +p4 : Dec<CM.TableConstraints> <- read_constraints(1n+f, dr(List<&2, T.Column>, p3))
          +p5 : Dec<T.Rows> <- read_rows_block(1n+f, dr(CM.TableConstraints, p4))
          +name : String = dv(String, p1)
          +cons : CM.TableConstraints = dv(CM.TableConstraints, p4)
          next_meta : CM.MetaList = Bool.pick(CM.MetaList, CM.is_trivial_constraints(cons), macc, CM.TableMeta{name, cons} <> macc)
          read_catalog_entries(f, (count - 1 : U32), dr(T.Rows, p5), SQL.Entry{name, T.Table{dv(List<&2, T.Column>, p3), dv(T.Rows, p5)}} <> eacc, next_meta))

def decode_catalog_compact(+bs: F.Bytes) -> F.Outcome(CatalogState):
  +fuel : Nat = Succ{List.length(&2, U32, bs)}
  do Result<&1, &1, U32 & String, CatalogState>:
    +p1 : Dec<U32> <- read_u32(bs)
    pair : Dec<CatalogState> <- read_catalog_entries(fuel, dv(U32, p1), dr(U32, p1), Nil{}, Nil{})
    expect_eof(CatalogState, pair)

# --- Pure Delta Replay onto CatalogState ---

def drop_entry_step(drop: Bool, entry: SQL.Entry, tail: Entries) -> Entries:
  match drop:
    case True{}: tail
    case False{}: entry <> tail

def drop_entry_upper(entries: Entries, +upper: String) -> Entries:
  match entries:
    case Nil{}: Nil{}
    case SQL.Entry{+k, t} <> rest:
      drop_entry_step(String.eq(String.to_upper(k), upper), SQL.Entry{k, t}, drop_entry_upper(rest, upper))

type TableEdit is Data:
  EditInsert{rows: T.Rows}
  EditDelete{indices: List<&2, U32>}
  EditUpdate{patches: List<&2, CM.RowPatch>}

def apply_table_edit(edit: TableEdit, t: T.Table) -> F.Outcome(T.Table):
  match edit t:
    case EditInsert{added} T.Table{cols, rows}: Done{T.Table{cols, CM.append_rows(rows, added)}}
    case EditDelete{indices} T.Table{cols, rows}:
      do Result<&1, &1, U32 & String, T.Table>:
        next : T.Rows <- CM.delete_indices_go(rows, indices, 0, Nil{})
        return T.Table{cols, next}
    case EditUpdate{patches} T.Table{cols, rows}:
      do Result<&1, &1, U32 & String, T.Table>:
        next : T.Rows <- CM.apply_row_patches_go(rows, patches, 0, Nil{})
        return T.Table{cols, next}

def map_table_step(hit: Bool, k: String, t: T.Table, tail: Entries, edit: TableEdit, more: Unit -> F.Outcome(Entries)) -> F.Outcome(Entries):
  match hit:
    case True{}:
      do Result<&1, &1, U32 & String, Entries>:
        updated : T.Table <- apply_table_edit(edit, t)
        return SQL.Entry{k, updated} <> tail
    case False{}:
      do Result<&1, &1, U32 & String, Entries>:
        rest : Entries <- more(Unit{})
        return SQL.Entry{k, t} <> rest

def map_entry_upper(entries: Entries, +upper: String, +edit: TableEdit) -> F.Outcome(Entries):
  match entries:
    case Nil{}: Fail{(T.err_inval(), "WAL delta references missing table")}
    case SQL.Entry{+k, +t} <> +tail:
      map_table_step(String.eq(String.to_upper(k), upper), k, t, tail, edit, _ => map_entry_upper(tail, upper, edit))

def apply_delta_op(op: CM.DeltaOp, state: CatalogState) -> F.Outcome(CatalogState):
  match op state:
    case CM.DeltaCreate{+name, cols, +cons, rows} CatalogState{entries, +metas}:
      +upper = String.to_upper(name)
      next_entries : Entries = SQL.Entry{name, T.Table{cols, rows}} <> drop_entry_upper(entries, upper)
      next_metas : CM.MetaList = Bool.pick(CM.MetaList, CM.is_trivial_constraints(cons), CM.drop_meta_upper(metas, upper), CM.set_meta(metas, name, cons))
      Done{CatalogState{next_entries, next_metas}}
    case CM.DeltaDrop{name} CatalogState{entries, metas}:
      +upper = String.to_upper(name)
      Done{CatalogState{drop_entry_upper(entries, upper), CM.drop_meta_upper(metas, upper)}}
    case CM.DeltaInsert{name, rows} CatalogState{entries, metas}:
      do Result<&1, &1, U32 & String, CatalogState>:
        next : Entries <- map_entry_upper(entries, String.to_upper(name), EditInsert{rows})
        return CatalogState{next, metas}
    case CM.DeltaDelete{name, indices} CatalogState{entries, metas}:
      do Result<&1, &1, U32 & String, CatalogState>:
        next : Entries <- map_entry_upper(entries, String.to_upper(name), EditDelete{indices})
        return CatalogState{next, metas}
    case CM.DeltaUpdate{name, patches} CatalogState{entries, metas}:
      do Result<&1, &1, U32 & String, CatalogState>:
        next : Entries <- map_entry_upper(entries, String.to_upper(name), EditUpdate{patches})
        return CatalogState{next, metas}

def replay_ops(ops: CM.Deltas, state: CatalogState) -> F.Outcome(CatalogState):
  match ops:
    case Nil{}: Done{state}
    case op <> rest:
      do Result<&1, &1, U32 & String, CatalogState>:
        next : CatalogState <- apply_delta_op(op, state)
        replay_ops(rest, next)

def replay_frames(frames: List<&2, F.Bytes>, state: CatalogState) -> F.Outcome(CatalogState):
  match frames:
    case Nil{}: Done{state}
    case payload <> rest:
      do Result<&1, &1, U32 & String, CatalogState>:
        ops : CM.Deltas <- decode_deltas(payload)
        next : CatalogState <- replay_ops(ops, state)
        replay_frames(rest, next)

def decode_base(base: BaseKind) -> F.Outcome(CatalogState):
  match base:
    case BaseEmpty{}: Done{CatalogState{Nil{}, Nil{}}}
    case BaseIpc{bytes}:
      do Result<&1, &1, U32 & String, CatalogState>:
        t : T.Table <- Reader.decode(bytes)
        entries : Entries <- unpack_catalog(t)
        return CatalogState{entries, Nil{}}
    case BaseCompact{bytes}: decode_catalog_compact(bytes)

def materialize_nonempty(is_zero: Bool, rev: U32, base: BaseKind, deltas_rev: List<&2, F.Bytes>) -> F.Outcome(Loaded):
  match is_zero:
    case True{}: Done{Loaded{0, CatalogState{Nil{}, Nil{}}}}
    case False{}:
      do Result<&1, &1, U32 & String, Loaded>:
        initial : CatalogState <- decode_base(base)
        final : CatalogState <- replay_frames(List.reverse(&2, F.Bytes, deltas_rev), initial)
        return Loaded{rev, final}

def materialize(s: Scan) -> F.Outcome(Loaded):
  Scan{+rev, base, deltas_rev, _, _} = s
  materialize_nonempty(U32.is_zero(rev), rev, base, deltas_rev)

def loaded_to_snapshot(ld: Loaded) -> Snapshot:
  Loaded{rev, CatalogState{entries, _}} = ld
  Snapshot{rev, entries}

def snapshot(s: Scan) -> F.Outcome(Snapshot):
  do Result<&1, &1, U32 & String, Snapshot>:
    ld : Loaded <- materialize(s)
    return loaded_to_snapshot(ld)

def decode_file(bytes: F.Bytes) -> F.Outcome(Loaded):
  do Result<&1, &1, U32 & String, Loaded>:
    cur : Cursor <- scan(bytes, initial_cursor(), Id{0, 0})
    s : Scan <- latest(cur)
    materialize(s)
