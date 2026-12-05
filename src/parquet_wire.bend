import Base

# Byte cursors and checked results shared by the Parquet metadata and page readers.
def Bytes() -> Data:
  List<&2, U32>

def R(-A: Type) -> Type:
  Result<&1, &1, (U32 & String), A>

def R.pure(-A: Type, x: A) -> R(A):
  Done{x}

def R.bind(-A: Type, -B: Type, v: R(A), f: A -> R(B)) -> R(B):
  match v:
    case Fail{e}: Fail{e}
    case Done{x}: f(x)

def fail(-A: Type, reason: String) -> R(A):
  Fail{(22, "Parquet: " ++ reason)}

def check(ok: Bool, reason: String) -> R(Unit):
  match ok:
    case True{}: Done{Unit{}}
    case False{}: fail(Unit, reason)

def P(-A: Type) -> Type:
  Bytes() -> R(Bytes() & A)

def P.pure(-A: Type, x: A) -> P(A):
  bs => Done{(bs, x)}

def advance(-A: Type, -B: Type, f: A -> P(B), pair: Bytes() & A) -> R(Bytes() & B):
  (rest, x) = pair
  f(x, rest)

def P.bind(-A: Type, -B: Type, v: P(A), f: A -> P(B)) -> P(B):
  bs => R.bind(Bytes() & A, Bytes() & B, v(bs), advance(A, B, f))

def abort(-A: Type, reason: String) -> P(A):
  bs => fail(Bytes() & A, reason)

def lift(-A: Type, r: R(A)) -> P(A):
  match r:
    case Fail{err}: bs => Fail{err}
    case Done{v}: P.pure(A, v)

def empty(-A: Data, xs: List<&2, A>) -> Bool:
  match xs:
    case Nil{}: True{}
    case _: False{}

def count.go(-A: Data, xs: List<&2, A>, n: U32) -> U32:
  match xs:
    case Nil{}: n
    case _ <> tail: count.go(A, tail, (n + 1 : U32))

def count(-A: Data, xs: List<&2, A>) -> U32:
  count.go(A, xs, 0)

def byte(bs: Bytes()) -> R(Bytes() & U32):
  match bs:
    case h <> t: Done{(t, h)}
    case Nil{}: fail(Bytes() & U32, "unexpected end of input")

def take_go(bs: Bytes(), n: U32, acc: Bytes()) -> R(Bytes() & Bytes()):
  match bs n:
    case rest 0: Done{(rest, List.reverse(&2, U32, acc))}
    case h <> t positive: take_go(t, (positive - 1 : U32), h <> acc)
    case Nil{} _: fail(Bytes() & Bytes(), "truncated byte span")

def take.go(n: U32, bs: Bytes(), acc: Bytes()) -> R(Bytes() & Bytes()):
  take_go(bs, n, acc)

def take(n: U32) -> P(Bytes()):
  bs => take_go(bs, n, Nil{})

def skip_go(bs: Bytes(), n: U32) -> R(Bytes()):
  match bs n:
    case rest 0: Done{rest}
    case _ <> t positive: skip_go(t, (positive - 1 : U32))
    case Nil{} _: fail(Bytes(), "offset outside the file")

def skip(n: U32, bs: Bytes()) -> R(Bytes()):
  skip_go(bs, n)

def little(bs: Bytes) -> U32:
  match bs:
    case Nil{}: 0
    case h <> t: (h + little(t) * 256 : U32)

def le32(bs: Bytes()) -> R(Bytes() & U32):
  match bs:
    case a <> b <> c <> d <> rest:
      Done{(rest, (a .|. (b << 8n) .|. (c << 16n) .|. (d << 24n) : U32))}
    case _: fail(Bytes() & U32, "truncated little-endian word")

# Compact protocol integer values wider than a U32 are valid in unknown metadata
# fields. Keep them distinct so they cannot wrap into a usable length or offset.
type Number is Data:
  Small{value: U32}
  Wide{}

