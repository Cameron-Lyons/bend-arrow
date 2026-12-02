import Base
import ./table.bend as T
import ./arrow_layout.bend as A
import ./ipc_flatbuffer.bend as F
import ./utf8.bend as UTF8

def Cells() -> Data:
  List<&2, T.Cell>

def Bools() -> Data:
  List<&2, Bool>

# Views share the stream's list tails. Every decoder checks its descriptor's
# length before consuming bytes, independently of any following buffer.
type Buffer is Data:
  Buffer{bytes: F.Bytes, length: U32}

type Validity is Data:
  AllValid{count: U32}
  Bitmap{flags: Bools}

# The row count is bounded by the value buffer before any flags are allocated.
# Count nulls while unpacking so validity checks need only one pass.
@unsafe def bits_counted(n: U32, bs: F.Bytes, left: U32, word: U32, nulls: U32, acc: Bools) -> F.R(Bools & U32):
  match n:
    case 0: Done{(List.reverse(&2, Bool, acc), nulls)}
    case k: bits_step(left, k, bs, word, nulls, acc)

@unsafe def bits_step(left: U32, k: U32, bs: F.Bytes, +word: U32, +nulls: U32, acc: Bools) -> F.R(Bools & U32):
  match left:
    case 0: bits_refill(bs, k, nulls, acc)
    case b:
      +set = U32.is_ne((word .&. 1 : U32), 0)
      next_nulls = Bool.pick(U32, set, nulls, U32.inc(nulls))
      bits_counted((k - 1 : U32), bs, (b - 1 : U32), (word >> 1n : U32), next_nulls, set <> acc)

@unsafe def bits_refill(bs: F.Bytes, k: U32, nulls: U32, acc: Bools) -> F.R(Bools & U32):
  match bs:
    case Nil{}: F.fail(Bools & U32, "truncated bitmap")
    case h <> t: bits_counted(k, t, 8, h, nulls, acc)

def bitmap_counted(+n: U32, buf: Buffer) -> F.R(Bools & U32):
  Buffer{bs, length} = buf
  do F.R<Bools & U32>:
    F.check(U32.is_le(((n + 7 : U32) / 8 : U32), length), "truncated bitmap")
    bits_counted(n, bs, 0, 0, 0, Nil{})

def bitmap(n: U32, buf: Buffer) -> F.R(Bools):
  do F.R<Bools>:
    pair : Bools & U32 <- bitmap_counted(n, buf)
    return Pair.fst(Bools, U32, pair)

def verify_bitmap(pair: Bools & U32, expected: U32) -> F.R(Validity):
  (flags, found_nulls) = pair
  do F.R<Validity>:
    F.check(U32.is_eq(found_nulls, expected), "bitmap disagrees with null count")
    return Bitmap{flags}

def validity(buf: Buffer, +n: U32, expected: U32) -> F.R(Validity):
  match buf:
    case Buffer{_, 0}:
      do F.R<Validity>:
        F.check(U32.is_zero(expected), "missing validity bitmap")
        return AllValid{n}
    case data:
      do F.R<Validity>:
        pair : Bools & U32 <- bitmap_counted(n, data)
        verify_bitmap(pair, expected)

def int_signed(width: U32, hi: U32, +lo: U32) -> T.Cell:
  match width:
    case 64: T.Signed{hi, lo}
    case 32: T.Signed{(0 - (lo >> 31n) : U32), lo}
    case 16:
      +upper = (0 - ((lo >> 15n) .&. 1) : U32)
      T.Signed{upper, (lo .|. (upper .&. 4294901760) : U32)}
    case 8:
      +upper = (0 - ((lo >> 7n) .&. 1) : U32)
      T.Signed{upper, (lo .|. (upper .&. 4294967040) : U32)}
    case _: T.Signed{hi, lo}

def int_cell(signed: Bool, width: U32, hi: U32, lo: U32) -> T.Cell:
  match signed:
    case False{}: T.Unsigned{hi, lo}
    case True{}: int_signed(width, hi, lo)

def fixed_cell(p: A.Physical, valid: Bool, hi: U32, lo: U32) -> T.Cell:
  match p valid:
    case _ False{}: T.Null{}
    case A.Integer{w, signed} _: int_cell(signed, w, hi, lo)
    case A.Real{32} _: T.Float{A.float_bits(lo)}
    case _ _: T.Double{hi, lo}

def fixed_size(p: A.Physical) -> U32:
  match p:
    case A.Integer{w, _}: (w / 8 : U32)
    case A.Real{w}: (w / 8 : U32)
    case _: 0

# Decode one fixed-width value and return its tail in a single step.
type FixedStep is Data:
  FixedStep{hi: U32, lo: U32, rest: F.Bytes}

def read_fixed_1(bs: F.Bytes) -> F.R(FixedStep):
  match bs:
    case a <> rest: Done{FixedStep{0, a, rest}}
    case _: F.fail(FixedStep, "truncated primitive array")

