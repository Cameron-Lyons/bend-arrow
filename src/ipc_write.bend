import Base
import ./table.bend as T
import ./arrow_layout.bend as L
import ./utf8.bend as UTF8

def Bytes() -> Data:
  L.Bytes

def R(-A: Type) -> Type:
  L.Outcome(A)

def R.pure(-A: Type, value: A) -> R(A):
  Done{value}

def R.bind(-A: Type, -B: Type, r: R(A), f: A -> R(B)) -> R(B):
  Result.bind(&1, &1, U32 & String, A, B, r, f)

def within_limit(ok: Bool) -> R(Unit):
  match ok:
    case True{}: Done{Unit{}}
    case False{}: Fail{(75, "Arrow IPC writer supports streams smaller than 2 GiB")}

def push_rev(xs: Bytes, acc: Bytes) -> Bytes:
  List.reverse.go(&2, U32, xs, acc)

def chunks_go(xs: List<&2, Bytes>, acc: Bytes) -> Bytes:
  match xs:
    case Nil{}: List.reverse(&2, U32, acc)
    case b <> rest: chunks_go(rest, push_rev(b, acc))

def chunks(xs: List<&2, Bytes>) -> Bytes:
  chunks_go(xs, Nil{})

def physical(m: Maybe<&2, L.Physical>, name: String) -> R(L.Physical):
  match m:
    case Some{p}: Done{p}
    case None{}: Fail{(22, "unsupported Arrow type: " ++ name)}

# FlatBuffers tables follow their vtables. All uoffsets point forward from
# the word containing the offset. The schema and batch headers share Message.
def message(tag: U32, header_offset: U32, body_size: U32) -> Bytes:
  chunks([L.u32(16), [12,0,24,0,4,0,6,0,8,0,16,0], L.u32(12),
          [4,0,tag,0], L.u32(header_offset), L.u32(0), L.u64(body_size)])

def tag(p: L.Physical) -> U32:
  match p:
    case L.Integer{_, _}: 2
    case L.Real{_}: 3
    case L.Binary{}: 4
    case L.Utf8Type{}: 5
    case L.Bit{}: 6

def type_table(p: L.Physical) -> Bytes:
  match p:
    case L.Integer{width, signed}:
      chunks([[8,0,12,0,4,0,8,0], L.u32(8), L.u32(width), [L.flag(signed),0,0,0]])
    case L.Real{width}:
      chunks([[6,0,8,0,4,0,0,0], L.u32(8), L.u32(Bool.pick(U32, U32.is_eq(width, 32), 1, 2))])
    case _: [4,0,4,0,4,0,0,0]

def type_vtable_size(p: L.Physical) -> U32:
  match p:
    case L.Integer{_, _}: 8
    case L.Real{_}: 8
    case _: 4

def field(+name: Bytes, +p: L.Physical) -> Bytes:
  +label = L.padded(chunks([L.u32(L.length(U32, name)), name, [0]]), 4)
  type_offset = (4 + (L.length(U32, label) + type_vtable_size(p) : U32) : U32)
  chunks([[12,0,16,0,4,0,8,0,9,0,12,0], L.u32(12), L.u32(12), [1,tag(p),0,0],
          L.u32(type_offset), label, type_table(p)])

def fields(cols: List<&2, T.Column>) -> R(List<&2, Bytes>):
  match cols:
    case Nil{}: Done{Nil{}}
    case T.Column{name, +sql_type} <> tail:
      do R<List<&2, Bytes>>:
        p : L.Physical <- physical(L.kind(sql_type), sql_type)
        bytes : Bytes <- UTF8.encode(name)
        rest : List<&2, Bytes> <- fields(tail)
        return field(bytes, p) <> rest

def field_refs_go(blobs: List<&2, Bytes>, +offset: U32, acc: Bytes) -> Bytes:
  match blobs:
    case Nil{}: List.reverse(&2, U32, acc)
    case blob <> tail:
      field_refs_go(tail, ((offset - 4 : U32) + L.length(U32, blob) : U32), L.push_u32((offset + 12 : U32), acc))