def varint.finish(word: U32, small: Bool) -> Number:
  match small:
    case True{}: Small{word}
    case False{}: Wide{}

type VarintState is Type:
  VarintDone{result: R(Bytes() & Number)}
  VarintCont{shift: U32, mult: U32, acc: U32}

def varint.cont(ok: Bool, shift: U32, +mult: U32, acc: U32, h: U32) -> VarintState:
  match ok:
    case True{}: VarintCont{(shift + 7 : U32), (mult << 7n : U32), U32.or(acc, (U32.and(h, 127) * mult : U32))}
    case False{}: VarintDone{fail(Bytes() & Number, "overlong varint")}

def varint.done(ok: Bool, +shift: U32, mult: U32, acc: U32, +h: U32, tail: Bytes()) -> R(Bytes() & Number):
  match ok:
    case True{}: Done{(tail, varint.finish(U32.or(acc, (h * mult : U32)), U32.is_lt(shift, 28) || (U32.is_eq(shift, 28) && U32.is_le(h, 15))))}
    case False{}: fail(Bytes() & Number, "varint exceeds 64 bits")

def varint.step(+shift: U32, mult: U32, acc: U32, +h: U32, tail: Bytes(), more: Bool) -> VarintState:
  match more:
    case True{}: varint.cont(U32.is_lt(shift, 63), shift, mult, acc, h)
    case False{}: VarintDone{varint.done(U32.is_lt(shift, 63) || U32.is_le(h, 1), shift, mult, acc, h, tail)}

def varint.loop(bs: Bytes(), state: VarintState) -> R(Bytes() & Number):
  match bs state:
    case _ VarintDone{res}: res
    case Nil{} VarintCont{_, _, _}: fail(Bytes() & Number, "truncated varint")
    case +h <> +t VarintCont{shift, mult, acc}:
      varint.loop(t, varint.step(shift, mult, acc, h, t, U32.is_ge(h, 128)))

def varint.go(shift: U32, mult: U32, acc: U32, bs: Bytes()) -> R(Bytes() & Number):
  varint.loop(bs, VarintCont{shift, mult, acc})

def small_int(n: Number) -> R(U32):
  match n:
    case Small{v}: Done{v}
    case Wide{}: fail(U32, "integer exceeds the reader's 32-bit range")

def uint_result(r: R(Bytes() & Number)) -> R(Bytes() & U32):
  match r:
    case Fail{err}: Fail{err}
    case Done{pair}:
      (rest, n) = pair
      match n:
        case Small{v}: Done{(rest, v)}
        case Wide{}: fail(Bytes() & U32, "integer exceeds the reader's 32-bit range")

def uint() -> P(U32):
  bs => uint_result(varint.go(0, 1, 0, bs))

type Value is Data:
  Int{n: Number}
  Bin{bytes: Bytes()}
  Seq{items: List<&2, Value>}
  Struct{fields: List<&2, Field>}
  Flag{value: Bool}
  Other{}

type Field is Data:
  Field{id: U32, value: Value}

def zig(n: Number) -> Number:
  match n:
    case Wide{}: Wide{}
    case Small{+v}: Small{U32.xor((v >> 1n : U32), (0 - U32.and(v, 1) : U32))}

def size_nibble(n: U32) -> P(U32):
  match n:
    case 15: uint()
    case x: P.pure(U32, x)

def field_id_num(rest: Bytes(), n: Number) -> R(Bytes() & U32):
  match n:
    case Small{v}: Done{(rest, v)}
    case Wide{}: fail(Bytes() & U32, "integer exceeds the reader's 32-bit range")

def field_id_result(r: R(Bytes() & Number)) -> R(Bytes() & U32):
  match r:
    case Fail{err}: Fail{err}
    case Done{pair}:
      (rest, n) = pair
      field_id_num(rest, zig(n))

