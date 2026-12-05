import Base
import ./table.bend as T
import ./arrow_layout.bend as A
import ./utf8.bend as UTF8
import ./parquet_wire.bend as W
import ./parquet_dremel.bend as D
import ./parquet_snappy.bend as Snappy
import ./parquet_gzip.bend as Gzip
import ./parquet_zstd.bend as Zstd

def Bytes() -> Data:
  A.Bytes

def Rows() -> Data:
  T.Rows

def Error() -> Type:
  U32 & String

type Codec is Data:
  Uncompressed{}
  Snappy{}
  Gzip{}
  Zstd{}

def codec_id(c: Codec) -> U32:
  match c:
    case Uncompressed{}: 0
    case Snappy{}: 1
    case Gzip{}: 2
    case Zstd{}: 6

def compress_bytes(c: Codec, raw: Bytes()) -> Result<&1, &1, Error(), Bytes()>:
  match c:
    case Uncompressed{}: Done{raw}
    case Snappy{}: Done{Snappy.encode(raw)}
    case Gzip{}: Done{Gzip.encode(raw)}
    case Zstd{}: Done{Zstd.encode(raw)}

def push_rev(xs: Bytes(), acc: Bytes()) -> Bytes():
  List.reverse.go(&2, U32, xs, acc)

def join_go(parts: List<&2, Bytes()>, acc: Bytes()) -> Bytes():
  match parts:
    case Nil{}: List.reverse(&2, U32, acc)
    case p <> rest: join_go(rest, push_rev(p, acc))

def join(parts: List<&2, Bytes()>) -> Bytes():
  join_go(parts, Nil{})

def byte_count(xs: Bytes(), acc: U32) -> U32:
  A.length_go(U32, xs, acc)

def le32(+x: U32) -> Bytes():
  A.u32(x)

# A U32 varint needs at most five bytes. Compact Thrift zigzags signed integers.
def varint.go(fuel: Nat, +n: U32, small: Bool) -> Bytes():
  match fuel small:
    case 0n _: [n]
    case _ True{}: [n]
    case 1n+p False{}:
      +next = (n >> 7n : U32)
      ((n .&. 127) .|. 128 : U32) <> varint.go(p, next, U32.is_lt(next, 128))

def varint(+n: U32) -> Bytes():
  varint.go(4n, n, U32.is_lt(n, 128))

def number(n: U32) -> Bytes():
  varint((n << 1n : U32))

def list_header(+num: U32, item: U32, short: Bool) -> Bytes():
  match short:
    case True{}: [((num << 4n) .|. item : U32)]
    case False{}: (240 .|. item : U32) <> varint(num)

def structs(+count: U32) -> Bytes():
  list_header(count, 12, U32.is_lt(count, 15))

def binaries(+count: U32) -> Bytes():
  list_header(count, 8, U32.is_lt(count, 15))

def type_id(kind: A.Physical) -> U32:
  match kind:
    case A.Bit{}: 0
    case A.Integer{64, _}: 2
    case A.Integer{_, _}: 1
    case A.Real{32}: 4
    case A.Real{64}: 5
    case _: 6

def push_int_bytes_ok(w: U32, hi: U32, lo: U32, acc: Bytes()) -> Result<&1, &1, Error(), Bytes()>:
  match w:
    case 64: Done{A.push_u32(hi, A.push_u32(lo, acc))}
    case _: Done{A.push_u32(lo, acc)}

def push_int_bytes(ok: Bool, w: U32, hi: U32, lo: U32, acc: Bytes()) -> Result<&1, &1, Error(), Bytes()>:
  match ok:
    case False{}: Fail{(22, "Parquet integer out of range")}
    case True{}: push_int_bytes_ok(w, hi, lo, acc)

def push_binary_checked(+bytes: Bytes(), ok: Bool, acc: Bytes()) -> Result<&1, &1, Error(), Bytes()>:
  match ok:
    case False{}: Fail{(22, "BLOB cell contains a non-byte value")}
    case True{}:
      +n = A.length(U32, bytes)
      Done{push_rev(bytes, A.push_u32(n, acc))}

def push_utf8_result(r: Result<&1, &1, Error(), Bytes()>, acc: Bytes()) -> Result<&1, &1, Error(), Bytes()>:
  match r:
    case Fail{err}: Fail{err}
    case Done{bytes}: push_binary_checked(bytes, True{}, acc)

