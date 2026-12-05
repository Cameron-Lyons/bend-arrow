import Base
import ./table.bend as T
import ./arrow_layout.bend as A
import ./ipc_flatbuffer.bend as F
import ./ipc_array.bend as ArrayData
import ./ipc_dictionary.bend as D
import ./utf8.bend as UTF8

type Field is Data:
  Field{name: String, kind: T.DataType, nullable: Bool, encoding: D.Encoding, children: List<&2, Field>}

def Fields() -> Data:
  List<&2, Field>

def Rows() -> Data:
  List<&2, List<&2, T.Cell>>

def columns(fields: Fields) -> List<&2, T.Column>:
  match fields:
    case Nil{}: Nil{}
    case Field{name, k, _, _, _} <> t: T.Column{name, T.format_type(k)} <> columns(t)

def physical_int(+o: F.Object) -> F.R(A.Physical):
  do F.R<A.Physical>:
    +w : U32 <- F.scalar(o, 0, 4)
    +s : U32 <- F.scalar(o, 1, 1)
    F.check(U32.is_eq(w, 8) || U32.is_eq(w, 16) || U32.is_eq(w, 32) || U32.is_eq(w, 64), "unsupported integer width")
    F.check(U32.is_le(s, 1), "invalid integer signedness")
    return A.Integer{w, U32.is_eq(s, 1)}

def index_type(+r: F.Region, pos: U32) -> F.R(A.Physical):
  match pos:
    case 0: Done{A.Integer{32, True{}}}
    case p:
      do F.R<A.Physical>:
        target : U32 <- F.indirect(r, p)
        obj : F.Object <- F.object(r, target)
        physical_int(obj)

def encoding(+r: F.Region, pos: U32) -> F.R(D.Encoding):
  match pos:
    case 0: Done{D.Plain{}}
    case p:
      do F.R<D.Encoding>:
        target : U32 <- F.indirect(r, p)
        +obj : F.Object <- F.object(r, target)
        id : String <- D.id(obj)
        tag : U32 <- F.scalar(obj, 3, 2)
        F.check(U32.is_zero(tag), "unsupported dictionary kind")
        idx : U32 <- F.slot(obj, 1, 4)
        ty : A.Physical <- index_type(r, idx)
        return D.Encoded{id, ty}

def ascii_equal(s: String, bs: F.Bytes, length: U32) -> Bool:
  match s bs length:
    case SNil{} _ 0: True{}
    case _ _ 0: False{}
    case SCon{Chr{c}, t} b <> rest k: U32.is_eq(c, b) && ascii_equal(t, rest, (k - 1 : U32))
    case _ _ _: False{}

def metadata_key(r: F.Region, pos: U32, length: U32, unsupported: String) -> F.R(Unit):
  match unsupported:
    case SNil{}: Done{Unit{}}
    case +key:
      do F.R<Unit>:
        bs : F.Bytes <- F.suffix(r, (pos + 4 : U32))
        F.check(Bool.not(ascii_equal(key, bs, length)), "unsupported metadata key " ++ key)

# T.Table has no metadata slots. Check every key/value reference and string
# boundary without copying application payloads (which may contain any bytes).
def metadata_entries(n: Nat, +r: F.Region, +pos: U32, +unsupported: String) -> F.R(Unit):
  match n:
    case 0n: Done{Unit{}}
    case 1n+k:
      do F.R<Unit>:
        target : U32 <- F.indirect(r, pos)
        +entry : F.Object <- F.object(r, target)
        +key : U32 <- F.ref(entry, 0)
        key_len : U32 <- F.text_length(r, key)
        metadata_key(r, key, key_len, unsupported)
        value : U32 <- F.ref(entry, 1)
        _ : U32 <- F.text_length(r, value)
        metadata_entries(k, r, (pos + 4 : U32), unsupported)

def metadata_vector(r: F.Region, vec: F.Vector, unsupported: String) -> F.R(Unit):
  F.Vector{pos, n} = vec
  metadata_entries(U32.to_nat(n), r, pos, unsupported)

def metadata(+o: F.Object, slot: U32, unsupported: String) -> F.R(Unit):
  do F.R<Unit>:
    vec : F.Vector <- F.vector(o, slot, 4)
    metadata_vector(F.data(o), vec, unsupported)

def check_no_children(children: Fields) -> F.R(Unit):
  match children:
    case Nil{}: Done{Unit{}}
    case _ <> _: F.fail(Unit, "unexpected child fields on scalar type")

def decimal_bitwidth(+r: F.Region, pos: U32) -> F.R(U32):
  match pos:
    case 0: Done{128}
    case p: F.at(r, p, 4)

# In Arrow Schema.fbs, Date.unit defaults to MILLISECOND (1), so an absent slot means Date64.
def date_unit(+r: F.Region, pos: U32) -> F.R(U32):
  match pos:
    case 0: Done{1}
    case p: F.at(r, p, 2)

def time_unit(code: U32) -> F.R(T.TimeUnit):
  match code:
    case 0: Done{T.Second{}}
    case 1: Done{T.Millisecond{}}
    case 2: Done{T.Microsecond{}}
    case 3: Done{T.Nanosecond{}}
    case _: F.fail(T.TimeUnit, "unsupported timestamp unit")

def non_empty_tz(s: String) -> Maybe<&2, String>:
  match s:
    case SNil{}: None{}
    case non_empty: Some{non_empty}

def optional_tz(+r: F.Region, pos: U32) -> F.R(Maybe<&2, String>):
  match pos:
    case 0: Done{None{}}
    case p:
      do F.R<Maybe<&2, String>>:
        target : U32 <- F.indirect(r, p)
        bs : F.Bytes <- F.text(r, target)
        s : String <- UTF8.decode(bs)
        return non_empty_tz(s)

def struct_fields_of(children: Fields) -> List<&2, T.StructField>:
  match children:
    case Nil{}: Nil{}
    case Field{name, dt, nl, _, _} <> rest: T.struct_field(name, dt, nl) <> struct_fields_of(rest)

def list_datatype(children: Fields) -> F.R(T.DataType):
  match children:
    case Field{_, et, nl, _, _} <> Nil{}: Done{T.TList{et, nl}}
    case _: F.fail(T.DataType, "List type requires exactly one child field")

def map_datatype(children: Fields) -> F.R(T.DataType):
  match children:
    case Field{_, T.TStruct{_}, False{}, D.Plain{}, Field{_, kt, False{}, _, _} <> Field{_, vt, vnl, _, _} <> Nil{}} <> Nil{}:
      Done{T.TMap{kt, vt, vnl}}
    case _: F.fail(T.DataType, "Map type requires a non-nullable entries struct with non-nullable key and value")

