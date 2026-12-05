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

def parse_dtype_res(m: Maybe<&2, T.DataType>, name: String) -> R(T.DataType):
  match m:
    case Some{dt}: Done{dt}
    case None{}: Fail{(22, "unsupported Arrow type: " ++ name)}

def parse_dtype(+name: String) -> R(T.DataType):
  parse_dtype_res(T.parse_type(name), name)

# FlatBuffers tables follow their vtables. All uoffsets point forward from
# the word containing the offset. The schema and batch headers share Message.
def message(tag: U32, header_offset: U32, body_size: U32) -> Bytes:
  chunks([L.u32(16), [12,0,24,0,4,0,6,0,8,0,16,0], L.u32(12),
          [4,0,tag,0], L.u32(header_offset), L.u32(0), L.u64(body_size)])

def time_unit_code(u: T.TimeUnit) -> U32:
  match u:
    case T.Second{}: 0
    case T.Millisecond{}: 1
    case T.Microsecond{}: 2
    case T.Nanosecond{}: 3

def type_tag(dt: T.DataType) -> U32:
  match dt:
    case T.TInt{_, _}: 2
    case T.TFloat{}: 3
    case T.TDouble{}: 3
    case T.TBinary{}: 4
    case T.TUtf8{}: 5
    case T.TBoolean{}: 6
    case T.TDecimal128{_, _}: 7
    case T.TDate32{}: 8
    case T.TTimestamp{_, _}: 10
    case T.TList{_, _}: 12
    case T.TStruct{_}: 13
    case T.TMap{_, _, _}: 17

def type_vtable_size(dt: T.DataType) -> U32:
  match dt:
    case T.TInt{_, _}: 8
    case T.TFloat{}: 8
    case T.TDouble{}: 8
    case T.TDecimal128{_, _}: 12
    case T.TDate32{}: 8
    case T.TTimestamp{_, _}: 8
    case _: 4

def fb_string(+raw: Bytes) -> Bytes:
  L.padded(chunks([L.u32(L.length(U32, raw)), raw, [0]]), 4)

def timestamp_table(u: T.TimeUnit, tz: Maybe<&2, String>) -> R(Bytes):
  match tz:
    case None{}: Done{chunks([[6,0,8,0,4,0,0,0], L.u32(8), [time_unit_code(u),0,0,0]])}
    case Some{z}:
      do R<Bytes>:
        raw : Bytes <- UTF8.encode(z)
        return chunks([[8,0,12,0,4,0,8,0], L.u32(8), [time_unit_code(u),0,0,0], L.u32(4), fb_string(raw)])

def type_table(dt: T.DataType) -> R(Bytes):
  match dt:
    case T.TInt{width, signed}:
      Done{chunks([[8,0,12,0,4,0,8,0], L.u32(8), L.u32(width), [L.flag(signed),0,0,0]])}
    case T.TFloat{}:
      Done{chunks([[6,0,8,0,4,0,0,0], L.u32(8), L.u32(1)])}
    case T.TDouble{}:
      Done{chunks([[6,0,8,0,4,0,0,0], L.u32(8), L.u32(2)])}
    case T.TDecimal128{prec, scale}:
      Done{chunks([[10,0,16,0,4,0,8,0,12,0,0,0], L.u32(12), L.u32(prec), L.u32(scale), L.u32(128)])}
    case T.TDate32{}:
      # Explicitly write unit = 0 (DAY); FlatBuffers default for Date.unit is 1 (MILLISECOND).
      Done{chunks([[6,0,8,0,4,0,0,0], L.u32(8), [0,0,0,0]])}
    case T.TTimestamp{u, tz}: timestamp_table(u, tz)
    case _: Done{[4,0,4,0,4,0,0,0]}

def field_refs_go(blobs: List<&2, Bytes>, +offset: U32, acc: Bytes) -> Bytes:
  match blobs:
    case Nil{}: List.reverse(&2, U32, acc)
    case blob <> tail:
      field_refs_go(tail, ((offset - 4 : U32) + L.length(U32, blob) : U32), L.push_u32((offset + 16 : U32), acc))