def push_ts_sec_result(r: W.R(U32 & U32), acc: Bytes()) -> Result<&1, &1, Error(), Bytes()>:
  match r:
    case Fail{err}: Fail{err}
    case Done{Tuple{hi, lo}}: Done{A.push_u32(hi, A.push_u32(lo, acc))}

def push_plain_dt(cell: T.Cell, dt: T.DataType, acc: Bytes()) -> Result<&1, &1, Error(), Bytes()>:
  match cell dt:
    case T.Signed{+hi, +lo} T.TInt{+w, True{}}: push_int_bytes(A.integer_fits(w, True{}, hi, lo), w, hi, lo, acc)
    case T.Unsigned{+hi, +lo} T.TInt{+w, False{}}: push_int_bytes(A.integer_fits(w, False{}, hi, lo), w, hi, lo, acc)
    case T.Float{value} T.TFloat{}: Done{A.push_u32(F32.bits(value), acc)}
    case T.Double{hi, lo} T.TDouble{}: Done{A.push_u32(hi, A.push_u32(lo, acc))}
    case T.Bytes{+bs} T.TBinary{}: push_binary_checked(bs, A.valid_bytes(bs), acc)
    case T.Utf8{s} T.TUtf8{}: push_utf8_result(UTF8.encode(s), acc)
    case T.Date32{days} T.TDate32{}: Done{A.push_u32(days, acc)}
    case T.Timestamp{hi, lo} T.TTimestamp{T.Second{}, _}: push_ts_sec_result(D.ts_sec_to_ms(hi, lo), acc)
    case T.Timestamp{hi, lo} T.TTimestamp{_, _}: Done{A.push_u32(hi, A.push_u32(lo, acc))}
    case T.Decimal128{a, b, c, d} T.TDecimal128{_, _}: Done{D.dec128_to_be16_push(a, b, c, d, acc)}
    case _ _: Fail{(22, "Parquet cell does not match its column type")}

def encode_bool_vals_go(xs: List<&2, T.Cell>, +mask: U32, word: U32, acc: Bytes()) -> Result<&1, &1, Error(), Bytes()>:
  match xs:
    case Nil{}: Done{A.bits_done(U32.is_eq(mask, 1), word, acc)}
    case T.Boolean{b} <> t:
      +full = U32.is_eq(mask, 128)
      +next_word = A.bit_or(b, word, mask)
      encode_bool_vals_go(t, Bool.pick(U32, full, 1, (mask << 1n : U32)), Bool.pick(U32, full, 0, next_word), A.push_if(full, next_word, acc))
    case _ <> _: Fail{(22, "Parquet cell does not match its column type")}

def encode_other_vals_go(xs: List<&2, T.Cell>, +dt: T.DataType, state: Result<&1, &1, Error(), Bytes()>) -> Result<&1, &1, Error(), Bytes()>:
  match xs state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{acc}: Done{List.reverse(&2, U32, acc)}
    case c <> t Done{acc}: encode_other_vals_go(t, dt, push_plain_dt(c, dt, acc))

def encode_plain_values(dt: T.DataType, xs: List<&2, T.Cell>) -> Result<&1, &1, Error(), Bytes()>:
  match dt:
    case T.TBoolean{}: encode_bool_vals_go(xs, 1, 0, Nil{})
    case other: encode_other_vals_go(xs, other, Done{Nil{}})

# 1-bit hybrid RLE/bit-packed definition level encoder (preserved for compact 1-bit levels).
def level_run(n: U32, value: U32) -> Bytes():
  join([varint((n << 1n : U32)), [value]])

type LevelRun is Data:
  NoLevels{}
  RepeatedLevels{count: U32, value: U32}
  PackedLevels{groups: U32, reversed: Bytes()}

def level_flush(run: LevelRun, parts: List<&2, Bytes()>) -> List<&2, Bytes()>:
  match run:
    case NoLevels{}: parts
    case RepeatedLevels{n, value}: level_run(n, value) <> parts
    case PackedLevels{n, bytes}:
      join([varint(((n << 1n) .|. 1 : U32)), List.reverse(&2, U32, bytes)]) <> parts

type LevelState is Data:
  LevelState{run: LevelRun, parts: List<&2, Bytes()>}

def level_repeat(count: U32, bits: U32, n: U32, value: U32, parts: List<&2, Bytes()>, same: Bool) -> LevelState:
  match same:
    case True{}: LevelState{RepeatedLevels{(n + count : U32), value}, parts}
    case False{}: LevelState{RepeatedLevels{count, (bits .&. 1 : U32)}, level_flush(RepeatedLevels{n, value}, parts)}