def field_datatype(tag: U32, +o: F.Object, children: Fields) -> F.R(T.DataType):
  match tag:
    case 2:
      do F.R<T.DataType>:
        check_no_children(children)
        +w : U32 <- F.scalar(o, 0, 4)
        +s : U32 <- F.scalar(o, 1, 1)
        F.check(U32.is_eq(w, 8) || U32.is_eq(w, 16) || U32.is_eq(w, 32) || U32.is_eq(w, 64), "unsupported integer width")
        F.check(U32.is_le(s, 1), "invalid integer signedness")
        return T.TInt{w, U32.is_eq(s, 1)}
    case 3:
      do F.R<T.DataType>:
        check_no_children(children)
        +precision : U32 <- F.scalar(o, 0, 2)
        F.check(U32.is_eq(precision, 1) || U32.is_eq(precision, 2), "unsupported floating-point precision")
        return Bool.pick(T.DataType, U32.is_eq(precision, 1), T.TFloat{}, T.TDouble{})
    case 4:
      do F.R<T.DataType>:
        check_no_children(children)
        return T.TBinary{}
    case 5:
      do F.R<T.DataType>:
        check_no_children(children)
        return T.TUtf8{}
    case 6:
      do F.R<T.DataType>:
        check_no_children(children)
        return T.TBoolean{}
    case 7:
      do F.R<T.DataType>:
        check_no_children(children)
        +prec : U32 <- F.scalar(o, 0, 4)
        scale : U32 <- F.scalar(o, 1, 4)
        bw_slot : U32 <- F.slot(o, 2, 4)
        bw : U32 <- decimal_bitwidth(F.data(o), bw_slot)
        F.check(U32.is_eq(bw, 128) && U32.is_ge(prec, 1) && U32.is_le(prec, 38), "unsupported Decimal type")
        return T.TDecimal128{prec, scale}
    case 8:
      do F.R<T.DataType>:
        check_no_children(children)
        u_slot : U32 <- F.slot(o, 0, 2)
        u : U32 <- date_unit(F.data(o), u_slot)
        F.check(U32.is_zero(u), "only Date32 (DAY) is supported")
        return T.TDate32{}
    case 10:
      do F.R<T.DataType>:
        check_no_children(children)
        u_code : U32 <- F.scalar(o, 0, 2)
        unit : T.TimeUnit <- time_unit(u_code)
        tz_slot : U32 <- F.slot(o, 1, 4)
        tz : Maybe<&2, String> <- optional_tz(F.data(o), tz_slot)
        return T.TTimestamp{unit, tz}
    case 12: list_datatype(children)
    case 13: Done{T.TStruct{struct_fields_of(children)}}
    case 17: map_datatype(children)
    case _: F.fail(T.DataType, "unsupported field type")

def vec_start(v: F.Vector) -> U32:
  F.Vector{start, _} = v
  start

def vec_count(v: F.Vector) -> U32:
  F.Vector{_, count} = v
  count

def read_fields_go(+depth: Nat, n: Nat, +r: F.Region, +pos: U32, acc: Fields) -> F.R(Fields):
  match depth n:
    case 0n _: F.fail(Fields, "schema nesting depth exceeded")
    case _ 0n: Done{List.reverse(&2, Field, acc)}
    case 1n+ +d 1n+k:
      do F.R<Fields>:
        target : U32 <- F.indirect(r, pos)
        +o : F.Object <- F.object(r, target)
        dict : U32 <- F.slot(o, 4, 4)
        enc : D.Encoding <- encoding(r, dict)
        +cvec : F.Vector <- F.vector(o, 5, 4)
        +children : Fields <- read_fields_go(d, U32.to_nat(vec_count(cvec)), r, vec_start(cvec), Nil{})
        metadata(o, 6, "ARROW:extension:name")
        name_pos : U32 <- F.ref(o, 0)
        name_bytes : F.Bytes <- F.text(r, name_pos)
        name : String <- UTF8.decode(name_bytes)
        +nullable : U32 <- F.scalar(o, 1, 1)
        F.check(U32.is_le(nullable, 1), "invalid nullable flag")
        tag : U32 <- F.scalar(o, 2, 1)
        spec : U32 <- F.ref(o, 3)
        ty : F.Object <- F.object(r, spec)
        kind : T.DataType <- field_datatype(tag, ty, children)
        read_fields_go(depth, k, r, (pos + 4 : U32), Field{name, kind, U32.is_ne(nullable, 0), enc, children} <> acc)

def schema_fields(r: F.Region, vec: F.Vector) -> F.R(Fields):
  F.Vector{start, count} = vec
  read_fields_go(64n, U32.to_nat(count), r, start, Nil{})

def check_features(n: Nat, +r: F.Region, +pos: U32) -> F.R(Unit):
  match n:
    case 0n: Done{Unit{}}
    case 1n+k:
      do F.R<Unit>:
        feature : U32 <- F.at(r, pos, 8)
        F.check(U32.is_le(feature, 1), "schema requests unsupported features")
        check_features(k, r, (pos + 8 : U32))

def feature_vector(r: F.Region, v: F.Vector) -> F.R(Unit):
  F.Vector{pos, n} = v
  check_features(U32.to_nat(n), r, pos)

def features(+o: F.Object) -> F.R(Unit):
  do F.R<Unit>:
    v : F.Vector <- F.vector(o, 3, 8)
    feature_vector(F.data(o), v)

def schema(+o: F.Object) -> F.R(Fields):
  do F.R<Fields>:
    endian : U32 <- F.scalar(o, 0, 2)
    F.check(U32.is_zero(endian), "only little-endian schemas are supported")
    metadata(o, 2, "")
    features(o)
    fields : F.Vector <- F.vector(o, 1, 4)
    schema_fields(F.data(o), fields)

type Pair64 is Data:
  Pair64{first: U32, second: U32}

def Pairs() -> Data:
  List<&2, Pair64>

# Both FieldNode and Buffer are pairs of little-endian signed 64-bit values.
# F.word checks that a length or offset fits the reader's U32 representation.
def pairs.go(n: Nat, +bs: F.Bytes, acc: Pairs) -> F.R(Pairs):
  match n:
    case 0n: Done{List.reverse(&2, Pair64, acc)}
    case 1n+k:
      do F.R<Pairs>:
        a : U32 <- F.word(bs, 8)
        +second : F.Bytes <- F.drop(bs, 8)
        b : U32 <- F.word(second, 8)
        rest : F.Bytes <- F.drop(second, 8)
        pairs.go(k, rest, Pair64{a, b} <> acc)