def field_blob(+name_raw: Bytes, nullable: Bool, +dt: T.DataType, +tb: Bytes, +child_blobs: List<&2, Bytes>) -> Bytes:
  +label = fb_string(name_raw)
  +label_len = L.length(U32, label)
  +tb_len = L.length(U32, tb)
  +nc = L.length(Bytes, child_blobs)
  type_offset = (8 + (label_len + type_vtable_size(dt) : U32) : U32)
  children_offset = (4 + (label_len + tb_len : U32) : U32)
  children_vec = chunks([L.u32(nc), field_refs_go(child_blobs, (4 * nc : U32), Nil{}), chunks(child_blobs)])
  chunks([[16,0,20,0,4,0,8,0,9,0,12,0,0,0,16,0], L.u32(16), L.u32(16), [L.flag(nullable), type_tag(dt), 0, 0],
          L.u32(type_offset), L.u32(children_offset), label, tb, children_vec])

def encode_fields_go(+depth: Nat, fs: List<&2, T.StructField>, acc: List<&2, Bytes>) -> R(List<&2, Bytes>):
  match depth fs:
    case 0n _: Fail{(22, "Arrow schema nesting depth exceeded")}
    case _ Nil{}: Done{List.reverse(&2, Bytes, acc)}
    case 1n+ +d Con{Tuple{name, Tuple{T.TList{+et, +enl}, nl}}, rest}:
      do R<List<&2, Bytes>>:
        name_raw : Bytes <- UTF8.encode(name)
        child_blobs : List<&2, Bytes> <- encode_fields_go(d, [T.struct_field("item", et, enl)], Nil{})
        tb : Bytes <- type_table(T.TList{et, enl})
        blob : Bytes = field_blob(name_raw, nl, T.TList{et, enl}, tb, child_blobs)
        encode_fields_go(depth, rest, blob <> acc)
    case 1n+ +d Con{Tuple{name, Tuple{T.TStruct{+sfs}, nl}}, rest}:
      do R<List<&2, Bytes>>:
        name_raw : Bytes <- UTF8.encode(name)
        child_blobs : List<&2, Bytes> <- encode_fields_go(d, sfs, Nil{})
        tb : Bytes <- type_table(T.TStruct{sfs})
        blob : Bytes = field_blob(name_raw, nl, T.TStruct{sfs}, tb, child_blobs)
        encode_fields_go(depth, rest, blob <> acc)
    case 1n+ +d Con{Tuple{name, Tuple{T.TMap{+kt, +vt, +vnl}, nl}}, rest}:
      do R<List<&2, Bytes>>:
        name_raw : Bytes <- UTF8.encode(name)
        +entries_fs : List<&2, T.StructField> = [T.struct_field("key", kt, False{}), T.struct_field("value", vt, vnl)]
        child_blobs : List<&2, Bytes> <- encode_fields_go(d, [T.struct_field("entries", T.TStruct{entries_fs}, False{})], Nil{})
        tb : Bytes <- type_table(T.TMap{kt, vt, vnl})
        blob : Bytes = field_blob(name_raw, nl, T.TMap{kt, vt, vnl}, tb, child_blobs)
        encode_fields_go(depth, rest, blob <> acc)
    case 1n+ _ Con{Tuple{name, Tuple{+scalar, nl}}, rest}:
      do R<List<&2, Bytes>>:
        name_raw : Bytes <- UTF8.encode(name)
        tb : Bytes <- type_table(scalar)
        blob : Bytes = field_blob(name_raw, nl, scalar, tb, Nil{})
        encode_fields_go(depth, rest, blob <> acc)

def cols_to_fields(cols: List<&2, T.Column>) -> R(List<&2, T.StructField>):
  match cols:
    case Nil{}: Done{Nil{}}
    case T.Column{name, sql_type} <> tail:
      do R<List<&2, T.StructField>>:
        dt : T.DataType <- parse_dtype(sql_type)
        rest : List<&2, T.StructField> <- cols_to_fields(tail)
        return T.struct_field(name, dt, True{}) <> rest

def fields(cols: List<&2, T.Column>) -> R(List<&2, Bytes>):
  do R<List<&2, Bytes>>:
    sfs : List<&2, T.StructField> <- cols_to_fields(cols)
    encode_fields_go(64n, sfs, Nil{})

def schema_body(+blobs: List<&2, Bytes>) -> R(Bytes):
  +n = L.length(Bytes, blobs)
  do R<Bytes>:
    within_limit(U32.is_le(n, 536870911))
    return chunks([[8,0,8,0,0,0,4,0], L.u32(8), L.u32(4), L.u32(n), field_refs_go(blobs, (4 * n : U32), Nil{}), chunks(blobs)])