def level_push(count: U32, +bits: U32, state: LevelState, uniform: Bool) -> LevelState:
  match state uniform:
    case LevelState{RepeatedLevels{n, +value}, parts} True{}:
      level_repeat(count, bits, n, value, parts, U32.is_eq(value, (bits .&. 1 : U32)))
    case LevelState{old, parts} True{}: LevelState{RepeatedLevels{count, (bits .&. 1 : U32)}, level_flush(old, parts)}
    case LevelState{PackedLevels{n, bytes}, parts} False{}: LevelState{PackedLevels{(n + 1 : U32), bits <> bytes}, parts}
    case LevelState{old, parts} False{}: LevelState{PackedLevels{1, [bits]}, level_flush(old, parts)}

def level_emit(count: U32, full_mask: U32, +bits: U32, state: LevelState) -> LevelState:
  uniform = U32.is_zero(bits) || U32.is_eq(bits, full_mask)
  level_push(count, bits, state, uniform)

def level_result(state: LevelState) -> Bytes():
  LevelState{run, parts} = state
  join(List.reverse(&2, Bytes(), level_flush(run, parts)))

def level_finish(count: U32, mask: U32, bits: U32, state: LevelState) -> Bytes():
  match count:
    case 0: level_result(state)
    case n: level_result(level_emit(n, (mask - 1 : U32), bits, state))

def level_step_state(full: Bool, bits: U32, state: LevelState) -> LevelState:
  match full:
    case True{}: level_emit(8, 255, bits, state)
    case False{}: state

def levels.go(xs: Bytes(), count: U32, +mask: U32, bits: U32, state: LevelState) -> Bytes():
  match xs:
    case Nil{}: level_finish(count, mask, bits, state)
    case h <> t:
      +full = U32.is_eq(mask, 128)
      +next_bits = A.bit_or(U32.is_ne(h, 0), bits, mask)
      levels.go(t, Bool.pick(U32, full, 0, U32.inc(count)), Bool.pick(U32, full, 1, (mask << 1n : U32)), Bool.pick(U32, full, 0, next_bits), level_step_state(full, next_bits, state))

def level_bytes(xs: Bytes()) -> Bytes():
  levels.go(xs, 0, 1, 0, LevelState{NoLevels{}, Nil{}})

# General RLE encoder for multi-bit Dremel repetition/definition levels (max_level >= 2).
def rle_val_bytes(byte_w: U32, +v: U32) -> Bytes():
  match byte_w:
    case 1: [(v .&. 255 : U32)]
    case _: [(v .&. 255 : U32), ((v >> 8n : U32) .&. 255 : U32)]

def rle_emit(byte_w: U32, count: U32, val: U32) -> Bytes():
  join([varint((count << 1n : U32)), rle_val_bytes(byte_w, val)])

type RleState is Data:
  RleState{cur: U32, count: U32, parts: List<&2, Bytes()>}

def rle_multi_step(same: Bool, h: U32, cur: U32, count: U32, byte_w: U32, parts: List<&2, Bytes()>) -> RleState:
  match same:
    case True{}: RleState{cur, U32.inc(count), parts}
    case False{}: RleState{h, 1, rle_emit(byte_w, count, cur) <> parts}

def rle_multi_go(xs: Bytes(), +byte_w: U32, st: RleState) -> Bytes():
  match xs st:
    case Nil{} RleState{cur, count, parts}: join(List.reverse(&2, Bytes(), rle_emit(byte_w, count, cur) <> parts))
    case +h <> t RleState{+cur, count, parts}:
      rle_multi_go(t, byte_w, rle_multi_step(U32.is_eq(h, cur), h, cur, count, byte_w, parts))

def rle_multi(byte_w: U32, xs: Bytes()) -> Bytes():
  match xs:
    case Nil{}: Nil{}
    case h <> t: rle_multi_go(t, byte_w, RleState{h, 1, Nil{}})

def encode_levels_section(max_lvl: U32, xs: Bytes()) -> Bytes():
  match max_lvl:
    case 0: Nil{}
    case 1:
      +enc = level_bytes(xs)
      join([le32(A.length(U32, enc)), enc])
    case +m:
      bw = ((D.bit_width(m) + 7 : U32) >> 3n : U32)
      +enc = rle_multi(bw, xs)
      join([le32(A.length(U32, enc)), enc])