def pairs(r: F.Region, v: F.Vector) -> F.R(Pairs):
  F.Vector{pos, n} = v
  do F.R<Pairs>:
    bytes : F.Bytes <- F.suffix(r, pos)
    pairs.go(U32.to_nat(n), bytes, Nil{})

def Buffers() -> Data:
  List<&2, ArrayData.Buffer>

# Buffers occur in schema order. Advance through the body once, skipping the
# padding between buffers, and give each decoder only its declared bytes.
# Zero-length buffers (including {offset: 0, length: 0}) emit an empty buffer
# without advancing the body cursor.
def buffers(refs: Pairs, bs: F.Bytes, +prev_offset: U32, +prev_end: U32, +body_len: U32) -> F.R(Buffers):
  match refs:
    case Nil{}: Done{Nil{}}
    case Pair64{+off, 0} <> t:
      do F.R<Buffers>:
        F.check(U32.is_zero((off % 8 : U32)), "invalid buffer offset")
        F.check(F.fits(body_len, off, 0), "buffer extends past message body")
        rest : Buffers <- buffers(t, bs, prev_offset, prev_end, body_len)
        return ArrayData.Buffer{Nil{}, 0} <> rest
    case Pair64{+off, +size} <> t:
      do F.R<Buffers>:
        F.check(U32.is_ge(off, prev_end) && U32.is_zero((off % 8 : U32)), "invalid buffer offset")
        F.check(F.fits(body_len, off, size), "buffer extends past message body")
        +at : F.Bytes <- F.drop(bs, (off - prev_offset : U32))
        rest : Buffers <- buffers(t, at, off, (off + size : U32), body_len)
        return ArrayData.Buffer{at, size} <> rest

type ColumnData is Data:
  ColumnData{cells: ArrayData.Cells, remaining: Buffers}

def get_cells(c: ColumnData) -> ArrayData.Cells:
  ColumnData{cells, _} = c
  cells

def get_rest(c: ColumnData) -> Buffers:
  ColumnData{_, rest} = c
  rest

def var_column(text: Bool, n: U32, nulls: U32, valid: ArrayData.Buffer, offsets: ArrayData.Buffer, bufs: Buffers) -> F.R(ColumnData):
  match bufs:
    case Nil{}: F.fail(ColumnData, "missing variable-width data buffer")
    case data <> t:
      do F.R<ColumnData>:
        cells : ArrayData.Cells <- ArrayData.var_values(text, n, nulls, valid, offsets, data)
        return ColumnData{cells, t}

def read_physical_column(kind: A.Physical, n: U32, nulls: U32, bufs: Buffers) -> F.R(ColumnData):
  match kind bufs:
    case A.Utf8Type{} valid <> offsets <> t: var_column(True{}, n, nulls, valid, offsets, t)
    case A.Binary{} valid <> offsets <> t: var_column(False{}, n, nulls, valid, offsets, t)
    case k valid <> data <> t:
      do F.R<ColumnData>:
        cells : ArrayData.Cells <- ArrayData.fixed_values(k, n, nulls, valid, data)
        return ColumnData{cells, t}
    case _ _: F.fail(ColumnData, "missing column buffers")

def read_scalar_column(kind: T.DataType, n: U32, nulls: U32, bufs: Buffers) -> F.R(ColumnData):
  match kind bufs:
    case T.TBoolean{} valid <> data <> t:
      do F.R<ColumnData>:
        cells : ArrayData.Cells <- ArrayData.fixed_values(A.Bit{}, n, nulls, valid, data)
        return ColumnData{cells, t}
    case T.TInt{w, s} valid <> data <> t:
      do F.R<ColumnData>:
        cells : ArrayData.Cells <- ArrayData.fixed_values(A.Integer{w, s}, n, nulls, valid, data)
        return ColumnData{cells, t}
    case T.TFloat{} valid <> data <> t:
      do F.R<ColumnData>:
        cells : ArrayData.Cells <- ArrayData.fixed_values(A.Real{32}, n, nulls, valid, data)
        return ColumnData{cells, t}
    case T.TDouble{} valid <> data <> t:
      do F.R<ColumnData>:
        cells : ArrayData.Cells <- ArrayData.fixed_values(A.Real{64}, n, nulls, valid, data)
        return ColumnData{cells, t}
    case T.TUtf8{} valid <> offsets <> t: var_column(True{}, n, nulls, valid, offsets, t)
    case T.TBinary{} valid <> offsets <> t: var_column(False{}, n, nulls, valid, offsets, t)
    case T.TDate32{} valid <> data <> t:
      do F.R<ColumnData>:
        cells : ArrayData.Cells <- ArrayData.date32_values(n, nulls, valid, data)
        return ColumnData{cells, t}
    case T.TTimestamp{_, _} valid <> data <> t:
      do F.R<ColumnData>:
        cells : ArrayData.Cells <- ArrayData.timestamp_values(n, nulls, valid, data)
        return ColumnData{cells, t}
    case T.TDecimal128{_, _} valid <> data <> t:
      do F.R<ColumnData>:
        cells : ArrayData.Cells <- ArrayData.decimal128_values(n, nulls, valid, data)
        return ColumnData{cells, t}
    case _ _: F.fail(ColumnData, "missing column buffers")

type FieldsRead is Data:
  FieldsRead{cols: List<&2, ArrayData.Cells>, nodes: Pairs, bufs: Buffers}

def fr_cols(r: FieldsRead) -> List<&2, ArrayData.Cells>:
  FieldsRead{cs, _, _} = r
  cs

def fr_nodes(r: FieldsRead) -> Pairs:
  FieldsRead{_, ns, _} = r
  ns

def fr_bufs(r: FieldsRead) -> Buffers:
  FieldsRead{_, _, bs} = r
  bs

def check_expected_len(expected: Maybe<&2, U32>, actual: U32) -> F.R(Unit):
  match expected:
    case None{}: Done{Unit{}}
    case Some{n}: F.check(U32.is_eq(actual, n), "inconsistent field node")

def single_child_cells(cols: List<&2, ArrayData.Cells>) -> F.R(ArrayData.Cells):
  match cols:
    case cs <> Nil{}: Done{cs}
    case _: F.fail(ArrayData.Cells, "missing list child array")