type Sized is Data:
  Sized{bytes: Bytes, size: U32}

def sized_bytes(s: Sized) -> Bytes:
  Sized{bs, _} = s
  bs

def sized_size(s: Sized) -> U32:
  Sized{_, n} = s
  n

type Framed is Data:
  Framed{bytes: Bytes, meta_len: U32, body_len: U32}

def framed_bytes(f: Framed) -> Bytes:
  Framed{bs, _, _} = f
  bs

def framed_meta(f: Framed) -> U32:
  Framed{_, m, _} = f
  m

def framed_body(f: Framed) -> U32:
  Framed{_, _, b} = f
  b

def framed_total(f: Framed) -> U32:
  Framed{_, m, b} = f
  (m + b : U32)

def frame_parts(+meta: Bytes, body: Bytes, +body_size: U32) -> R(Framed):
  +m = L.padded(meta, 8)
  +m_len = L.length(U32, m)
  do R<Framed>:
    within_limit(U32.is_le(m_len, 2147483639) && U32.is_le(body_size, (2147483639 - m_len : U32)))
    return Framed{chunks([[255,255,255,255], L.u32(m_len), m, body]), (8 + m_len : U32), body_size}

def frame_checked(meta: Bytes, body: Bytes, body_size: U32) -> R(Sized):
  do R<Sized>:
    +f : Framed <- frame_parts(meta, body, body_size)
    return Sized{framed_bytes(f), framed_total(f)}

def schema_checked(+blobs: List<&2, Bytes>) -> R(Sized):
  do R<Sized>:
    sb : Bytes <- schema_body(blobs)
    frame_checked(chunks([message(1, 24, 0), sb]), Nil{}, 0)

def encode_schema_frame(cols: List<&2, T.Column>) -> R(Sized):
  do R<Sized>:
    defs : List<&2, Bytes> <- fields(cols)
    schema_checked(defs)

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
    case 64: 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> acc
    case _: 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> 0 <> acc

def push_fixed(c: T.Cell, dt: T.DataType, acc: Bytes) -> R(Bytes):
  match c dt:
    case T.Null{} T.TInt{w, _}: Done{push_zeros(w, acc)}
    case T.Null{} T.TFloat{}: Done{push_zeros(32, acc)}
    case T.Null{} T.TDouble{}: Done{push_zeros(64, acc)}
    case T.Null{} T.TDate32{}: Done{push_zeros(32, acc)}
    case T.Null{} T.TTimestamp{_, _}: Done{push_zeros(64, acc)}
    case T.Null{} T.TDecimal128{_, _}: Done{push_zeros(128, acc)}
    case T.Signed{+h, +l} T.TInt{+w, True{}}: push_int(L.integer_fits(w, True{}, h, l), w, h, l, acc)
    case T.Unsigned{+h, +l} T.TInt{+w, False{}}: push_int(L.integer_fits(w, False{}, h, l), w, h, l, acc)
    case T.Float{f} T.TFloat{}: Done{L.push_u32(F32.bits(f), acc)}
    case T.Double{h, l} T.TDouble{}: Done{L.push_u32(h, L.push_u32(l, acc))}
    case T.Date32{days} T.TDate32{}: Done{L.push_u32(days, acc)}
    case T.Timestamp{h, l} T.TTimestamp{_, _}: Done{L.push_u32(h, L.push_u32(l, acc))}
    case T.Decimal128{a, b, c_w, d} T.TDecimal128{_, _}:
      # Arrow Decimal128 is 16-byte little-endian two's complement: d (LSB) .. a (MSB).
      Done{L.push_u32(a, L.push_u32(b, L.push_u32(c_w, L.push_u32(d, acc))))}
    case _ _: Fail{(22, "cell disagrees with Arrow field type")}

def fixed_data_go(xs: List<&2, T.Cell>, +dt: T.DataType, state: R(Bytes)) -> R(Bytes):
  match xs state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{acc}: Done{List.reverse(&2, U32, acc)}
    case h <> t Done{acc}: fixed_data_go(t, dt, push_fixed(h, dt, acc))