def field_id(previous: U32, delta: U32) -> P(U32):
  match delta:
    case 0: bs => field_id_result(varint.go(0, 1, 0, bs))
    case k: P.pure(U32, (previous + k : U32))

# A copyable cursor result lets metadata decoders use both fields in do blocks.
type Step<-A: Data> is Data:
  Step{rest: Bytes(), value: A}

def step(-A: Data, r: R(Bytes() & A)) -> R(Step<A>):
  match r:
    case Fail{err}: Fail{err}
    case Done{pair}:
      (bs, x) = pair
      Done{Step{bs, x}}

def rest(-A: Data, x: Step<A>) -> Bytes():
  Step{b, _} = x
  b

def parsed(-A: Data, x: Step<A>) -> A:
  Step{_, v} = x
  v

def integer_result(r: R(Bytes() & Number)) -> R(Bytes() & Value):
  match r:
    case Fail{err}: Fail{err}
    case Done{pair}:
      (bs, n) = pair
      Done{(bs, Int{zig(n)})}

def integer() -> P(Value):
  bs => integer_result(varint.go(0, 1, 0, bs))

# Booleans in a struct are encoded in its field header; collections carry a byte (1=true, 0=false).
def flag_byte(b: U32, bs: Bytes()) -> R(Bytes() & Value):
  match b:
    case 1: Done{(bs, Flag{True{}})}
    case 0: Done{(bs, Flag{False{}})}
    case _: fail(Bytes() & Value, "invalid compact boolean")

def flag_at(bs: Bytes()) -> R(Bytes() & Value):
  match bs:
    case Nil{}: fail(Bytes() & Value, "unexpected end of input")
    case b <> more: flag_byte(b, more)

def skip_other(n: U32, bs: Bytes()) -> R(Bytes() & Value):
  do R<Bytes() & Value>:
    more : Bytes() <- skip_go(bs, n)
    return (more, Other{})

def binary_value(bs: Bytes()) -> R(Bytes() & Value):
  do R<Bytes() & Value>:
    +n : Step<U32> <- step(U32, uint(bs))
    +part : Step<Bytes()> <- step(Bytes(), take_go(rest(U32, n), parsed(U32, n), Nil{}))
    return (rest(Bytes(), part), Bin{parsed(Bytes(), part)})

def byte_int(bs: Bytes()) -> R(Bytes() & Value):
  match bs:
    case Nil{}: fail(Bytes() & Value, "unexpected end of input")
    case b <> more: Done{(more, Int{Small{b}})}

type ColHeader is Data:
  ColHeader{rest: Bytes(), count: U32, kind: U32}

def col_rest(h: ColHeader) -> Bytes():
  ColHeader{r, _, _} = h
  r

def col_count(h: ColHeader) -> U32:
  ColHeader{_, n, _} = h
  n

def col_kind(h: ColHeader) -> U32:
  ColHeader{_, _, k} = h
  k

def col_header(bs: Bytes()) -> R(ColHeader):
  match bs:
    case Nil{}: fail(ColHeader, "unexpected end of input")
    case +h <> more:
      do R<ColHeader>:
        +n : Step<U32> <- step(U32, size_nibble((h >> 4n : U32), more))
        return ColHeader{rest(U32, n), parsed(U32, n), U32.and(h, 15)}

type MapHeader is Data:
  MapHeader{rest: Bytes(), count: U32, key_kind: U32, val_kind: U32}

def map_rest(h: MapHeader) -> Bytes():
  MapHeader{r, _, _, _} = h
  r

def map_count(h: MapHeader) -> U32:
  MapHeader{_, n, _, _} = h
  n

def map_key(h: MapHeader) -> U32:
  MapHeader{_, _, k, _} = h
  k

def map_val(h: MapHeader) -> U32:
  MapHeader{_, _, _, v} = h
  v