def map_pair_cells(cols: List<&2, ArrayData.Cells>) -> F.R(ArrayData.Cells & ArrayData.Cells):
  match cols:
    case ks <> vs <> Nil{}: Done{(ks, vs)}
    case _: F.fail(ArrayData.Cells & ArrayData.Cells, "missing map key/value child arrays")

def slice_map_pair(valid: ArrayData.Validity, offs: List<&2, U32>, pair: ArrayData.Cells & ArrayData.Cells) -> F.R(ArrayData.Cells):
  (ks, vs) = pair
  ArrayData.slice_map_cells(valid, offs, ks, vs)

def map_children_spec(children: Fields) -> F.R(Fields):
  match children:
    case Field{_, _, _, _, kv} <> Nil{}: Done{kv}
    case _: F.fail(Fields, "invalid map schema children")

type NodePop is Data:
  NodePop{length: U32, nulls: U32, rest: Pairs}

def pop_node(nodes: Pairs) -> F.R(NodePop):
  match nodes:
    case Pair64{len, nulls} <> rest: Done{NodePop{len, nulls, rest}}
    case Nil{}: F.fail(NodePop, "field node count differs from schema")

type Buf1Pop is Data:
  Buf1Pop{first: ArrayData.Buffer, rest: Buffers}

def pop_buf1(bufs: Buffers) -> F.R(Buf1Pop):
  match bufs:
    case b1 <> rest: Done{Buf1Pop{b1, rest}}
    case Nil{}: F.fail(Buf1Pop, "missing column buffers")

type Buf2Pop is Data:
  Buf2Pop{first: ArrayData.Buffer, second: ArrayData.Buffer, rest: Buffers}

def pop_buf2(bufs: Buffers) -> F.R(Buf2Pop):
  match bufs:
    case b1 <> b2 <> rest: Done{Buf2Pop{b1, b2, rest}}
    case _: F.fail(Buf2Pop, "missing column buffers")

def pop_len(p: NodePop) -> U32:
  NodePop{l, _, _} = p
  l

def pop_nulls(p: NodePop) -> U32:
  NodePop{_, n, _} = p
  n

def pop_nodes(p: NodePop) -> Pairs:
  NodePop{_, _, r} = p
  r

def b1_first(p: Buf1Pop) -> ArrayData.Buffer:
  Buf1Pop{a, _} = p
  a

def b1_rest(p: Buf1Pop) -> Buffers:
  Buf1Pop{_, r} = p
  r

def b2_first(p: Buf2Pop) -> ArrayData.Buffer:
  Buf2Pop{a, _, _} = p
  a

def b2_second(p: Buf2Pop) -> ArrayData.Buffer:
  Buf2Pop{_, b, _} = p
  b

def b2_rest(p: Buf2Pop) -> Buffers:
  Buf2Pop{_, _, r} = p
  r

def check_node(np: NodePop, expected: Maybe<&2, U32>, nullable: Bool) -> F.R(Unit):
  NodePop{+len, +nulls, _} = np
  do F.R<Unit>:
    check_expected_len(expected, len)
    F.check(U32.is_le(nulls, len), "inconsistent field node")
    F.check(nullable || U32.is_zero(nulls), "null in a required field")

type LeafRead is Data:
  LeafRead{cells: ArrayData.Cells, nodes: Pairs, bufs: Buffers}

def lr_cells(r: LeafRead) -> ArrayData.Cells:
  LeafRead{c, _, _} = r
  c

def lr_nodes(r: LeafRead) -> Pairs:
  LeafRead{_, n, _} = r
  n

def lr_bufs(r: LeafRead) -> Buffers:
  LeafRead{_, _, b} = r
  b

def read_encoded_one(id: String, idx: A.Physical, +nullable: Bool, expected: Maybe<&2, U32>, nodes: Pairs, bufs: Buffers, reg: D.Registry) -> F.R(LeafRead):
  do F.R<LeafRead>:
    +np : NodePop <- pop_node(nodes)
    check_node(np, expected, nullable)
    dict : D.Dictionary <- D.require(D.lookup(reg, id))
    +c : ColumnData <- read_physical_column(idx, pop_len(np), pop_nulls(np), bufs)
    values : ArrayData.Cells <- D.expand(dict, nullable, get_cells(c))
    return LeafRead{values, pop_nodes(np), get_rest(c)}

def read_scalar_one(scalar: T.DataType, +nullable: Bool, expected: Maybe<&2, U32>, nodes: Pairs, bufs: Buffers) -> F.R(LeafRead):
  do F.R<LeafRead>:
    +np : NodePop <- pop_node(nodes)
    check_node(np, expected, nullable)
    +c : ColumnData <- read_scalar_column(scalar, pop_len(np), pop_nulls(np), bufs)
    return LeafRead{get_cells(c), pop_nodes(np), get_rest(c)}

type ColShape is Data:
  CSList{}
  CSStruct{}
  CSMap{}
  CSScalar{dt: T.DataType}

def col_shape(dt: T.DataType) -> ColShape:
  match dt:
    case T.TList{_, _}: CSList{}
    case T.TStruct{_}: CSStruct{}
    case T.TMap{_, _, _}: CSMap{}
    case other: CSScalar{other}

type ReadMode is Data:
  RMFields{}
  RMPlain{shape: ColShape, nullable: Bool, children: Fields, rest: Fields}