# Compact field tags contain the field-ID delta and the wire type.
def i32_field(delta: U32, n: U32) -> Bytes():
  ((delta << 4n) .|. 5 : U32) <> number(n)

def i64_field(delta: U32, n: U32) -> Bytes():
  ((delta << 4n) .|. 6 : U32) <> number(n)

def data_page(rows: U32, +payload: Bytes()) -> Bytes():
  +size = number(A.length(U32, payload))
  # PageHeader, then DataPageHeader with PLAIN values and RLE levels.
  join([[21, 0, 21], size, [21], size, [44, 21], number(rows), [21, 0, 21, 6, 21, 6, 0, 0], payload])

type PageResult is Data:
  PageResult{bytes: Bytes(), uncomp_size: U32, comp_size: U32}

def data_page_with(codec: Codec, num_values: U32, +raw_payload: Bytes()) -> Result<&1, &1, Error(), PageResult>:
  +uncomp_len = A.length(U32, raw_payload)
  do Result<&1, &1, Error(), PageResult>:
    +comp : Bytes() <- compress_bytes(codec, raw_payload)
    +comp_len : U32 = A.length(U32, comp)
    +hdr : Bytes() = join([[21, 0, 21], number(uncomp_len), [21], number(comp_len),
      [44, 21], number(num_values), [21, 0, 21, 6, 21, 6, 0, 0]])
    +hdr_len : U32 = A.length(U32, hdr)
    return PageResult{join([hdr, comp]), (hdr_len + uncomp_len : U32), (hdr_len + comp_len : U32)}

def converted_unsigned(width: U32) -> U32:
  match width:
    case 8: 11
    case 16: 12
    case 32: 13
    case 64: 14
    case _: 0

def converted_signed(width: U32) -> U32:
  match width:
    case 8: 15
    case _: 16

def converted_int(width: U32, signed: Bool) -> U32:
  match signed:
    case False{}: converted_unsigned(width)
    case True{}: converted_signed(width)

def annotation(kind: A.Physical) -> Bytes():
  match kind:
    case A.Utf8Type{}:
      # ConvertedType.UTF8 and LogicalType.STRING.
      join([i32_field(2, 0), [76, 28, 0, 0]])
    case A.Integer{32, True{}}: Nil{}
    case A.Integer{64, True{}}: Nil{}
    case A.Integer{+width, +signed}:
      # LogicalType.INTEGER contains a bitWidth byte and isSigned boolean.
      bool_field = Bool.pick(U32, signed, 17, 18)
      join([i32_field(2, converted_int(width, signed)), [76, 172, 19, width, bool_field, 0, 0]])
    case _: Nil{}

def leaf(+kind: A.Physical, name: Bytes()) -> Bytes():
  # SchemaElement with OPTIONAL repetition, a name and any type annotation.
  join([i32_field(1, type_id(kind)), i32_field(2, 1), [24], name, annotation(kind), [0]])

# Full Thrift Compact SchemaElement serialization for logical and nested SchemaNodes.
def encode_utf8_len(s: String) -> Result<&1, &1, Error(), Bytes()>:
  do Result<&1, &1, Error(), Bytes()>:
    +raw : Bytes() <- UTF8.encode(s)
    return join([varint(A.length(U32, raw)), raw])

def dt_annotation(dt: T.DataType) -> Bytes():
  match dt:
    case T.TUtf8{}: join([i32_field(2, 0), [76, 28, 0, 0]])
    case T.TInt{32, True{}}: Nil{}
    case T.TInt{64, True{}}: Nil{}
    case T.TInt{+width, +signed}:
      bool_field = Bool.pick(U32, signed, 17, 18)
      join([i32_field(2, converted_int(width, signed)), [76, 172, 19, width, bool_field, 0, 0]])
    case T.TDate32{}: join([i32_field(2, 6), [76, 108, 0, 0]])
    case T.TTimestamp{T.Second{}, tz}:
      utc_b = Bool.pick(U32, Maybe.is_some(&2, String, tz), 17, 18)
      join([i32_field(2, 9), [76, 140, utc_b, 28, 28, 0, 0, 0, 0]])
    case T.TTimestamp{T.Millisecond{}, tz}:
      utc_b = Bool.pick(U32, Maybe.is_some(&2, String, tz), 17, 18)
      join([i32_field(2, 9), [76, 140, utc_b, 28, 28, 0, 0, 0, 0]])
    case T.TTimestamp{T.Microsecond{}, tz}:
      utc_b = Bool.pick(U32, Maybe.is_some(&2, String, tz), 17, 18)
      join([i32_field(2, 10), [76, 140, utc_b, 28, 44, 0, 0, 0, 0]])
    case T.TTimestamp{T.Nanosecond{}, tz}:
      utc_b = Bool.pick(U32, Maybe.is_some(&2, String, tz), 17, 18)
      # No ConvertedType for NANOS; LogicalType field 10 is delta 6 from name (field 4): (6<<4)|12 = 108.
      [108, 140, utc_b, 28, 60, 0, 0, 0, 0]
    case _: Nil{}