def map_kv(n: U32, bs: Bytes()) -> R(MapHeader):
  match n:
    case 0: Done{MapHeader{bs, 0, 0, 0}}
    case count:
      match bs:
        case Nil{}: fail(MapHeader, "unexpected end of input")
        case +kv <> more: Done{MapHeader{more, count, (kv >> 4n : U32), U32.and(kv, 15)}}

def map_header(bs: Bytes()) -> R(MapHeader):
  do R<MapHeader>:
    +n : Step<U32> <- step(U32, uint(bs))
    map_kv(parsed(U32, n), rest(U32, n))

type ValueKind is Data:
  KScalar{kind: U32}
  KList{}
  KMap{}
  KStruct{}

def classify_kind(kind: U32) -> ValueKind:
  match kind:
    case 9: KList{}
    case 10: KList{}
    case 11: KMap{}
    case 12: KStruct{}
    case other: KScalar{other}

def scalar_value(kind: U32, bs: Bytes()) -> R(Bytes() & Value):
  match kind:
    case 1: Done{(bs, Flag{True{}})}
    case 2: Done{(bs, Flag{False{}})}
    case 3: byte_int(bs)
    case 4: integer(bs)
    case 5: integer(bs)
    case 6: integer(bs)
    case 7: skip_other(8, bs)
    case 8: binary_value(bs)
    case 13: skip_other(16, bs)
    case _: fail(Bytes() & Value, "unsupported compact metadata type")

def item_mode(+kind: U32) -> Mode:
  ReadItem{U32.is_eq(kind, 1) || U32.is_eq(kind, 2), classify_kind(kind)}

type Mode is Data:
  ReadFields{previous: U32, acc: List<&2, Field>}
  ReadSeq{kind: U32, acc: List<&2, Value>}
  ReadMap{key_kind: U32, val_kind: U32}
  ReadValue{vk: ValueKind}
  ReadItem{is_bool: Bool, vk: ValueKind}

def decode_thrift(+depth: Nat, limit: Nat, +max_limit: U32, mode: Mode, bs: Bytes()) -> R(Bytes() & Value):
  match depth:
    case 0n: fail(Bytes() & Value, "metadata nesting limit exceeded")
    case 1n+ +d:
      match limit mode:
        case 0n ReadItem{True{}, _}: flag_at(bs)
        case 0n ReadItem{False{}, vk}: decode_thrift(d, 0n, max_limit, ReadValue{vk}, bs)
        case 0n ReadValue{KScalar{k}}: scalar_value(k, bs)
        case 0n ReadValue{KList{}}:
          do R<Bytes() & Value>:
            +hdr : ColHeader <- col_header(bs)
            decode_thrift(d, U32.to_nat(col_count(hdr)), max_limit, ReadSeq{col_kind(hdr), Nil{}}, col_rest(hdr))
        case 0n ReadValue{KMap{}}:
          do R<Bytes() & Value>:
            +hdr : MapHeader <- map_header(bs)
            decode_thrift(d, U32.to_nat(map_count(hdr)), max_limit, ReadMap{map_key(hdr), map_val(hdr)}, map_rest(hdr))
        case 0n ReadValue{KStruct{}}:
          decode_thrift(d, 1n+U32.to_nat(max_limit), max_limit, ReadFields{0, Nil{}}, bs)
        case 0n ReadFields{_, _}: fail(Bytes() & Value, "metadata struct field limit exceeded")
        case 1n+c ReadFields{previous, acc}:
          match bs:
            case Nil{}: fail(Bytes() & Value, "unexpected end of input")
            case 0 <> more: Done{(more, Struct{acc})}
            case +h <> more:
              do R<Bytes() & Value>:
                +id_step : Step<U32> <- step(U32, field_id(previous, (h >> 4n : U32), more))
                +val_step : Step<Value> <- step(Value, decode_thrift(d, 0n, max_limit, ReadValue{classify_kind(U32.and(h, 15))}, rest(U32, id_step)))
                decode_thrift(depth, c, max_limit, ReadFields{parsed(U32, id_step), Field{parsed(U32, id_step), parsed(Value, val_step)} <> acc}, rest(Value, val_step))
        case 0n ReadSeq{_, acc}: Done{(bs, Seq{List.reverse(&2, Value, acc)})}
        case 1n+c ReadSeq{+kind, acc}:
          do R<Bytes() & Value>:
            +item_step : Step<Value> <- step(Value, decode_thrift(d, 0n, max_limit, item_mode(kind), bs))
            decode_thrift(depth, c, max_limit, ReadSeq{kind, parsed(Value, item_step) <> acc}, rest(Value, item_step))
        case 0n ReadMap{_, _}: Done{(bs, Other{})}
        case 1n+c ReadMap{+kt, +vt}:
          do R<Bytes() & Value>:
            +k_step : Step<Value> <- step(Value, decode_thrift(d, 0n, max_limit, item_mode(kt), bs))
            +v_step : Step<Value> <- step(Value, decode_thrift(d, 0n, max_limit, item_mode(vt), rest(Value, k_step)))
            decode_thrift(depth, c, max_limit, ReadMap{kt, vt}, rest(Value, v_step))
        case _ _: fail(Bytes() & Value, "invalid metadata parser state")