def read_cols_go(+depth: Nat, step: Nat, mode: ReadMode, fields: Fields, +expected: Maybe<&2, U32>, nodes: Pairs, bufs: Buffers, +reg: D.Registry, acc: List<&2, ArrayData.Cells>) -> F.R(FieldsRead):
  match depth:
    case 0n: F.fail(FieldsRead, "array nesting depth exceeded")
    case 1n+ +d:
      match step:
        case 0n: F.fail(FieldsRead, "array read step limit exceeded")
        case 1n+s:
          match mode:
            case RMFields{}:
              match fields:
                case Nil{}: Done{FieldsRead{List.reverse(&2, ArrayData.Cells, acc), nodes, bufs}}
                case Field{_, dt, +nullable, enc, children} <> rest:
                  match enc:
                    case D.Encoded{id, idx}:
                      do F.R<FieldsRead>:
                        +lr : LeafRead <- read_encoded_one(id, idx, nullable, expected, nodes, bufs, reg)
                        read_cols_go(depth, s, RMFields{}, rest, expected, lr_nodes(lr), lr_bufs(lr), reg, lr_cells(lr) <> acc)
                    case D.Plain{}:
                      read_cols_go(depth, s, RMPlain{col_shape(dt), nullable, children, rest}, Nil{}, expected, nodes, bufs, reg, acc)
            case RMPlain{shape, +nullable, +children, rest}:
              match shape:
                case CSList{}:
                  do F.R<FieldsRead>:
                    +np : NodePop <- pop_node(nodes)
                    check_node(np, expected, nullable)
                    +bp : Buf2Pop <- pop_buf2(bufs)
                    valid : ArrayData.Validity <- ArrayData.validity(b2_first(bp), pop_len(np), pop_nulls(np))
                    offs : List<&2, U32> <- ArrayData.offsets_values(pop_len(np), b2_second(bp))
                    +child_res : FieldsRead <- read_cols_go(d, Nat.add(1n, Nat.mul(2n, List.length(&2, Field, children))), RMFields{}, children, None{}, pop_nodes(np), b2_rest(bp), reg, Nil{})
                    child_cells : ArrayData.Cells <- single_child_cells(fr_cols(child_res))
                    cells : ArrayData.Cells <- ArrayData.slice_list_cells(valid, offs, child_cells)
                    read_cols_go(depth, s, RMFields{}, rest, expected, fr_nodes(child_res), fr_bufs(child_res), reg, cells <> acc)
                case CSStruct{}:
                  do F.R<FieldsRead>:
                    +np : NodePop <- pop_node(nodes)
                    check_node(np, expected, nullable)
                    +bp : Buf1Pop <- pop_buf1(bufs)
                    valid : ArrayData.Validity <- ArrayData.validity(b1_first(bp), pop_len(np), pop_nulls(np))
                    +child_res : FieldsRead <- read_cols_go(d, Nat.add(1n, Nat.mul(2n, List.length(&2, Field, children))), RMFields{}, children, Some{pop_len(np)}, pop_nodes(np), b1_rest(bp), reg, Nil{})
                    cells : ArrayData.Cells <- ArrayData.struct_cells(valid, fr_cols(child_res))
                    read_cols_go(depth, s, RMFields{}, rest, expected, fr_nodes(child_res), fr_bufs(child_res), reg, cells <> acc)
                case CSMap{}:
                  do F.R<FieldsRead>:
                    +np : NodePop <- pop_node(nodes)
                    check_node(np, expected, nullable)
                    +bp : Buf2Pop <- pop_buf2(bufs)
                    valid : ArrayData.Validity <- ArrayData.validity(b2_first(bp), pop_len(np), pop_nulls(np))
                    offs : List<&2, U32> <- ArrayData.offsets_values(pop_len(np), b2_second(bp))
                    +enp : NodePop <- pop_node(pop_nodes(np))
                    F.check(U32.is_zero(pop_nulls(enp)), "null in a required field")
                    +ebp : Buf1Pop <- pop_buf1(b2_rest(bp))
                    _ : ArrayData.Validity <- ArrayData.validity(b1_first(ebp), pop_len(enp), 0)
                    +kv_fields : Fields <- map_children_spec(children)
                    +kv_res : FieldsRead <- read_cols_go(d, Nat.add(1n, Nat.mul(2n, List.length(&2, Field, kv_fields))), RMFields{}, kv_fields, Some{pop_len(enp)}, pop_nodes(enp), b1_rest(ebp), reg, Nil{})
                    kv_pair : ArrayData.Cells & ArrayData.Cells <- map_pair_cells(fr_cols(kv_res))
                    cells : ArrayData.Cells <- slice_map_pair(valid, offs, kv_pair)
                    read_cols_go(depth, s, RMFields{}, rest, expected, fr_nodes(kv_res), fr_bufs(kv_res), reg, cells <> acc)
                case CSScalar{scalar}:
                  do F.R<FieldsRead>:
                    +lr : LeafRead <- read_scalar_one(scalar, nullable, expected, nodes, bufs)
                    read_cols_go(depth, s, RMFields{}, rest, expected, lr_nodes(lr), lr_bufs(lr), reg, lr_cells(lr) <> acc)

def rows(+fields: Fields, nodes: Pairs, bufs: Buffers, +n: U32, +reg: D.Registry) -> F.R(Rows):
  do F.R<Rows>:
    +res : FieldsRead <- read_cols_go(64n, Nat.add(1n, Nat.mul(2n, List.length(&2, Field, fields))), RMFields{}, fields, Some{n}, nodes, bufs, reg, Nil{})
    F.check(List.is_empty(&2, Pair64, fr_nodes(res)), "field node count differs from schema")
    F.check(List.is_empty(&2, ArrayData.Buffer, fr_bufs(res)), "extra record batch buffers")
    ArrayData.transpose_cols(fr_cols(res))

def empty_rows_n(n: Nat, acc: Rows) -> Rows:
  match n:
    case 0n: acc
    case 1n+k: empty_rows_n(k, Nil{} <> acc)

# A zero-column batch can advertise any row count in a few metadata bytes.
# Bound that expansion while preserving empty rows from ordinary streams.
def batch_rows(fields: Fields, nodes: Pairs, bs: Buffers, +n: U32, reg: D.Registry) -> F.R(Rows):
  match fields:
    case Nil{}:
      do F.R<Rows>:
        F.check(List.is_empty(&2, Pair64, nodes) && List.is_empty(&2, ArrayData.Buffer, bs), "unexpected data for zero-column batch")
        F.check(U32.is_le(n, 1048576), "zero-column batch exceeds empty-row materialization limit")
        return empty_rows_n(U32.to_nat(n), Nil{})
    case _: rows(fields, nodes, bs, n, reg)

type Batch is Data:
  Batch{n: U32, nodes: Pairs, buffers: Buffers}

# Keep a view of the incoming list. Each buffer is bounded by body_len before
# extraction, so framing does not need to copy a whole record batch.
type Body is Data:
  Body{bytes: F.Bytes, length: U32}

def batch(+o: F.Object, body: Body) -> F.R(Batch):
  Body{bytes, length} = body
  do F.R<Batch>:
    +n : U32 <- F.scalar(o, 0, 8)
    F.check(U32.is_le(n, 2147483647), "row count exceeds supported range")
    comp : U32 <- F.slot(o, 3, 4)
    F.check(U32.is_zero(comp), "compressed record batches are unsupported")
    F.no_vector(o, 4, 8, "variadic buffers are unsupported")
    nodes : F.Vector <- F.vector(o, 1, 16)
    refs : F.Vector <- F.vector(o, 2, 16)
    ns : Pairs <- pairs(F.data(o), nodes)
    offsets : Pairs <- pairs(F.data(o), refs)
    bs : Buffers <- buffers(offsets, bytes, 0, 0, length)
    return Batch{n, ns, bs}