type Sized is Data:
  Sized{bytes: Bytes, size: U32}

def sized_bytes(s: Sized) -> Bytes:
  Sized{bs, _} = s
  bs

def sized_size(s: Sized) -> U32:
  Sized{_, n} = s
  n

def frame_checked(+meta: Bytes, body: Bytes, +body_size: U32) -> R(Sized):
  +m = L.padded(meta, 8)
  +m_len = L.length(U32, m)
  do R<Sized>:
    within_limit(U32.is_le(m_len, 2147483639) && U32.is_le(body_size, (2147483639 - m_len : U32)))
    return Sized{chunks([[255,255,255,255], L.u32(m_len), m, body]), (8 + m_len + body_size : U32)}

def schema_checked(+blobs: List<&2, Bytes>) -> R(Sized):
  +n = L.length(Bytes, blobs)
  do R<Sized>:
    within_limit(U32.is_le(n, 536870911))
    frame_checked(chunks([message(1, 24, 0), [8,0,8,0,0,0,4,0], L.u32(8), L.u32(4),
      L.u32(n), field_refs_go(blobs, (4 * n : U32), Nil{}), chunks(blobs)]), Nil{}, 0)

def bools_go(xs: List<&2, T.Cell>, +mask: U32, +word: U32, acc: Bytes) -> R(Bytes):
  match xs:
    case Nil{}: Done{L.bits_done(U32.is_eq(mask, 1), word, acc)}
    case T.Null{} <> t:
      +full = U32.is_eq(mask, 128)
      bools_go(t, Bool.pick(U32, full, 1, (mask << 1n : U32)), Bool.pick(U32, full, 0, word), L.push_if(full, word, acc))
    case T.Boolean{b} <> t:
      +full = U32.is_eq(mask, 128)
      +next_word = L.bit_or(b, word, mask)
      bools_go(t, Bool.pick(U32, full, 1, (mask << 1n : U32)), Bool.pick(U32, full, 0, next_word), L.push_if(full, next_word, acc))
    case _ <> _: Fail{(22, "expected a boolean cell")}

def valid_bytes_result(ok: Bool, b: Bytes) -> R(Bytes):
  match ok:
    case True{}: Done{b}
    case False{}: Fail{(22, "invalid binary cell")}

def var_value(c: T.Cell, text: Bool) -> R(Bytes):
  match c:
    case T.Null{}: Done{Nil{}}
    case T.Utf8{s}:
      match text:
        case True{}: UTF8.encode(s)
        case False{}: Fail{(22, "expected a binary cell")}
    case T.Bytes{+b}: valid_bytes_result(Bool.not(text) && L.valid_bytes(b), b)
    case _: Fail{(22, "expected a variable-width cell")}

def push_bytes_counted(xs: Bytes, acc: Bytes, n: U32) -> Bytes & U32:
  match xs:
    case Nil{}: (acc, n)
    case h <> t: push_bytes_counted(t, h <> acc, U32.inc(n))

type VarAcc is Data:
  VarAcc{offsets: Bytes, data: Bytes, off: U32}

def var_step_counted(pair: Bytes & U32, offsets: Bytes, +off: U32) -> R(VarAcc):
  (next_data, +len) = pair
  do R<VarAcc>:
    within_limit(U32.is_le(len, (2147483647 - off : U32)))
    return VarAcc{L.push_u32(off, offsets), next_data, (off + len : U32)}

def var_step(v: R(Bytes), st: VarAcc) -> R(VarAcc):
  match v:
    case Fail{err}: Fail{err}
    case Done{bytes}:
      VarAcc{offsets, data, off} = st
      var_step_counted(push_bytes_counted(bytes, data, 0), offsets, off)

def variable_go(xs: List<&2, T.Cell>, +text: Bool, state: R(VarAcc)) -> R(List<&2, Bytes>):
  match xs state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{VarAcc{offsets, data, off}}:
      Done{[List.reverse(&2, U32, L.push_u32(off, offsets)), List.reverse(&2, U32, data)]}
    case c <> t Done{st}:
      variable_go(t, text, var_step(var_value(c, text), st))