def schema_leaf_elem(dt: T.DataType, phys: U32, rep: U32, name_bin: Bytes()) -> Bytes():
  match dt:
    case T.TDecimal128{+p, +s}:
      # type=7(FLBA), type_length=16, rep, name, converted=5, scale=s, precision=p, logicalType=DECIMAL{1:s, 2:p}.
      join([i32_field(1, 7), i32_field(1, 16), i32_field(1, rep), [24], name_bin,
        i32_field(2, 5), i32_field(1, s), i32_field(1, p), [44, 92], i32_field(1, s), i32_field(1, p), [0, 0, 0]])
    case other:
      join([i32_field(1, phys), i32_field(2, rep), [24], name_bin, dt_annotation(other), [0]])

type SchemaElems is Data:
  SchemaElems{bytes: Bytes(), count: U32}

def se_bytes(e: SchemaElems) -> Bytes():
  SchemaElems{b, _} = e
  b

def se_count(e: SchemaElems) -> U32:
  SchemaElems{_, c} = e
  c

def last_path_name(path: List<&2, String>, fallback: String) -> String:
  match path:
    case Nil{}: fallback
    case h <> Nil{}: h
    case _ <> t: last_path_name(t, fallback)

def schema_elems_go(+depth: Nat, fs: List<&2, D.SchemaField>, node: Maybe<&2, D.SchemaNode>, rep: U32, acc: List<&2, Bytes()>, count: U32) -> Result<&1, &1, Error(), SchemaElems>:
  match depth fs node:
    case 0n _ _: Fail{(22, "Parquet schema nesting depth exceeded")}
    case 1n+ _ _ Some{D.SLeaf{D.LeafSpec{path, dt, phys, _, _, _, _}}}:
      do Result<&1, &1, Error(), SchemaElems>:
        nb : Bytes() <- encode_utf8_len(last_path_name(path, ""))
        return SchemaElems{schema_leaf_elem(dt, phys, rep, nb), 1}
    case 1n+ +d _ Some{D.SList{name, _, _, _, enl, elem, _}}:
      do Result<&1, &1, Error(), SchemaElems>:
        nb : Bytes() <- encode_utf8_len(name)
        outer : Bytes() = join([i32_field(3, rep), [24], nb, i32_field(1, 1), i32_field(1, 3), [76, 60, 0, 0, 0]])
        middle : Bytes() = join([i32_field(3, 2), [24, 4, 108, 105, 115, 116], i32_field(1, 1), [0]])
        +inner : SchemaElems <- schema_elems_go(d, Nil{}, Some{elem}, Bool.pick(U32, enl, 1, 0), Nil{}, 0)
        return SchemaElems{join([outer, middle, se_bytes(inner)]), (2 + se_count(inner) : U32)}
    case 1n+ +d _ Some{D.SStruct{name, _, _, +cfs, _}}:
      do Result<&1, &1, Error(), SchemaElems>:
        nb : Bytes() <- encode_utf8_len(name)
        nch : U32 = A.length(D.SchemaField, cfs)
        hdr : Bytes() = join([i32_field(3, rep), [24], nb, i32_field(1, nch), [0]])
        +inner : SchemaElems <- schema_elems_go(d, cfs, None{}, 1, Nil{}, 0)
        return SchemaElems{join([hdr, se_bytes(inner)]), U32.inc(se_count(inner))}
    case 1n+ +d _ Some{D.SMap{name, _, _, _, vnl, kn, vn, _}}:
      do Result<&1, &1, Error(), SchemaElems>:
        nb : Bytes() <- encode_utf8_len(name)
        outer : Bytes() = join([i32_field(3, rep), [24], nb, i32_field(1, 1), i32_field(1, 1), [76, 44, 0, 0, 0]])
        middle : Bytes() = join([i32_field(3, 2), [24, 9, 107, 101, 121, 95, 118, 97, 108, 117, 101], i32_field(1, 2), [0]])
        +ke : SchemaElems <- schema_elems_go(d, Nil{}, Some{kn}, 0, Nil{}, 0)
        +ve : SchemaElems <- schema_elems_go(d, Nil{}, Some{vn}, Bool.pick(U32, vnl, 1, 0), Nil{}, 0)
        return SchemaElems{join([outer, middle, se_bytes(ke), se_bytes(ve)]), (2 + se_count(ke) + se_count(ve) : U32)}
    case 1n+ _ Nil{} None{}:
      Done{SchemaElems{join(List.reverse(&2, Bytes(), acc)), count}}
    case 1n+ +d Con{Tuple{_, Tuple{fnl, sub}}, tail} None{}:
      do Result<&1, &1, Error(), SchemaElems>:
        +sub_e : SchemaElems <- schema_elems_go(d, Nil{}, Some{sub}, Bool.pick(U32, fnl, 1, 0), Nil{}, 0)
        schema_elems_go(depth, tail, None{}, 1, se_bytes(sub_e) <> acc, (count + se_count(sub_e) : U32))