type Frame is Data:
  End{}
  Frame{tag: U32, header: F.Object, body: Body, rest: F.Bytes}

def message(+meta: F.Region, +remaining: F.Bytes) -> F.R(Frame):
  do F.R<Frame>:
    root : U32 <- F.indirect(meta, 0)
    +o : F.Object <- F.object(meta, root)
    +version : U32 <- F.scalar(o, 0, 2)
    # V4 and V5 share the wire layout for the supported types.
    F.check(U32.is_eq(version, 3) || U32.is_eq(version, 4), "expected V4 or V5 metadata")
    # Arrow 0.17 signaled compressed V4 bodies through a message-level key.
    metadata(o, 4, Bool.pick(String, U32.is_eq(version, 3), "ARROW:experimental_compression", ""))
    tag : U32 <- F.scalar(o, 1, 1)
    header : U32 <- F.ref(o, 2)
    obj : F.Object <- F.object(meta, header)
    +body_len : U32 <- F.scalar(o, 3, 8)
    F.check(U32.is_le(body_len, 2147483647) && U32.is_zero((body_len % 8 : U32)), "invalid body length")
    rest : F.Bytes <- F.drop(remaining, body_len)
    return Frame{tag, obj, Body{remaining, body_len}, rest}

def frame_data(bs: F.Bytes, n: U32, prefix: U32, require_eof: Bool) -> F.R(Frame):
  match n:
    case 0:
      do F.R<Frame>:
        F.check(Bool.not(require_eof) || List.is_empty(&2, U32, bs), "trailing bytes after end of stream")
        return End{}
    case +size:
      do F.R<Frame>:
        F.check(U32.is_le(size, 2147483647) && U32.is_zero(((size + prefix) % 8 : U32)), "invalid IPC metadata length")
        +part : F.Span <- F.split(bs, size)
        message(F.region(F.head(part)), F.tail(part))

def prefix(+bs: F.Bytes, first: U32, require_eof: Bool) -> F.R(Frame):
  match first:
    case 4294967295:
      do F.R<Frame>:
        n : U32 <- F.u32(bs)
        rest : F.Bytes <- F.drop(bs, 4)
        frame_data(rest, n, 8, require_eof)
    case n: frame_data(bs, n, 4, require_eof)

def next_mode(+bs: F.Bytes, require_eof: Bool) -> F.R(Frame):
  match bs:
    case Nil{}: Done{End{}}
    case _:
      do F.R<Frame>:
        first : U32 <- F.u32(bs)
        rest : F.Bytes <- F.drop(bs, 4)
        prefix(rest, first, require_eof)

def next(+bs: F.Bytes) -> F.R(Frame):
  next_mode(bs, True{})

# Build a plain Field tree for dictionary value decoding (supports logical and nested dictionaries).
def plain_fields_of(+depth: Nat, sfs: List<&2, T.StructField>, dt: Maybe<&2, T.DataType>, name: String, nullable: Bool) -> Fields:
  match depth sfs dt:
    case 0n _ _: Nil{}
    case 1n+ +d _ Some{T.TList{+et, +nl}}:
      [Field{name, T.TList{et, nl}, nullable, D.Plain{}, plain_fields_of(d, Nil{}, Some{et}, "item", nl)}]
    case 1n+ +d _ Some{T.TStruct{+fs}}:
      [Field{name, T.TStruct{fs}, nullable, D.Plain{}, plain_fields_of(d, fs, None{}, "", True{})}]
    case 1n+ +d _ Some{T.TMap{+kt, +vt, +vnl}}:
      +entries_fs : List<&2, T.StructField> = [T.struct_field("key", kt, False{}), T.struct_field("value", vt, vnl)]
      kv = plain_fields_of(d, entries_fs, None{}, "", True{})
      [Field{name, T.TMap{kt, vt, vnl}, nullable, D.Plain{}, [Field{"entries", T.TStruct{entries_fs}, False{}, D.Plain{}, kv}]}]
    case 1n+ _ _ Some{scalar}:
      [Field{name, scalar, nullable, D.Plain{}, Nil{}}]
    case 1n+ _ Nil{} None{}: Nil{}
    case 1n+ +d Con{Tuple{fn, Tuple{ft, fnl}}, tail} None{}:
      List.append(&2, Field, plain_fields_of(d, Nil{}, Some{ft}, fn, fnl), plain_fields_of(depth, tail, None{}, "", True{}))

def declarations_go(+depth: Nat, fields: Fields, +reg: D.Registry) -> F.R(D.Registry):
  match depth fields:
    case 0n _: F.fail(D.Registry, "schema nesting depth exceeded")
    case _ Nil{}: Done{reg}
    case 1n+ +d Field{_, k, _, enc, children} <> t:
      match enc:
        case D.Encoded{+id, _}:
          do F.R<D.Registry>:
            r1 : D.Registry <- D.declare(reg, id, k, D.lookup(reg, id))
            r2 : D.Registry <- declarations_go(d, children, r1)
            declarations_go(depth, t, r2)
        case D.Plain{}:
          do F.R<D.Registry>:
            r1 : D.Registry <- declarations_go(d, children, reg)
            declarations_go(depth, t, r1)

def declarations(fields: Fields, reg: D.Registry) -> F.R(D.Registry):
  declarations_go(64n, fields, reg)

def dictionary_cells(b: Batch, kind: T.DataType, reg: D.Registry) -> F.R(ArrayData.Cells):
  Batch{n, ns, bs} = b
  +spec : Fields = plain_fields_of(64n, Nil{}, Some{kind}, "dict", True{})
  do F.R<ArrayData.Cells>:
    +res : FieldsRead <- read_cols_go(64n, Nat.add(1n, Nat.mul(2n, List.length(&2, Field, spec))), RMFields{}, spec, Some{n}, ns, bs, reg, Nil{})
    F.check(List.is_empty(&2, Pair64, fr_nodes(res)), "expected one dictionary field node")
    F.check(List.is_empty(&2, ArrayData.Buffer, fr_bufs(res)), "extra dictionary buffers")
    single_child_cells(fr_cols(res))

def dictionary(+o: F.Object, body: Body, +reg: D.Registry) -> F.R(D.Registry):
  do F.R<D.Registry>:
    +id : String <- D.id(o)
    +dict : D.Dictionary <- D.require(D.lookup(reg, id))
    +delta : U32 <- F.scalar(o, 2, 1)
    F.check(U32.is_le(delta, 1), "invalid dictionary delta flag")
    base : D.Values <- D.base(dict, U32.is_ne(delta, 0))
    pos : U32 <- F.ref(o, 1)
    header : F.Object <- F.object(F.data(o), pos)
    b : Batch <- batch(header, body)
    +kind : T.DataType = D.kind(dict)
    cells : ArrayData.Cells <- dictionary_cells(b, kind, reg)
    return Map.set(&2, Maybe<&2, D.Dictionary>, reg, id, Some{D.Dictionary{kind, Some{D.extend(cells, base)}}})