def fields_bounded(depth: U32, +limit: U32, previous: U32, acc: List<&2, Field>) -> P(Value):
  bs => decode_thrift(1n+U32.to_nat((depth * 3 : U32)), 1n+U32.to_nat(limit), limit, ReadFields{previous, acc}, bs)

def fields(depth: U32, previous: U32, acc: List<&2, Field>) -> P(Value):
  +bs => fields_bounded(depth, count(U32, bs), previous, acc, bs)

def lookup_go(fs: List<&2, Field>, +id: U32, found: Maybe<&2, Value>) -> Maybe<&2, Value>:
  match fs found:
    case _ Some{v}: Some{v}
    case Nil{} None{}: None{}
    case Field{k, v} <> more None{}:
      lookup_go(more, id, Bool.pick(Maybe<&2, Value>, U32.is_eq(k, id), Some{v}, None{}))

def lookup(fs: List<&2, Field>, id: U32) -> Maybe<&2, Value>:
  lookup_go(fs, id, None{})

def as_fields(v: Value) -> R(List<&2, Field>):
  match v:
    case Struct{fs}: Done{fs}
    case _: fail(List<&2, Field>, "expected a metadata struct")

def required(v: Maybe<&2, Value>) -> R(Value):
  match v:
    case Some{x}: Done{x}
    case None{}: fail(Value, "missing required metadata field")

def get(fs: List<&2, Field>, id: U32) -> R(Value):
  required(lookup(fs, id))

def as_int(v: Value) -> R(U32):
  match v:
    case Int{n}: small_int(n)
    case _: fail(U32, "expected an integer metadata field")

def number(fs: List<&2, Field>, id: U32) -> R(U32):
  R.bind(Value, U32, get(fs, id), as_int)

def as_seq(v: Value) -> R(List<&2, Value>):
  match v:
    case Seq{xs}: Done{xs}
    case _: fail(List<&2, Value>, "expected a metadata list")

def list(fs: List<&2, Field>, id: U32) -> R(List<&2, Value>):
  R.bind(Value, List<&2, Value>, get(fs, id), as_seq)

def as_bytes(v: Value) -> R(Bytes()):
  match v:
    case Bin{bs}: Done{bs}
    case _: fail(Bytes(), "expected a binary metadata field")

def optional_int(v: Maybe<&2, Value>, fallback: U32) -> R(U32):
  match v:
    case None{}: Done{fallback}
    case Some{x}: as_int(x)

def opt_num(fs: List<&2, Field>, id: U32, fallback: U32) -> R(U32):
  optional_int(lookup(fs, id), fallback)

def no_field(fs: List<&2, Field>, id: U32) -> Bool:
  Maybe.is_none(&2, Value, lookup(fs, id))