def encode_path_list(path: List<&2, String>, acc: List<&2, Bytes()>) -> Result<&1, &1, Error(), Bytes()>:
  match path:
    case Nil{}: Done{join(List.reverse(&2, Bytes(), acc))}
    case seg <> rest:
      do Result<&1, &1, Error(), Bytes()>:
        b : Bytes() <- encode_utf8_len(seg)
        encode_path_list(rest, b <> acc)

def column_chunk_meta(phys: U32, +path: List<&2, String>, codec: Codec, num_values: U32, uncomp_size: U32, comp_size: U32, offset: U32) -> Result<&1, &1, Error(), Bytes()>:
  do Result<&1, &1, Error(), Bytes()>:
    path_bytes : Bytes() <- encode_path_list(path, Nil{})
    n_path : U32 = A.length(String, path)
    # ColumnChunk.file_offset (field 2 = 0) and inline ColumnMetaData (field 3):
    # type(1), encodings(2)=[PLAIN,RLE], path_in_schema(3), codec(4), num_values(5),
    # total_uncompressed_size(6), total_compressed_size(7), data_page_offset(9).
    return join([i64_field(2, 0), [28], i32_field(1, phys), [25, 37, 0, 6, 25], binaries(n_path), path_bytes,
      i32_field(1, codec_id(codec)), i64_field(1, num_values), i64_field(1, uncomp_size), i64_field(1, comp_size),
      i64_field(2, offset), [0, 0]])

def within_limit(ok: Bool) -> Result<&1, &1, Error(), Unit>:
  match ok:
    case True{}: Done{Unit{}}
    case False{}: Fail{(75, "Parquet writer supports files smaller than 2 GiB")}

type CompiledSchema is Data:
  CompiledSchema{cols: List<&2, T.Column>, nodes: List<&2, D.SchemaNode>, schema_bytes: Bytes(), total_elements: U32, top_count: U32}

type CompiledCol is Data:
  CompiledCol{node: D.SchemaNode, elems: SchemaElems}

def cc_node(c: CompiledCol) -> D.SchemaNode:
  CompiledCol{n, _} = c
  n

def cc_elems(c: CompiledCol) -> SchemaElems:
  CompiledCol{_, e} = c
  e

def compile_one_col(parsed: Maybe<&2, T.DataType>, name: String, sql_type: String) -> Result<&1, &1, Error(), CompiledCol>:
  match parsed:
    case None{}: Fail{(22, "Unsupported Parquet column type " ++ sql_type)}
    case Some{dt}:
      do Result<&1, &1, Error(), CompiledCol>:
        +node : D.SchemaNode <- D.schema_from_dtype(name, dt, True{})
        se : SchemaElems <- schema_elems_go(64n, Nil{}, Some{node}, 1, Nil{}, 0)
        return CompiledCol{node, se}

def compile_cols_go(cols: List<&2, T.Column>, nodes_acc: List<&2, D.SchemaNode>, bytes_acc: List<&2, Bytes()>, elem_count: U32, top_count: U32) -> Result<&1, &1, Error(), CompiledSchema>:
  match cols:
    case Nil{}:
      Done{CompiledSchema{Nil{}, List.reverse(&2, D.SchemaNode, nodes_acc), join(List.reverse(&2, Bytes(), bytes_acc)), elem_count, top_count}}
    case T.Column{+name, +sql_type} <> rest:
      do Result<&1, &1, Error(), CompiledSchema>:
        +cc : CompiledCol <- compile_one_col(T.parse_type(sql_type), name, sql_type)
        +se : SchemaElems = cc_elems(cc)
        compile_cols_go(rest, cc_node(cc) <> nodes_acc, se_bytes(se) <> bytes_acc, (elem_count + se_count(se) : U32), U32.inc(top_count))