def materialize(b: Batch, fields: Fields, reg: D.Registry) -> F.R(Rows):
  Batch{n, ns, bs} = b
  batch_rows(fields, ns, bs, n, reg)

def batches(fuel: Nat, f: Frame, +fields: Fields, +reg: D.Registry, acc: Rows) -> F.R(Rows):
  match fuel f:
    case _ End{}: Done{List.reverse(&2, List<&2, T.Cell>, acc)}
    case 0n _: F.fail(Rows, "message count exceeds stream length")
    case 1n+k Frame{2, header, body, rest}:
      do F.R<Rows>:
        updated : D.Registry <- dictionary(header, body, reg)
        frame : Frame <- next(rest)
        batches(k, frame, fields, updated, acc)
    case 1n+k Frame{3, header, body, rest}:
      do F.R<Rows>:
        b : Batch <- batch(header, body)
        data : Rows <- materialize(b, fields, reg)
        frame : Frame <- next(rest)
        batches(k, frame, fields, reg, List.reverse.go(&2, List<&2, T.Cell>, data, acc))
    case _ _: F.fail(Rows, "expected dictionary, record batch or end of stream")

def first(f: Frame, fuel: Nat) -> F.R(T.Table):
  match f:
    case Frame{1, header, Body{_, 0}, rest}:
      do F.R<T.Table>:
        +fields : Fields <- schema(header)
        frame : Frame <- next(rest)
        reg : D.Registry <- declarations(fields, MTip{})
        data : Rows <- batches(fuel, frame, fields, reg, Nil{})
        return T.Table{columns(fields), data}
    case _: F.fail(T.Table, "expected initial schema message")

def check_bytes(bs: List<&2, U32>, ok: Bool, acc: U32) -> F.R(U32):
  match bs ok:
    case _ False{}: F.fail(U32, "non-byte input")
    case Nil{} True{}: Done{acc}
    case b <> tail True{}: check_bytes(tail, U32.is_le(b, 255), U32.inc(acc))

def decode(+bytes: List<&2, U32>) -> Result<&1, &1, (U32 & String), T.Table>:
  do F.R<T.Table>:
    total : U32 <- check_bytes(bytes, True{}, 0)
    f : Frame <- next(bytes)
    first(f, U32.to_nat(total))

# Arrow IPC random-access File format (ARROW1\0\0 ... Footer + footer_len + ARROW1).
type Block is Data:
  Block{offset: U32, meta_len: U32, body_len: U32}

type FileFooter is Data:
  FileFooter{fields: Fields, dictionaries: List<&2, Block>, batches: List<&2, Block>}

def parse_blocks_go(n: Nat, +bs: F.Bytes, acc: List<&2, Block>) -> F.R(List<&2, Block>):
  match n:
    case 0n: Done{List.reverse(&2, Block, acc)}
    case 1n+k:
      do F.R<List<&2, Block>>:
        off : U32 <- F.word(bs, 8)
        +s1 : F.Bytes <- F.drop(bs, 8)
        mlen : U32 <- F.u32(s1)
        +s2 : F.Bytes <- F.drop(s1, 8)
        blen : U32 <- F.word(s2, 8)
        rest : F.Bytes <- F.drop(s2, 8)
        parse_blocks_go(k, rest, Block{off, mlen, blen} <> acc)

def parse_blocks(r: F.Region, v: F.Vector) -> F.R(List<&2, Block>):
  F.Vector{pos, n} = v
  do F.R<List<&2, Block>>:
    bs : F.Bytes <- F.suffix(r, pos)
    parse_blocks_go(U32.to_nat(n), bs, Nil{})

def parse_file_footer(footer_bytes: F.Bytes) -> F.R(FileFooter):
  +meta = F.region(footer_bytes)
  do F.R<FileFooter>:
    root : U32 <- F.indirect(meta, 0)
    +o : F.Object <- F.object(meta, root)
    +version : U32 <- F.scalar(o, 0, 2)
    F.check(U32.is_eq(version, 3) || U32.is_eq(version, 4), "expected V4 or V5 file footer")
    metadata(o, 4, "")
    sref : U32 <- F.ref(o, 1)
    sobj : F.Object <- F.object(meta, sref)
    fields : Fields <- schema(sobj)
    dvec : F.Vector <- F.vector(o, 2, 24)
    bvec : F.Vector <- F.vector(o, 3, 24)
    dicts : List<&2, Block> <- parse_blocks(meta, dvec)
    bs : List<&2, Block> <- parse_blocks(meta, bvec)
    return FileFooter{fields, dicts, bs}

def block_slice(+r: F.Region, b: Block) -> F.R(F.Bytes):
  Block{+off, +mlen, +blen} = b
  do F.R<F.Bytes>:
    F.check(U32.is_le(blen, (2147483647 - mlen : U32)), "file block size overflow")
    F.span(r, off, (mlen + blen : U32))

def apply_dict_frame_obj(f: Frame, reg: D.Registry) -> F.R(D.Registry):
  match f:
    case Frame{2, header, body, Nil{}}: dictionary(header, body, reg)
    case _: F.fail(D.Registry, "expected dictionary batch in file block")

def apply_dict_bytes(bs: F.Bytes, reg: D.Registry) -> F.R(D.Registry):
  do F.R<D.Registry>:
    f : Frame <- next_mode(bs, False{})
    apply_dict_frame_obj(f, reg)

def decode_batch_frame_obj(f: Frame, fields: Fields, reg: D.Registry) -> F.R(Rows):
  match f:
    case Frame{3, header, body, Nil{}}:
      do F.R<Rows>:
        b : Batch <- batch(header, body)
        materialize(b, fields, reg)
    case _: F.fail(Rows, "expected record batch in file block")

def decode_batch_bytes(bs: F.Bytes, fields: Fields, reg: D.Registry) -> F.R(Rows):
  do F.R<Rows>:
    f : Frame <- next_mode(bs, False{})
    decode_batch_frame_obj(f, fields, reg)