def scalar_payload(dt: T.DataType, xs: List<&2, T.Cell>) -> R(List<&2, Bytes>):
  match dt:
    case T.TBoolean{}:
      do R<List<&2, Bytes>>:
        b : Bytes <- bools_go(xs, 1, 0, Nil{})
        return [b]
    case T.TUtf8{}: variable_go(xs, True{}, Done{VarAcc{Nil{}, Nil{}, 0}})
    case T.TBinary{}: variable_go(xs, False{}, Done{VarAcc{Nil{}, Nil{}, 0}})
    case f:
      do R<List<&2, Bytes>>:
        data : Bytes <- fixed_data_go(xs, f, Done{Nil{}})
        return [data]

# Pack validity bitmap, length, and null count in a single tail-recursive pass.
type Validity is Data:
  Validity{length: U32, nulls: U32, bitmap: Bytes}

def finish_validity(len: U32, nulls: U32, mask: U32, word: U32, acc: Bytes) -> Validity:
  match nulls:
    case 0: Validity{len, 0, Nil{}}
    case k: Validity{len, k, L.bits_done(U32.is_eq(mask, 1), word, acc)}

def pack_validity_go(xs: List<&2, T.Cell>, len: U32, +mask: U32, +word: U32, nulls: U32, acc: Bytes) -> Validity:
  match xs:
    case Nil{}: finish_validity(len, nulls, mask, word, acc)
    case T.Null{} <> t:
      +full = U32.is_eq(mask, 128)
      pack_validity_go(t, U32.inc(len), Bool.pick(U32, full, 1, (mask << 1n : U32)), Bool.pick(U32, full, 0, word), U32.inc(nulls), L.push_if(full, word, acc))
    case _ <> t:
      +full = U32.is_eq(mask, 128)
      +next_word = (word .|. mask : U32)
      pack_validity_go(t, U32.inc(len), Bool.pick(U32, full, 1, (mask << 1n : U32)), Bool.pick(U32, full, 0, next_word), nulls, L.push_if(full, next_word, acc))

def check_nullable(nullable: Bool, nulls: U32) -> R(Unit):
  match nullable nulls:
    case False{} 0: Done{Unit{}}
    case False{} _: Fail{(22, "null in a non-nullable Arrow field")}
    case True{} _: Done{Unit{}}

# Default zero cell for non-nullable child slots inside a NULL Struct row.
def default_cells_go(+depth: Nat, sfs: List<&2, T.StructField>, dt: Maybe<&2, T.DataType>) -> List<&2, T.Cell>:
  match depth sfs dt:
    case 0n _ _: Nil{}
    case 1n+ _ _ Some{T.TBoolean{}}: [T.Boolean{False{}}]
    case 1n+ _ _ Some{T.TInt{_, True{}}}: [T.Signed{0, 0}]
    case 1n+ _ _ Some{T.TInt{_, False{}}}: [T.Unsigned{0, 0}]
    case 1n+ _ _ Some{T.TFloat{}}: [T.Float{L.float_bits(0)}]
    case 1n+ _ _ Some{T.TDouble{}}: [T.Double{0, 0}]
    case 1n+ _ _ Some{T.TUtf8{}}: [T.Utf8{""}]
    case 1n+ _ _ Some{T.TBinary{}}: [T.Bytes{Nil{}}]
    case 1n+ _ _ Some{T.TDate32{}}: [T.Date32{0}]
    case 1n+ _ _ Some{T.TTimestamp{_, _}}: [T.Timestamp{0, 0}]
    case 1n+ _ _ Some{T.TDecimal128{_, _}}: [T.Decimal128{0, 0, 0, 0}]
    case 1n+ _ _ Some{T.TList{_, _}}: [T.ListVal{Nil{}}]
    case 1n+ +d _ Some{T.TStruct{fs}}: [T.StructVal{default_cells_go(d, fs, None{})}]
    case 1n+ _ _ Some{T.TMap{_, _, _}}: [T.MapVal{Nil{}}]
    case 1n+ _ Nil{} None{}: Nil{}
    case 1n+ +d Con{Tuple{_, Tuple{ft, fnl}}, tail} None{}:
      head = Bool.pick(List<&2, T.Cell>, fnl, [T.Null{}], default_cells_go(d, Nil{}, Some{ft}))
      List.append(&2, T.Cell, head, default_cells_go(depth, tail, None{}))

# List flattening into offsets + child cells.
type ListFlat is Data:
  ListFlat{offsets: Bytes, elems: List<&2, T.Cell>}