def attach_cols(cols: List<&2, T.Column>, cs: CompiledSchema) -> CompiledSchema:
  CompiledSchema{_, nodes, sb, te, tc} = cs
  CompiledSchema{cols, nodes, sb, te, tc}

def compile_schema(cols: List<&2, T.Column>) -> Result<&1, &1, Error(), CompiledSchema>:
  match cols:
    case Nil{}: Fail{(22, "Parquet requires at least one column")}
    case +cs:
      do Result<&1, &1, Error(), CompiledSchema>:
        compiled : CompiledSchema <- compile_cols_go(cs, Nil{}, Nil{}, 0, 0)
        return attach_cols(cs, compiled)

def remaining(rows: Rows()) -> Result<&1, &1, Error(), Unit>:
  match rows:
    case Nil{}: Done{Unit{}}
    case Nil{} <> rest: remaining(rest)
    case _: Fail{(22, "Parquet row has too many cells")}

type LeafColAcc is Data:
  LeafColAcc{offset: U32, uncomp_total: U32, chunks_rev: List<&2, Bytes()>, pages_rev: List<&2, Bytes()>, leaf_count: U32}

def encode_leaf_finish(pr: PageResult, phys: U32, path: List<&2, String>, codec: Codec, num_values: U32, +offset: U32, uncomp_total: U32, chunks_rev: List<&2, Bytes()>, pages_rev: List<&2, Bytes()>, lcnt: U32) -> Result<&1, &1, Error(), LeafColAcc>:
  PageResult{pbytes, +usz, +csz} = pr
  do Result<&1, &1, Error(), LeafColAcc>:
    within_limit(U32.is_le(csz, (2147483647 - offset : U32)))
    chunk : Bytes() <- column_chunk_meta(phys, path, codec, num_values, usz, csz, offset)
    return LeafColAcc{(offset + csz : U32), (uncomp_total + usz : U32), chunk <> chunks_rev, pbytes <> pages_rev, U32.inc(lcnt)}

def encode_leaf_stream(spec: D.LeafSpec, stream: D.LeafStream, +codec: Codec, st: LeafColAcc) -> Result<&1, &1, Error(), LeafColAcc>:
  D.LeafSpec{path, dt, phys, _, _, +max_def, +max_rep} = spec
  D.LeafStream{reps, +defs, vals} = stream
  LeafColAcc{+offset, uncomp_total, chunks_rev, pages_rev, lcnt} = st
  +num_values = A.length(U32, defs)
  rep_sec = encode_levels_section(max_rep, reps)
  def_sec = encode_levels_section(max_def, defs)
  do Result<&1, &1, Error(), LeafColAcc>:
    val_bytes : Bytes() <- encode_plain_values(dt, vals)
    pr : PageResult <- data_page_with(codec, num_values, join([rep_sec, def_sec, val_bytes]))
    encode_leaf_finish(pr, phys, path, codec, num_values, offset, uncomp_total, chunks_rev, pages_rev, lcnt)

def encode_leaf_streams(specs: List<&2, D.LeafSpec>, streams: List<&2, D.LeafStream>, +codec: Codec, state: Result<&1, &1, Error(), LeafColAcc>) -> Result<&1, &1, Error(), LeafColAcc>:
  match specs streams state:
    case _ _ Fail{err}: Fail{err}
    case Nil{} Nil{} Done{st}: Done{st}
    case sp <> spt strm <> strmt Done{acc}:
      encode_leaf_streams(spt, strmt, codec, encode_leaf_stream(sp, strm, codec, acc))
    case _ _ _: Fail{(22, "Parquet leaf stream count mismatch")}

def split_cells(s: A.Split) -> List<&2, T.Cell>:
  A.Parts{cells, _} = s
  cells

def split_rows(s: A.Split) -> Rows():
  A.Parts{_, rows} = s
  rows