def apply_file_dicts(blocks: List<&2, Block>, +r: F.Region, reg: D.Registry) -> F.R(D.Registry):
  match blocks:
    case Nil{}: Done{reg}
    case b <> rest:
      do F.R<D.Registry>:
        slice : F.Bytes <- block_slice(r, b)
        updated : D.Registry <- apply_dict_bytes(slice, reg)
        apply_file_dicts(rest, r, updated)

def read_file_batches(blocks: List<&2, Block>, +r: F.Region, +fields: Fields, +reg: D.Registry, acc: Rows) -> F.R(Rows):
  match blocks:
    case Nil{}: Done{List.reverse(&2, List<&2, T.Cell>, acc)}
    case b <> rest:
      do F.R<Rows>:
        slice : F.Bytes <- block_slice(r, b)
        data : Rows <- decode_batch_bytes(slice, fields, reg)
        read_file_batches(rest, r, fields, reg, List.reverse.go(&2, List<&2, T.Cell>, data, acc))

def check_magic6(bs: F.Bytes) -> F.R(Unit):
  match bs:
    case 65 <> 82 <> 82 <> 79 <> 87 <> 49 <> Nil{}: Done{Unit{}}
    case _: F.fail(Unit, "invalid Arrow file magic")

def check_header8(bs: F.Bytes) -> F.R(Unit):
  match bs:
    case 65 <> 82 <> 82 <> 79 <> 87 <> 49 <> 0 <> 0 <> _: Done{Unit{}}
    case _: F.fail(Unit, "missing ARROW1 file header")

def decode_file_with_footer(footer: FileFooter, +r: F.Region) -> F.R(T.Table):
  FileFooter{+fields, dicts, bblocks} = footer
  do F.R<T.Table>:
    reg0 : D.Registry <- declarations(fields, MTip{})
    reg1 : D.Registry <- apply_file_dicts(dicts, r, reg0)
    data : Rows <- read_file_batches(bblocks, r, fields, reg1, Nil{})
    return T.Table{columns(fields), data}

def decode_file_footer_body(+r: F.Region, +total: U32, +foot_len: U32) -> F.R(T.Table):
  do F.R<T.Table>:
    F.check(U32.is_le(foot_len, (total - 18 : U32)), "invalid Arrow file footer length")
    foot_bytes : F.Bytes <- F.span(r, (total - 10 - foot_len : U32), foot_len)
    footer : FileFooter <- parse_file_footer(foot_bytes)
    decode_file_with_footer(footer, r)

def decode_file(+bytes: List<&2, U32>) -> Result<&1, &1, (U32 & String), T.Table>:
  do F.R<T.Table>:
    +total : U32 <- check_bytes(bytes, True{}, 0)
    F.check(U32.is_ge(total, 18), "Arrow file is too short")
    check_header8(bytes)
    +r : F.Region = F.region(bytes)
    trailer : F.Bytes <- F.span(r, (total - 6 : U32), 6)
    check_magic6(trailer)
    foot_len : U32 <- F.at(r, (total - 10 : U32), 4)
    decode_file_footer_body(r, total, foot_len)

# Streaming helpers for incremental disk-backed IPC reading (one message at a time).
type PrefixInfo is Data:
  PrefixEnd{}
  PrefixMsg{header_bytes: U32, meta_len: U32}

def parse_prefix_cont(n: U32) -> F.R(PrefixInfo):
  match n:
    case 0: Done{PrefixEnd{}}
    case +sz:
      do F.R<PrefixInfo>:
        F.check(U32.is_le(sz, 2147483647) && U32.is_zero((sz % 8 : U32)), "invalid IPC metadata length")
        return PrefixMsg{8, sz}

def parse_prefix_next(bs: F.Bytes, first: U32) -> F.R(PrefixInfo):
  match first:
    case 4294967295:
      do F.R<PrefixInfo>:
        n : U32 <- F.u32(bs)
        parse_prefix_cont(n)
    case 0: Done{PrefixEnd{}}
    case +sz:
      do F.R<PrefixInfo>:
        F.check(U32.is_le(sz, 2147483647) && U32.is_zero(((sz + 4) % 8 : U32)), "invalid IPC metadata length")
        return PrefixMsg{4, sz}

def parse_stream_prefix(+bs: F.Bytes) -> F.R(PrefixInfo):
  match bs:
    case Nil{}: Done{PrefixEnd{}}
    case _:
      do F.R<PrefixInfo>:
        first : U32 <- F.u32(bs)
        rest : F.Bytes <- F.drop(bs, 4)
        parse_prefix_next(rest, first)

type MetaHeader is Data:
  MetaHeader{tag: U32, header: F.Object, body_len: U32}

def parse_message_meta(meta_bytes: F.Bytes) -> F.R(MetaHeader):
  +meta = F.region(meta_bytes)
  do F.R<MetaHeader>:
    root : U32 <- F.indirect(meta, 0)
    +o : F.Object <- F.object(meta, root)
    +version : U32 <- F.scalar(o, 0, 2)
    F.check(U32.is_eq(version, 3) || U32.is_eq(version, 4), "expected V4 or V5 metadata")
    metadata(o, 4, Bool.pick(String, U32.is_eq(version, 3), "ARROW:experimental_compression", ""))
    tag : U32 <- F.scalar(o, 1, 1)
    header : U32 <- F.ref(o, 2)
    obj : F.Object <- F.object(meta, header)
    +body_len : U32 <- F.scalar(o, 3, 8)
    F.check(U32.is_le(body_len, 2147483647) && U32.is_zero((body_len % 8 : U32)), "invalid body length")
    return MetaHeader{tag, obj, body_len}

def decode_schema_meta(mh: MetaHeader) -> F.R(Fields & D.Registry):
  match mh:
    case MetaHeader{1, obj, 0}:
      do F.R<Fields & D.Registry>:
        +fields : Fields <- schema(obj)
        reg : D.Registry <- declarations(fields, MTip{})
        return (fields, reg)
    case _: F.fail(Fields & D.Registry, "expected initial schema message")

def apply_dict_meta(mh: MetaHeader, body_bytes: F.Bytes, reg: D.Registry) -> F.R(D.Registry):
  MetaHeader{_, obj, body_len} = mh
  dictionary(obj, Body{body_bytes, body_len}, reg)

def decode_batch_meta(mh: MetaHeader, body_bytes: F.Bytes, +fields: Fields, reg: D.Registry) -> F.R(T.Table):
  MetaHeader{_, obj, body_len} = mh
  do F.R<T.Table>:
    b : Batch <- batch(obj, Body{body_bytes, body_len})
    data : Rows <- materialize(b, fields, reg)
    return T.Table{columns(fields), data}