type ListFlatAcc is Data:
  ListFlatAcc{offs_rev: Bytes, elems_rev: List<&2, T.Cell>, off: U32}

def push_cells_counted(xs: List<&2, T.Cell>, acc: List<&2, T.Cell>, n: U32) -> List<&2, T.Cell> & U32:
  match xs:
    case Nil{}: (acc, n)
    case h <> t: push_cells_counted(t, h <> acc, U32.inc(n))

def list_flat_step_counted(pair: List<&2, T.Cell> & U32, offs_rev: Bytes, +off: U32) -> R(ListFlatAcc):
  (next_elems, +len) = pair
  do R<ListFlatAcc>:
    within_limit(U32.is_le(len, (2147483647 - off : U32)))
    return ListFlatAcc{L.push_u32(off, offs_rev), next_elems, (off + len : U32)}

def flatten_list_go(xs: List<&2, T.Cell>, state: R(ListFlatAcc)) -> R(ListFlat):
  match xs state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{ListFlatAcc{offs_rev, elems_rev, off}}:
      Done{ListFlat{List.reverse(&2, U32, L.push_u32(off, offs_rev)), List.reverse(&2, T.Cell, elems_rev)}}
    case T.Null{} <> t Done{ListFlatAcc{offs_rev, elems_rev, +off}}:
      flatten_list_go(t, Done{ListFlatAcc{L.push_u32(off, offs_rev), elems_rev, off}})
    case T.ListVal{items} <> t Done{ListFlatAcc{offs_rev, elems_rev, off}}:
      flatten_list_go(t, list_flat_step_counted(push_cells_counted(items, elems_rev, 0), offs_rev, off))
    case _ <> _ _: Fail{(22, "expected a ListVal cell")}

# Map flattening into offsets + key cells + value cells.
type MapFlat is Data:
  MapFlat{offsets: Bytes, keys: List<&2, T.Cell>, vals: List<&2, T.Cell>, total: U32}

type MapFlatAcc is Data:
  MapFlatAcc{offs_rev: Bytes, keys_rev: List<&2, T.Cell>, vals_rev: List<&2, T.Cell>, off: U32}

type KVPush is Data:
  KVPush{keys_rev: List<&2, T.Cell>, vals_rev: List<&2, T.Cell>, count: U32}

def push_kv_counted(es: List<&2, T.MapEntry>, kacc: List<&2, T.Cell>, vacc: List<&2, T.Cell>, n: U32) -> KVPush:
  match es:
    case Nil{}: KVPush{kacc, vacc, n}
    case Tuple{k, v} <> t: push_kv_counted(t, k <> kacc, v <> vacc, U32.inc(n))

def map_flat_step(res: KVPush, offs_rev: Bytes, +off: U32) -> R(MapFlatAcc):
  KVPush{kr, vr, +len} = res
  do R<MapFlatAcc>:
    within_limit(U32.is_le(len, (2147483647 - off : U32)))
    return MapFlatAcc{L.push_u32(off, offs_rev), kr, vr, (off + len : U32)}

def flatten_map_go(xs: List<&2, T.Cell>, state: R(MapFlatAcc)) -> R(MapFlat):
  match xs state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{MapFlatAcc{offs_rev, kr, vr, +off}}:
      Done{MapFlat{List.reverse(&2, U32, L.push_u32(off, offs_rev)), List.reverse(&2, T.Cell, kr), List.reverse(&2, T.Cell, vr), off}}
    case T.Null{} <> t Done{MapFlatAcc{offs_rev, kr, vr, +off}}:
      flatten_map_go(t, Done{MapFlatAcc{L.push_u32(off, offs_rev), kr, vr, off}})
    case T.MapVal{es} <> t Done{MapFlatAcc{offs_rev, kr, vr, off}}:
      flatten_map_go(t, map_flat_step(push_kv_counted(es, kr, vr, 0), offs_rev, off))
    case _ <> _ _: Fail{(22, "expected a MapVal cell")}

# Unpack StructVal rows into T.Rows (substituting default cells for NULL structs).
def unpack_struct_rows(xs: List<&2, T.Cell>, +defaults: List<&2, T.Cell>, acc: T.Rows) -> R(T.Rows):
  match xs:
    case Nil{}: Done{List.reverse(&2, List<&2, T.Cell>, acc)}
    case T.Null{} <> t: unpack_struct_rows(t, defaults, defaults <> acc)
    case T.StructVal{vals} <> t: unpack_struct_rows(t, defaults, vals <> acc)
    case _ <> _: Fail{(22, "expected a StructVal cell")}