def push_int_width(w: U32, +h: U32, +l: U32, acc: Bytes) -> Bytes:
  match w:
    case 8: (l .&. 255 : U32) <> acc
    case 16: ((l >> 8n : U32) .&. 255 : U32) <> (l .&. 255 : U32) <> acc
    case 32: L.push_u32(l, acc)
    case _: L.push_u32(h, L.push_u32(l, acc))

def push_int(ok: Bool, w: U32, h: U32, l: U32, acc: Bytes) -> R(Bytes):
  match ok:
    case True{}: Done{push_int_width(w, h, l, acc)}
    case False{}: Fail{(22, "integer exceeds Arrow field width")}

def push_zeros(w: U32, acc: Bytes) -> Bytes:
  match w:
    case 8: 0 <> acc
    case 16: 0 <> 0 <> acc
    case 32: 0 <> 0 <> 0 <> 0 <> acc
    case _: 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> acc

def push_fixed(c: T.Cell, p: L.Physical, acc: Bytes) -> R(Bytes):
  match c p:
    case T.Null{} L.Integer{w, _}: Done{push_zeros(w, acc)}
    case T.Null{} L.Real{w}: Done{push_zeros(w, acc)}
    case T.Signed{+h, +l} L.Integer{+w, True{}}: push_int(L.integer_fits(w, True{}, h, l), w, h, l, acc)
    case T.Unsigned{+h, +l} L.Integer{+w, False{}}: push_int(L.integer_fits(w, False{}, h, l), w, h, l, acc)
    case T.Float{f} L.Real{32}: Done{L.push_u32(F32.bits(f), acc)}
    case T.Double{h, l} L.Real{64}: Done{L.push_u32(h, L.push_u32(l, acc))}
    case _ _: Fail{(22, "cell disagrees with Arrow field type")}

def fixed_data_go(xs: List<&2, T.Cell>, +p: L.Physical, state: R(Bytes)) -> R(Bytes):
  match xs state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{acc}: Done{List.reverse(&2, U32, acc)}
    case h <> t Done{acc}: fixed_data_go(t, p, push_fixed(h, p, acc))

def payload(p: L.Physical, xs: List<&2, T.Cell>) -> R(List<&2, Bytes>):
  match p:
    case L.Bit{}:
      do R<List<&2, Bytes>>:
        b : Bytes <- bools_go(xs, 1, 0, Nil{})
        return [b]
    case L.Utf8Type{}: variable_go(xs, True{}, Done{VarAcc{Nil{}, Nil{}, 0}})
    case L.Binary{}: variable_go(xs, False{}, Done{VarAcc{Nil{}, Nil{}, 0}})
    case f:
      do R<List<&2, Bytes>>:
        data : Bytes <- fixed_data_go(xs, f, Done{Nil{}})
        return [data]

# Pack validity bitmap and count nulls in a single tail-recursive pass.
# When all cells are valid (nulls == 0), discard the bitmap without re-scanning.
type Validity is Data:
  Validity{nulls: U32, bitmap: Bytes}

def finish_validity(nulls: U32, mask: U32, word: U32, acc: Bytes) -> Validity:
  match nulls:
    case 0: Validity{0, Nil{}}
    case k: Validity{k, L.bits_done(U32.is_eq(mask, 1), word, acc)}

def pack_validity_go(xs: List<&2, T.Cell>, +mask: U32, +word: U32, nulls: U32, acc: Bytes) -> Validity:
  match xs:
    case Nil{}: finish_validity(nulls, mask, word, acc)
    case T.Null{} <> t:
      +full = U32.is_eq(mask, 128)
      pack_validity_go(t, Bool.pick(U32, full, 1, (mask << 1n : U32)), Bool.pick(U32, full, 0, word), U32.inc(nulls), L.push_if(full, word, acc))
    case _ <> t:
      +full = U32.is_eq(mask, 128)
      +next_word = (word .|. mask : U32)
      pack_validity_go(t, Bool.pick(U32, full, 1, (mask << 1n : U32)), Bool.pick(U32, full, 0, next_word), nulls, L.push_if(full, next_word, acc))