def read_fixed_2(bs: F.Bytes) -> F.R(FixedStep):
  match bs:
    case a <> b <> rest: Done{FixedStep{0, (a .|. (b << 8n) : U32), rest}}
    case _: F.fail(FixedStep, "truncated primitive array")

def read_fixed_4(bs: F.Bytes) -> F.R(FixedStep):
  match bs:
    case a <> b <> c <> d <> rest: Done{FixedStep{0, A.le32_word(a, b, c, d), rest}}
    case _: F.fail(FixedStep, "truncated primitive array")

def read_fixed_8_hi(lo: U32, bs: F.Bytes) -> F.R(FixedStep):
  match bs:
    case e <> f <> g <> h <> rest: Done{FixedStep{A.le32_word(e, f, g, h), lo, rest}}
    case _: F.fail(FixedStep, "truncated primitive array")

def read_fixed_8(bs: F.Bytes) -> F.R(FixedStep):
  match bs:
    case a <> b <> c <> d <> rest: read_fixed_8_hi(A.le32_word(a, b, c, d), rest)
    case _: F.fail(FixedStep, "truncated primitive array")

def read_fixed(size: U32, bs: F.Bytes) -> F.R(FixedStep):
  match size:
    case 1: read_fixed_1(bs)
    case 2: read_fixed_2(bs)
    case 4: read_fixed_4(bs)
    case 8: read_fixed_8(bs)
    case _: F.fail(FixedStep, "truncated primitive array")

def fixed_step_next(step: F.R(FixedStep), valid: Bool, p: A.Physical, acc: Cells) -> F.R(F.Bytes & Cells):
  match step:
    case Fail{err}: Fail{err}
    case Done{FixedStep{hi, lo, rest}}: Done{(rest, fixed_cell(p, valid, hi, lo) <> acc)}

def fixed_flagged(flags: Bools, +p: A.Physical, +size: U32, state: F.R(F.Bytes & Cells)) -> F.R(Cells):
  match flags state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{Tuple{_, acc}}: Done{List.reverse(&2, T.Cell, acc)}
    case h <> t Done{Tuple{bs, acc}}:
      fixed_flagged(t, p, size, fixed_step_next(read_fixed(size, bs), h, p, acc))

@unsafe def fixed_all_step(n: U32, +p: A.Physical, +size: U32, bs: F.Bytes, acc: Cells) -> F.R(Cells):
  match n:
    case 0: Done{List.reverse(&2, T.Cell, acc)}
    case k: fixed_all((k - 1 : U32), p, size, fixed_step_next(read_fixed(size, bs), True{}, p, acc))

@unsafe def fixed_all(n: U32, p: A.Physical, size: U32, state: F.R(F.Bytes & Cells)) -> F.R(Cells):
  match state:
    case Fail{err}: Fail{err}
    case Done{Tuple{bs, acc}}: fixed_all_step(n, p, size, bs, acc)

def fixed_for(v: Validity, p: A.Physical, size: U32, bs: F.Bytes) -> F.R(Cells):
  match v:
    case AllValid{n}: fixed_all(n, p, size, Done{(bs, Nil{})})
    case Bitmap{flags}: fixed_flagged(flags, p, size, Done{(bs, Nil{})})

def bool_flagged(flags: Bools, values: Bools, acc: Cells) -> Cells:
  match flags values:
    case True{} <> t h <> u: bool_flagged(t, u, T.Boolean{h} <> acc)
    case False{} <> t _ <> u: bool_flagged(t, u, T.Null{} <> acc)
    case _ _: List.reverse(&2, T.Cell, acc)

def bool_all(values: Bools, acc: Cells) -> Cells:
  match values:
    case Nil{}: List.reverse(&2, T.Cell, acc)
    case h <> u: bool_all(u, T.Boolean{h} <> acc)

def boolean_for(v: Validity, values: Bools) -> Cells:
  match v:
    case AllValid{_}: bool_all(values, Nil{})
    case Bitmap{flags}: bool_flagged(flags, values, Nil{})

def fixed_values(p: A.Physical, +n: U32, nulls: U32, validity_bytes: Buffer, data: Buffer) -> F.R(Cells):
  match p data:
    case A.Bit{} buf:
      do F.R<Cells>:
        values : Bools <- bitmap(n, buf)
        valid : Validity <- validity(validity_bytes, n, nulls)
        return boolean_for(valid, values)
    case +kind Buffer{bs, size}:
      +width = fixed_size(kind)
      do F.R<Cells>:
        F.check(U32.is_le(n, (size / width : U32)), "truncated primitive array")
        valid : Validity <- validity(validity_bytes, n, nulls)
        fixed_for(valid, kind, width, bs)