type FieldNode is Data:
  FieldNode{length: U32, nulls: U32}

type Batch is Data:
  Batch{nodes: List<&2, FieldNode>, buffers: List<&2, Bytes>}

def append_batch(a: Batch, b: Batch) -> Batch:
  Batch{n1, b1} = a
  Batch{n2, b2} = b
  Batch{List.append(&2, FieldNode, n1, n2), List.append(&2, Bytes, b1, b2)}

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

def prepend_batch_node(v: Validity, data: List<&2, Bytes>, rest: Batch) -> Batch:
  Validity{len, nulls, bitmap} = v
  Batch{ns, bs} = rest
  Batch{FieldNode{len, nulls} <> ns, bitmap <> List.append(&2, Bytes, data, bs)}

def lf_offs(lf: ListFlat) -> Bytes:
  ListFlat{offs, _} = lf
  offs

def lf_elems(lf: ListFlat) -> List<&2, T.Cell>:
  ListFlat{_, es} = lf
  es

def mf_offs(mf: MapFlat) -> Bytes:
  MapFlat{offs, _, _, _} = mf
  offs

def mf_keys(mf: MapFlat) -> List<&2, T.Cell>:
  MapFlat{_, ks, _, _} = mf
  ks

def mf_vals(mf: MapFlat) -> List<&2, T.Cell>:
  MapFlat{_, _, vs, _} = mf
  vs

def mf_total(mf: MapFlat) -> U32:
  MapFlat{_, _, _, n} = mf
  n

def val_nulls(v: Validity) -> U32:
  Validity{_, n, _} = v
  n

def val_len(v: Validity) -> U32:
  Validity{l, _, _} = v
  l

def val_bitmap(v: Validity) -> Bytes:
  Validity{_, _, b} = v
  b

def wrap_list_batch(v: Validity, offs: Bytes, child: Batch, rest: Batch) -> Batch:
  Validity{len, nulls, bitmap} = v
  Batch{cns, cbs} = child
  Batch{rns, rbs} = rest
  Batch{FieldNode{len, nulls} <> List.append(&2, FieldNode, cns, rns),
        bitmap <> offs <> List.append(&2, Bytes, cbs, rbs)}

def wrap_struct_batch(v: Validity, children: Batch, rest: Batch) -> Batch:
  Validity{len, nulls, bitmap} = v
  Batch{cns, cbs} = children
  Batch{rns, rbs} = rest
  Batch{FieldNode{len, nulls} <> List.append(&2, FieldNode, cns, rns),
        bitmap <> List.append(&2, Bytes, cbs, rbs)}

def wrap_map_batch(v: Validity, offs: Bytes, total: U32, kv: Batch, rest: Batch) -> Batch:
  Validity{len, nulls, bitmap} = v
  Batch{kns, kbs} = kv
  Batch{rns, rbs} = rest
  Batch{FieldNode{len, nulls} <> FieldNode{total, 0} <> List.append(&2, FieldNode, kns, rns),
        bitmap <> offs <> Nil{} <> List.append(&2, Bytes, kbs, rbs)}

def wrap_singleton_rows_go(xs: List<&2, T.Cell>, acc: T.Rows) -> T.Rows:
  match xs:
    case Nil{}: List.reverse(&2, List<&2, T.Cell>, acc)
    case c <> t: wrap_singleton_rows_go(t, [c] <> acc)