type Batch is Data:
  Batch{nodes: List<&2, U32>, buffers: List<&2, Bytes>}

def prepend_column(v: Validity, data: List<&2, Bytes>, b: Batch) -> Batch:
  Validity{nulls, bitmap} = v
  Batch{nodes, buffers} = b
  Batch{nulls <> nodes, bitmap <> List.append(&2, Bytes, data, buffers)}

def empty_rows(xs: List<&2, List<&2, T.Cell>>) -> Bool:
  match xs:
    case Nil{}: True{}
    case Nil{} <> rest: empty_rows(rest)
    case _ <> _: False{}

def empty_batch(ok: Bool) -> R(Batch):
  match ok:
    case True{}: Done{Batch{Nil{}, Nil{}}}
    case False{}: Fail{(22, "row has more cells than fields")}

def split_cells(s: L.Split) -> List<&2, T.Cell>:
  L.Parts{cells, _} = s
  cells

def split_rows(s: L.Split) -> List<&2, List<&2, T.Cell>>:
  L.Parts{_, rows} = s
  rows

def columns(cols: List<&2, T.Column>, rows: List<&2, List<&2, T.Cell>>) -> R(Batch):
  match cols:
    case Nil{}: empty_batch(empty_rows(rows))
    case T.Column{_, +t} <> tail:
      do R<Batch>:
        p : L.Physical <- physical(L.kind(t), t)
        +split : L.Split <- L.first_column(rows)
        +xs : List<&2, T.Cell> = split_cells(split)
        bufs : List<&2, Bytes> <- payload(p, xs)
        rest : Batch <- columns(tail, split_rows(split))
        return prepend_column(pack_validity_go(xs, 1, 0, 0, Nil{}), bufs, rest)

def field_nodes_go(nodes: List<&2, U32>, +nrows: U32, acc: Bytes) -> Bytes:
  match nodes:
    case Nil{}: List.reverse(&2, U32, acc)
    case h <> t: field_nodes_go(t, nrows, L.push_u64(h, L.push_u64(nrows, acc)))

type BodyParts is Data:
  BodyParts{body: Bytes, descriptors: Bytes, body_size: U32, buf_count: U32}

def push_pad_zeros(n: U32, acc: Bytes) -> Bytes:
  List.reverse.go(&2, U32, L.zeros(n), acc)

type BodyAcc is Data:
  BodyAcc{body_rev: Bytes, desc_rev: Bytes, off: U32, count: U32}

def body_step_counted(pair: Bytes & U32, desc_rev: Bytes, +off: U32, count: U32) -> R(BodyAcc):
  (next_body, +len) = pair
  +pad = L.pad_size(len, 8)
  +rem = (2147483647 - off : U32)
  do R<BodyAcc>:
    within_limit(U32.is_le(len, rem) && U32.is_le(pad, (rem - len : U32)))
    next_desc : Bytes = L.push_u64(len, L.push_u64(off, desc_rev))
    return BodyAcc{push_pad_zeros(pad, next_body), next_desc, ((off + len : U32) + pad : U32), U32.inc(count)}

# Build padded record body and buffer descriptors in a single pass over buffers.
def assemble_body(bufs: List<&2, Bytes>, state: R(BodyAcc)) -> R(BodyParts):
  match bufs state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{BodyAcc{body_rev, desc_rev, off, count}}:
      Done{BodyParts{List.reverse(&2, U32, body_rev), List.reverse(&2, U32, desc_rev), off, count}}
    case b <> t Done{BodyAcc{body_rev, desc_rev, off, count}}:
      assemble_body(t, body_step_counted(push_bytes_counted(b, body_rev, 0), desc_rev, off, count))