def var_cell(text: Bool, valid: Bool, bs: F.Bytes) -> F.R(T.Cell):
  match text valid:
    case _ False{}: Done{T.Null{}}
    case False{} True{}: Done{T.Bytes{bs}}
    case True{} True{}:
      do F.R<T.Cell>:
        s : String <- UTF8.decode(bs)
        return T.Utf8{s}

# Null slots may span arbitrary bytes. Advance over them without allocating a
# copied value that will immediately be discarded.
def value_span(valid: Bool, bs: F.Bytes, n: U32) -> F.R(F.Span):
  match valid:
    case True{}: F.split(bs, n)
    case False{}:
      do F.R<F.Span>:
        rest : F.Bytes <- F.drop(bs, n)
        return F.Split{Nil{}, rest}

type OffsetStep is Data:
  OffsetStep{value: U32, rest: F.Bytes}

def read_offset(bs: F.Bytes) -> F.R(OffsetStep):
  match bs:
    case a <> b <> c <> d <> rest: Done{OffsetStep{A.le32_word(a, b, c, d), rest}}
    case _: F.fail(OffsetStep, "truncated variable-width offsets")

type VarState is Data:
  VarState{offsets: F.Bytes, start: U32, bs: F.Bytes, acc: Cells}

def var_step_decode(step: OffsetStep, +valid: Bool, text: Bool, +start: U32, bs: F.Bytes, +data_len: U32, acc: Cells) -> F.R(VarState):
  OffsetStep{+stop, more} = step
  do F.R<VarState>:
    F.check(U32.is_ge(stop, start) && U32.is_le(stop, data_len), "invalid variable-width offset")
    +s : F.Span <- value_span(valid, bs, (stop - start : U32))
    value : T.Cell <- var_cell(text, valid, F.head(s))
    return VarState{more, stop, F.tail(s), value <> acc}

def var_step(valid: Bool, text: Bool, data_len: U32, st: VarState) -> F.R(VarState):
  VarState{offsets, start, bs, acc} = st
  do F.R<VarState>:
    off : OffsetStep <- read_offset(offsets)
    var_step_decode(off, valid, text, start, bs, data_len, acc)

def variable_flagged(flags: Bools, +text: Bool, +data_len: U32, state: F.R(VarState)) -> F.R(Cells):
  match flags state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{VarState{_, _, _, acc}}: Done{List.reverse(&2, T.Cell, acc)}
    case h <> t Done{st}: variable_flagged(t, text, data_len, var_step(h, text, data_len, st))

@unsafe def variable_all_step(n: U32, +text: Bool, +data_len: U32, st: VarState) -> F.R(Cells):
  match n:
    case 0:
      VarState{_, _, _, acc} = st
      Done{List.reverse(&2, T.Cell, acc)}
    case k: variable_all((k - 1 : U32), text, data_len, var_step(True{}, text, data_len, st))

@unsafe def variable_all(n: U32, text: Bool, data_len: U32, state: F.R(VarState)) -> F.R(Cells):
  match state:
    case Fail{err}: Fail{err}
    case Done{st}: variable_all_step(n, text, data_len, st)

def variable_for(v: Validity, text: Bool, offsets: F.Bytes, start: U32, bs: F.Bytes, data_len: U32) -> F.R(Cells):
  match v:
    case AllValid{n}: variable_all(n, text, data_len, Done{VarState{offsets, start, bs, Nil{}}})
    case Bitmap{flags}: variable_flagged(flags, text, data_len, Done{VarState{offsets, start, bs, Nil{}}})

def var_values_start(off: OffsetStep, text: Bool, +n: U32, nulls: U32, validity_bytes: Buffer, length: U32, data: Buffer) -> F.R(Cells):
  OffsetStep{+start, rest} = off
  Buffer{payload, +data_len} = data
  do F.R<Cells>:
    F.check(U32.is_lt(n, (length / 4 : U32)), "truncated variable-width offsets")
    F.check(U32.is_le(start, data_len), "invalid variable-width offset")
    values : F.Bytes <- F.drop(payload, start)
    valid : Validity <- validity(validity_bytes, n, nulls)
    variable_for(valid, text, rest, start, values, data_len)

def var_values_go(empty: Bool, text: Bool, n: U32, nulls: U32, validity_bytes: Buffer, obs: F.Bytes, length: U32, data: Buffer) -> F.R(Cells):
  match empty:
    case True{}: Done{Nil{}}
    case False{}:
      do F.R<Cells>:
        off : OffsetStep <- read_offset(obs)
        var_values_start(off, text, n, nulls, validity_bytes, length, data)

def var_values(text: Bool, +n: U32, nulls: U32, validity_bytes: Buffer, offsets: Buffer, data: Buffer) -> F.R(Cells):
  Buffer{obs, +length} = offsets
  var_values_go(U32.is_zero(n) && U32.is_zero(length), text, n, nulls, validity_bytes, obs, length, data)