def encode_cols_go(+depth: Nat, sfs: List<&2, T.StructField>, rows: T.Rows) -> R(Batch):
  match depth sfs:
    case 0n _: Fail{(22, "Arrow array nesting depth exceeded")}
    case _ Nil{}: empty_batch(empty_rows(rows))
    case 1n+ +d Con{Tuple{_, Tuple{T.TList{et, enl}, nl}}, tail}:
      do R<Batch>:
        +split : L.Split <- L.first_column(rows)
        +xs : List<&2, T.Cell> = split_cells(split)
        +v : Validity = pack_validity_go(xs, 0, 1, 0, 0, Nil{})
        check_nullable(nl, val_nulls(v))
        +lf : ListFlat <- flatten_list_go(xs, Done{ListFlatAcc{Nil{}, Nil{}, 0}})
        child : Batch <- encode_cols_go(d, [T.struct_field("", et, enl)], wrap_singleton_rows_go(lf_elems(lf), Nil{}))
        rest : Batch <- encode_cols_go(depth, tail, split_rows(split))
        return wrap_list_batch(v, lf_offs(lf), child, rest)
    case 1n+ +d Con{Tuple{_, Tuple{T.TStruct{+cfs}, nl}}, tail}:
      do R<Batch>:
        +split : L.Split <- L.first_column(rows)
        +xs : List<&2, T.Cell> = split_cells(split)
        +v : Validity = pack_validity_go(xs, 0, 1, 0, 0, Nil{})
        check_nullable(nl, val_nulls(v))
        defaults : List<&2, T.Cell> = default_cells_go(d, cfs, None{})
        srows : T.Rows <- unpack_struct_rows(xs, defaults, Nil{})
        children : Batch <- encode_cols_go(d, cfs, srows)
        rest : Batch <- encode_cols_go(depth, tail, split_rows(split))
        return wrap_struct_batch(v, children, rest)
    case 1n+ +d Con{Tuple{_, Tuple{T.TMap{kt, vt, vnl}, nl}}, tail}:
      do R<Batch>:
        +split : L.Split <- L.first_column(rows)
        +xs : List<&2, T.Cell> = split_cells(split)
        +v : Validity = pack_validity_go(xs, 0, 1, 0, 0, Nil{})
        check_nullable(nl, val_nulls(v))
        +mf : MapFlat <- flatten_map_go(xs, Done{MapFlatAcc{Nil{}, Nil{}, Nil{}, 0}})
        k_batch : Batch <- encode_cols_go(d, [T.struct_field("key", kt, False{})], wrap_singleton_rows_go(mf_keys(mf), Nil{}))
        v_batch : Batch <- encode_cols_go(d, [T.struct_field("value", vt, vnl)], wrap_singleton_rows_go(mf_vals(mf), Nil{}))
        rest : Batch <- encode_cols_go(depth, tail, split_rows(split))
        return wrap_map_batch(v, mf_offs(mf), mf_total(mf), append_batch(k_batch, v_batch), rest)
    case 1n+ _ Con{Tuple{_, Tuple{scalar, nl}}, tail}:
      do R<Batch>:
        +split : L.Split <- L.first_column(rows)
        +xs : List<&2, T.Cell> = split_cells(split)
        +v : Validity = pack_validity_go(xs, 0, 1, 0, 0, Nil{})
        check_nullable(nl, val_nulls(v))
        bufs : List<&2, Bytes> <- scalar_payload(scalar, xs)
        rest : Batch <- encode_cols_go(depth, tail, split_rows(split))
        return prepend_batch_node(v, bufs, rest)

def columns(cols: List<&2, T.Column>, rows: List<&2, List<&2, T.Cell>>) -> R(Batch):
  do R<Batch>:
    sfs : List<&2, T.StructField> <- cols_to_fields(cols)
    encode_cols_go(64n, sfs, rows)

def field_nodes_go(nodes: List<&2, FieldNode>, acc: Bytes) -> Bytes:
  match nodes:
    case Nil{}: List.reverse(&2, U32, acc)
    case FieldNode{len, nulls} <> t: field_nodes_go(t, L.push_u64(nulls, L.push_u64(len, acc)))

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

def record_parts_framed(nodes: List<&2, FieldNode>, +n: U32, +nrows: U32, parts: BodyParts) -> R(Framed):
  BodyParts{body, descs, +body_size, buf_count} = parts
  do R<Framed>:
    within_limit(U32.is_le(n, 134217726) && U32.is_le(nrows, 2147483647))
    # The vectors of 16-byte structs begin on an eight-byte boundary after their counts.
    meta : Bytes = chunks([message(3, 32, body_size), [10,0,24,0,8,0,16,0,20,0,0,0,0,0,0,0],
      L.u32(16), L.u32(0), L.u64(nrows), L.u32(12), L.u32((16 + (16 * n : U32) : U32)),
      L.u32(0), L.u32(n), field_nodes_go(nodes, Nil{}), L.u32(0), L.u32(buf_count), descs])
    frame_parts(meta, body, body_size)