def record_parts(nodes: List<&2, U32>, +n: U32, +nrows: U32, parts: BodyParts) -> R(Sized):
  BodyParts{body, descs, +body_size, buf_count} = parts
  do R<Sized>:
    within_limit(U32.is_le(n, 134217726) && U32.is_le(nrows, 2147483647))
    # The vectors of 16-byte structs begin on an eight-byte boundary after their counts.
    meta : Bytes = chunks([message(3, 32, body_size), [10,0,24,0,8,0,16,0,20,0,0,0,0,0,0,0],
      L.u32(16), L.u32(0), L.u64(nrows), L.u32(12), L.u32((16 + (16 * n : U32) : U32)),
      L.u32(0), L.u32(n), field_nodes_go(nodes, nrows, Nil{}), L.u32(0), L.u32(buf_count), descs])
    frame_checked(meta, body, body_size)

def record_counted(b: Batch, nrows: U32) -> R(Sized):
  Batch{+nodes, buffers} = b
  do R<Sized>:
    parts : BodyParts <- assemble_body(buffers, Done{BodyAcc{Nil{}, Nil{}, 0, 0}})
    record_parts(nodes, L.length(U32, nodes), nrows, parts)

def record(b: Batch, nrows: U32) -> R(Bytes):
  do R<Bytes>:
    part : Sized <- record_counted(b, nrows)
    return sized_bytes(part)

def row_groups_done(acc: T.Rows, groups: List<&2, T.Rows>) -> List<&2, T.Rows>:
  match acc:
    case Nil{}: List.reverse(&2, T.Rows, groups)
    case final: List.reverse(&2, T.Rows, List.reverse(&2, List<&2, T.Cell>, final) <> groups)

type RowGroupStep is Data:
  RowGroupStep{acc: T.Rows, remaining: U32, groups: List<&2, T.Rows>}

def row_groups_step(full: Bool, row: List<&2, T.Cell>, acc: T.Rows, remaining: U32, groups: List<&2, T.Rows>) -> RowGroupStep:
  match full:
    case True{}: RowGroupStep{Nil{}, T.batch_size(), List.reverse(&2, List<&2, T.Cell>, row <> acc) <> groups}
    case False{}: RowGroupStep{row <> acc, (remaining - 1 : U32), groups}

def row_groups_go(rows: T.Rows, st: RowGroupStep) -> List<&2, T.Rows>:
  match rows:
    case Nil{}:
      RowGroupStep{acc, _, groups} = st
      row_groups_done(acc, groups)
    case Con{row, tail}:
      RowGroupStep{acc, +remaining, groups} = st
      row_groups_go(tail, row_groups_step(U32.is_eq(remaining, 1), row, acc, remaining, groups))

def row_groups(rows: T.Rows, acc: T.Rows, remaining: U32) -> List<&2, T.Rows>:
  row_groups_go(rows, RowGroupStep{acc, remaining, Nil{}})

def records_go(groups: List<&2, T.Rows>, +cols: List<&2, T.Column>, +total: U32, acc: Bytes) -> R(Bytes):
  match groups:
    case Nil{}: Done{List.reverse(&2, U32, push_rev([255,255,255,255,0,0,0,0], acc))}
    case +rows <> rest:
      do R<Bytes>:
        batch : Batch <- columns(cols, rows)
        +part : Sized <- record_counted(batch, L.length(List<&2, T.Cell>, rows))
        +rec_len : U32 = sized_size(part)
        within_limit(U32.is_le(rec_len, (2147483639 - total : U32)))
        records_go(rest, cols, (total + rec_len : U32), push_rev(sized_bytes(part), acc))

def encode(table: T.Table) -> R(Bytes):
  T.Table{+cols, rows} = table
  do R<Bytes>:
    defs : List<&2, Bytes> <- fields(cols)
    +hdr : Sized <- schema_checked(defs)
    +hdr_len : U32 = sized_size(hdr)
    within_limit(U32.is_le(hdr_len, 2147483639))
    records_go(row_groups(rows, Nil{}, T.batch_size()), cols, hdr_len, push_rev(sized_bytes(hdr), Nil{}))