def encode_rg_nodes(nodes: List<&2, D.SchemaNode>, rows: Rows(), +codec: Codec, st: LeafColAcc) -> Result<&1, &1, Error(), LeafColAcc>:
  match nodes:
    case Nil{}:
      do Result<&1, &1, Error(), LeafColAcc>:
        remaining(rows)
        return st
    case +node <> rest:
      do Result<&1, &1, Error(), LeafColAcc>:
        +sp : A.Split <- A.first_column(rows)
        streams : List<&2, D.LeafStream> <- D.shred_column(node, split_cells(sp))
        next_st : LeafColAcc <- encode_leaf_streams(D.collect_leaves(node), streams, codec, Done{st})
        encode_rg_nodes(rest, split_rows(sp), codec, next_st)

type RowGroupEncoded is Data:
  RowGroupEncoded{pages: Bytes(), group_meta: Bytes(), next_offset: U32}

def build_rg_encoded(st: LeafColAcc, nrows: U32) -> RowGroupEncoded:
  LeafColAcc{next_off, uncomp_total, chunks_rev, pages_rev, lcnt} = st
  group = join([[25], structs(lcnt), join(List.reverse(&2, Bytes(), chunks_rev)),
    [22], number(uncomp_total), [22], number(nrows), [0]])
  RowGroupEncoded{join(List.reverse(&2, Bytes(), pages_rev)), group, next_off}

def encode_row_group(schema: CompiledSchema, +rows: Rows(), offset: U32, codec: Codec) -> Result<&1, &1, Error(), RowGroupEncoded>:
  CompiledSchema{_, nodes, _, _, _} = schema
  +nrows = A.length(List<&2, T.Cell>, rows)
  do Result<&1, &1, Error(), RowGroupEncoded>:
    within_limit(U32.is_lt(nrows, 2147483648))
    st : LeafColAcc <- encode_rg_nodes(nodes, rows, codec, LeafColAcc{offset, 0, Nil{}, Nil{}, 0})
    return build_rg_encoded(st, nrows)

def magic() -> Bytes():
  [80, 65, 82, 49]

def encode_groups_list(+groups: List<&2, Bytes()>) -> Bytes():
  match groups:
    case Nil{}: [12]
    case gs: join([structs(A.length(Bytes(), gs)), join(gs)])

def encode_footer_bytes(schema: CompiledSchema, total_rows: U32, groups: List<&2, Bytes()>, +end_offset: U32) -> Result<&1, &1, Error(), Bytes()>:
  CompiledSchema{_, _, sb, total_elems, top_count} = schema
  +foot = join([[21, 2, 25], structs(U32.inc(total_elems)), [72, 6, 115, 99, 104, 101, 109, 97, 21],
    number(top_count), [0], sb, [22], number(total_rows), [25], encode_groups_list(groups), [0]])
  +length = A.length(U32, foot)
  do Result<&1, &1, Error(), Bytes()>:
    within_limit(U32.is_le((length + 8 : U32), (2147483647 - end_offset : U32)))
    return join([foot, le32(length), magic()])

def assemble_rg_tail(schema: CompiledSchema, nrows: U32, rg: RowGroupEncoded) -> Result<&1, &1, Error(), Bytes()>:
  RowGroupEncoded{pages, gmeta, end_off} = rg
  do Result<&1, &1, Error(), Bytes()>:
    tail : Bytes() <- encode_footer_bytes(schema, nrows, [gmeta], end_off)
    return join([magic(), pages, tail])

def assemble_single_rg(+schema: CompiledSchema, +rows: Rows(), codec: Codec) -> Result<&1, &1, Error(), Bytes()>:
  match rows:
    case Nil{}:
      do Result<&1, &1, Error(), Bytes()>:
        tail : Bytes() <- encode_footer_bytes(schema, 0, Nil{}, 4)
        return join([magic(), tail])
    case +non_empty:
      +nrows = A.length(List<&2, T.Cell>, non_empty)
      do Result<&1, &1, Error(), Bytes()>:
        rg : RowGroupEncoded <- encode_row_group(schema, non_empty, 4, codec)
        assemble_rg_tail(schema, nrows, rg)

def encode_with(table: T.Table, codec: Codec) -> Result<&1, &1, (U32 & String), List<&2, U32>>:
  T.Table{cols, rows} = table
  do Result<&1, &1, Error(), Bytes()>:
    schema : CompiledSchema <- compile_schema(cols)
    assemble_single_rg(schema, rows, codec)

def write_bytes_with(table: T.Table, codec: Codec) -> Result<&1, &1, (U32 & String), List<&2, U32>>:
  encode_with(table, codec)

def encode(table: T.Table) -> Result<&1, &1, (U32 & String), List<&2, U32>>:
  encode_with(table, Uncompressed{})