def record_framed(b: Batch, nrows: U32) -> R(Framed):
  Batch{+nodes, buffers} = b
  do R<Framed>:
    parts : BodyParts <- assemble_body(buffers, Done{BodyAcc{Nil{}, Nil{}, 0, 0}})
    record_parts_framed(nodes, L.length(FieldNode, nodes), nrows, parts)

def record_counted(b: Batch, nrows: U32) -> R(Sized):
  do R<Sized>:
    +f : Framed <- record_framed(b, nrows)
    return Sized{framed_bytes(f), framed_total(f)}

def record(b: Batch, nrows: U32) -> R(Bytes):
  do R<Bytes>:
    part : Sized <- record_counted(b, nrows)
    return sized_bytes(part)

def encode_batch_frame(cols: List<&2, T.Column>, +rows: T.Rows) -> R(Framed):
  do R<Framed>:
    batch : Batch <- columns(cols, rows)
    record_framed(batch, L.length(List<&2, T.Cell>, rows))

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

# Arrow IPC random-access File format (.arrow / .feather).
type Block is Data:
  Block{offset: U32, meta_len: U32, body_len: U32}

def file_magic_header() -> Bytes:
  [65, 82, 82, 79, 87, 49, 0, 0]

def file_magic_trailer() -> Bytes:
  [65, 82, 82, 79, 87, 49]

def eos_marker() -> Bytes:
  [255, 255, 255, 255, 0, 0, 0, 0]

def blocks_bytes_go(blocks: List<&2, Block>, acc: Bytes) -> Bytes:
  match blocks:
    case Nil{}: List.reverse(&2, U32, acc)
    case Block{off, mlen, blen} <> rest:
      # Block struct (24 bytes, 8-byte aligned): offset(i64), metaDataLength(i32), pad(4B), bodyLength(i64).
      blocks_bytes_go(rest, L.push_u64(blen, L.push_u32(0, L.push_u32(mlen, L.push_u64(off, acc)))))

def encode_file_footer(cols: List<&2, T.Column>, +blocks: List<&2, Block>) -> R(Bytes):
  +nblocks = L.length(Block, blocks)
  do R<Bytes>:
    defs : List<&2, Bytes> <- fields(cols)
    sb : Bytes <- schema_body(defs)
    within_limit(U32.is_le(nblocks, 89478480))
    schema_off : U32 = (32 + (24 * nblocks : U32) : U32)
    +foot : Bytes = chunks([L.u32(16), [12,0,20,0,4,0,8,0,12,0,16,0], L.u32(12), [4,0,0,0],
      L.u32(schema_off), L.u32(8), L.u32(12), L.u32(0), L.u32(0), L.u32(nblocks),
      blocks_bytes_go(blocks, Nil{}), sb])
    return chunks([foot, L.u32(L.length(U32, foot)), file_magic_trailer()])

def file_records_go(groups: List<&2, T.Rows>, +cols: List<&2, T.Column>, +offset: U32, blocks_rev: List<&2, Block>, acc: Bytes) -> R(Bytes):
  match groups:
    case Nil{}:
      do R<Bytes>:
        +tail : Bytes <- encode_file_footer(cols, List.reverse(&2, Block, blocks_rev))
        within_limit(U32.is_le((8 + L.length(U32, tail) : U32), (2147483647 - offset : U32)))
        return List.reverse(&2, U32, push_rev(tail, push_rev(eos_marker(), acc)))
    case +rows <> rest:
      do R<Bytes>:
        batch : Batch <- columns(cols, rows)
        +part : Framed <- record_framed(batch, L.length(List<&2, T.Cell>, rows))
        +rec_len : U32 = framed_total(part)
        within_limit(U32.is_le(rec_len, (2147483639 - offset : U32)))
        blk : Block = Block{offset, framed_meta(part), framed_body(part)}
        file_records_go(rest, cols, (offset + rec_len : U32), blk <> blocks_rev, push_rev(framed_bytes(part), acc))

def encode_file(table: T.Table) -> R(Bytes):
  T.Table{+cols, rows} = table
  do R<Bytes>:
    defs : List<&2, Bytes> <- fields(cols)
    +hdr : Sized <- schema_checked(defs)
    +hdr_len : U32 = sized_size(hdr)
    within_limit(U32.is_le(hdr_len, 2147483631))
    file_records_go(row_groups(rows, Nil{}, T.batch_size()), cols, (8 + hdr_len : U32), Nil{},
      push_rev(sized_bytes(hdr), push_rev(file_magic_header(), Nil{})))
