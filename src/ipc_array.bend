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
def bits_counted(n: Nat, left: U32, bs: F.Bytes, +word: U32, +nulls: U32, acc: Bools) -> F.R(Bools & U32):
  match n left:
    case 0n _: Done{(List.reverse(&2, Bool, acc), nulls)}
    case 1n+k 0:
      match bs:
        case Nil{}: F.fail(Bools & U32, "truncated bitmap")
        case +h <> t:
          +set = U32.is_ne((h .&. 1 : U32), 0)
          next_nulls = Bool.pick(U32, set, nulls, U32.inc(nulls))
          bits_counted(k, 7, t, (h >> 1n : U32), next_nulls, set <> acc)
    case 1n+k b:
      +set = U32.is_ne((word .&. 1 : U32), 0)
      next_nulls = Bool.pick(U32, set, nulls, U32.inc(nulls))
      bits_counted(k, (b - 1 : U32), bs, (word >> 1n : U32), next_nulls, set <> acc)

def bitmap_counted(+n: U32, buf: Buffer) -> F.R(Bools & U32):
  Buffer{bs, length} = buf
  do F.R<Bools & U32>:
    F.check(U32.is_le(((n + 7 : U32) / 8 : U32), length), "truncated bitmap")
    bits_counted(U32.to_nat(n), 0, bs, 0, 0, Nil{})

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

def fixed_all(n: Nat, +p: A.Physical, +size: U32, state: F.R(F.Bytes & Cells)) -> F.R(Cells):
  match n state:
    case _ Fail{err}: Fail{err}
    case 0n Done{Tuple{_, acc}}: Done{List.reverse(&2, T.Cell, acc)}
    case 1n+k Done{Tuple{bs, acc}}: fixed_all(k, p, size, fixed_step_next(read_fixed(size, bs), True{}, p, acc))

def fixed_for(v: Validity, p: A.Physical, size: U32, bs: F.Bytes) -> F.R(Cells):
  match v:
    case AllValid{n}: fixed_all(U32.to_nat(n), p, size, Done{(bs, Nil{})})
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

def variable_all(n: Nat, +text: Bool, +data_len: U32, state: F.R(VarState)) -> F.R(Cells):
  match n state:
    case _ Fail{err}: Fail{err}
    case 0n Done{VarState{_, _, _, acc}}: Done{List.reverse(&2, T.Cell, acc)}
    case 1n+k Done{st}: variable_all(k, text, data_len, var_step(True{}, text, data_len, st))

def variable_for(v: Validity, text: Bool, offsets: F.Bytes, start: U32, bs: F.Bytes, data_len: U32) -> F.R(Cells):
  match v:
    case AllValid{n}: variable_all(U32.to_nat(n), text, data_len, Done{VarState{offsets, start, bs, Nil{}}})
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

# Logical fixed-width types: Date32 (4B LE), Timestamp (8B LE), Decimal128 (16B LE).
def date32_cell(valid: Bool, lo: U32) -> T.Cell:
  match valid:
    case False{}: T.Null{}
    case True{}: T.Date32{lo}

def date32_step_next(step: F.R(FixedStep), valid: Bool, acc: Cells) -> F.R(F.Bytes & Cells):
  match step:
    case Fail{err}: Fail{err}
    case Done{FixedStep{_, lo, rest}}: Done{(rest, date32_cell(valid, lo) <> acc)}

def date32_flagged(flags: Bools, state: F.R(F.Bytes & Cells)) -> F.R(Cells):
  match flags state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{Tuple{_, acc}}: Done{List.reverse(&2, T.Cell, acc)}
    case h <> t Done{Tuple{bs, acc}}:
      date32_flagged(t, date32_step_next(read_fixed_4(bs), h, acc))

def date32_all(n: Nat, state: F.R(F.Bytes & Cells)) -> F.R(Cells):
  match n state:
    case _ Fail{err}: Fail{err}
    case 0n Done{Tuple{_, acc}}: Done{List.reverse(&2, T.Cell, acc)}
    case 1n+k Done{Tuple{bs, acc}}:
      date32_all(k, date32_step_next(read_fixed_4(bs), True{}, acc))

def date32_for(v: Validity, bs: F.Bytes) -> F.R(Cells):
  match v:
    case AllValid{n}: date32_all(U32.to_nat(n), Done{(bs, Nil{})})
    case Bitmap{flags}: date32_flagged(flags, Done{(bs, Nil{})})

def date32_values(+n: U32, nulls: U32, validity_bytes: Buffer, data: Buffer) -> F.R(Cells):
  Buffer{bs, size} = data
  do F.R<Cells>:
    F.check(U32.is_le(n, (size / 4 : U32)), "truncated Date32 array")
    valid : Validity <- validity(validity_bytes, n, nulls)
    date32_for(valid, bs)

def ts_cell(valid: Bool, hi: U32, lo: U32) -> T.Cell:
  match valid:
    case False{}: T.Null{}
    case True{}: T.Timestamp{hi, lo}

def ts_step_next(step: F.R(FixedStep), valid: Bool, acc: Cells) -> F.R(F.Bytes & Cells):
  match step:
    case Fail{err}: Fail{err}
    case Done{FixedStep{hi, lo, rest}}: Done{(rest, ts_cell(valid, hi, lo) <> acc)}

def ts_flagged(flags: Bools, state: F.R(F.Bytes & Cells)) -> F.R(Cells):
  match flags state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{Tuple{_, acc}}: Done{List.reverse(&2, T.Cell, acc)}
    case h <> t Done{Tuple{bs, acc}}:
      ts_flagged(t, ts_step_next(read_fixed_8(bs), h, acc))

def ts_all(n: Nat, state: F.R(F.Bytes & Cells)) -> F.R(Cells):
  match n state:
    case _ Fail{err}: Fail{err}
    case 0n Done{Tuple{_, acc}}: Done{List.reverse(&2, T.Cell, acc)}
    case 1n+k Done{Tuple{bs, acc}}:
      ts_all(k, ts_step_next(read_fixed_8(bs), True{}, acc))

def ts_for(v: Validity, bs: F.Bytes) -> F.R(Cells):
  match v:
    case AllValid{n}: ts_all(U32.to_nat(n), Done{(bs, Nil{})})
    case Bitmap{flags}: ts_flagged(flags, Done{(bs, Nil{})})

def timestamp_values(+n: U32, nulls: U32, validity_bytes: Buffer, data: Buffer) -> F.R(Cells):
  Buffer{bs, size} = data
  do F.R<Cells>:
    F.check(U32.is_le(n, (size / 8 : U32)), "truncated Timestamp array")
    valid : Validity <- validity(validity_bytes, n, nulls)
    ts_for(valid, bs)

type Dec128Step is Data:
  Dec128Step{a: U32, b: U32, c: U32, d: U32, rest: F.Bytes}

def read_dec128_hi(c: U32, d: U32, bs: F.Bytes) -> F.R(Dec128Step):
  match bs:
    case e <> f <> g <> h <> i <> j <> k <> l <> rest:
      Done{Dec128Step{A.le32_word(i, j, k, l), A.le32_word(e, f, g, h), c, d, rest}}
    case _: F.fail(Dec128Step, "truncated Decimal128 array")

def read_dec128(bs: F.Bytes) -> F.R(Dec128Step):
  match bs:
    case a <> b <> c <> d <> e <> f <> g <> h <> rest:
      read_dec128_hi(A.le32_word(e, f, g, h), A.le32_word(a, b, c, d), rest)
    case _: F.fail(Dec128Step, "truncated Decimal128 array")

def dec128_cell(valid: Bool, a: U32, b: U32, c: U32, d: U32) -> T.Cell:
  match valid:
    case False{}: T.Null{}
    case True{}: T.Decimal128{a, b, c, d}

def dec128_step_next(step: F.R(Dec128Step), valid: Bool, acc: Cells) -> F.R(F.Bytes & Cells):
  match step:
    case Fail{err}: Fail{err}
    case Done{Dec128Step{a, b, c, d, rest}}: Done{(rest, dec128_cell(valid, a, b, c, d) <> acc)}

def dec128_flagged(flags: Bools, state: F.R(F.Bytes & Cells)) -> F.R(Cells):
  match flags state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{Tuple{_, acc}}: Done{List.reverse(&2, T.Cell, acc)}
    case h <> t Done{Tuple{bs, acc}}:
      dec128_flagged(t, dec128_step_next(read_dec128(bs), h, acc))

def dec128_all(n: Nat, state: F.R(F.Bytes & Cells)) -> F.R(Cells):
  match n state:
    case _ Fail{err}: Fail{err}
    case 0n Done{Tuple{_, acc}}: Done{List.reverse(&2, T.Cell, acc)}
    case 1n+k Done{Tuple{bs, acc}}:
      dec128_all(k, dec128_step_next(read_dec128(bs), True{}, acc))

def dec128_for(v: Validity, bs: F.Bytes) -> F.R(Cells):
  match v:
    case AllValid{n}: dec128_all(U32.to_nat(n), Done{(bs, Nil{})})
    case Bitmap{flags}: dec128_flagged(flags, Done{(bs, Nil{})})

def decimal128_values(+n: U32, nulls: U32, validity_bytes: Buffer, data: Buffer) -> F.R(Cells):
  Buffer{bs, size} = data
  do F.R<Cells>:
    F.check(U32.is_le(n, (size / 16 : U32)), "truncated Decimal128 array")
    valid : Validity <- validity(validity_bytes, n, nulls)
    dec128_for(valid, bs)

# Offsets buffer decoder for List and Map arrays (n + 1 non-negative monotonic i32 offsets).
type OffAcc is Data:
  OffAcc{prev: U32, bs: F.Bytes, acc: List<&2, U32>}

def off_step_check(ok: Bool, +val: U32, rest: F.Bytes, acc: List<&2, U32>) -> F.R(OffAcc):
  match ok:
    case True{}: Done{OffAcc{val, rest, val <> acc}}
    case False{}: F.fail(OffAcc, "invalid list/map offset")

def off_step_res(off: OffsetStep, prev: U32, acc: List<&2, U32>) -> F.R(OffAcc):
  OffsetStep{+val, rest} = off
  off_step_check(U32.is_ge(val, prev) && U32.is_lt(val, 2147483648), val, rest, acc)

def off_step(st: OffAcc) -> F.R(OffAcc):
  OffAcc{prev, bs, acc} = st
  do F.R<OffAcc>:
    off : OffsetStep <- read_offset(bs)
    off_step_res(off, prev, acc)

def read_offsets_loop(n: Nat, state: F.R(OffAcc)) -> F.R(List<&2, U32>):
  match n state:
    case _ Fail{err}: Fail{err}
    case 0n Done{OffAcc{_, _, acc}}: Done{List.reverse(&2, U32, acc)}
    case 1n+k Done{st}: read_offsets_loop(k, off_step(st))

def offsets_first(off: OffsetStep, n: U32) -> F.R(List<&2, U32>):
  OffsetStep{+first, rest} = off
  do F.R<List<&2, U32>>:
    F.check(U32.is_lt(first, 2147483648), "negative list/map offset")
    read_offsets_loop(U32.to_nat(n), Done{OffAcc{first, rest, [first]}})

def offsets_nonempty(+n: U32, obs: F.Bytes, length: U32) -> F.R(List<&2, U32>):
  do F.R<List<&2, U32>>:
    F.check(U32.is_lt(n, (length / 4 : U32)), "truncated list/map offsets")
    off : OffsetStep <- read_offset(obs)
    offsets_first(off, n)

def offsets_branch(empty: Bool, n: U32, obs: F.Bytes, length: U32) -> F.R(List<&2, U32>):
  match empty:
    case True{}: Done{[0]}
    case False{}: offsets_nonempty(n, obs, length)

def offsets_values(+n: U32, offsets: Buffer) -> F.R(List<&2, U32>):
  Buffer{obs, +length} = offsets
  offsets_branch(U32.is_zero(n) && U32.is_zero(length), n, obs, length)

# Generic cell slicing helpers for List and Map reconstruction.
def drop_items(-A: Data, xs: List<&2, A>, n: U32) -> F.R(List<&2, A>):
  match xs n:
    case rest 0: Done{rest}
    case _ <> t k: drop_items(A, t, (k - 1 : U32))
    case Nil{} _: F.fail(List<&2, A>, "list/map offset exceeds child array length")

type SliceItems<-A: Data> is Data:
  SliceItems{head: List<&2, A>, tail: List<&2, A>}

def take_items_go(-A: Data, xs: List<&2, A>, n: U32, acc: List<&2, A>) -> F.R(SliceItems<A>):
  match xs n:
    case rest 0: Done{SliceItems{List.reverse(&2, A, acc), rest}}
    case h <> t k: take_items_go(A, t, (k - 1 : U32), h <> acc)
    case Nil{} _: F.fail(SliceItems<A>, "list/map offset exceeds child array length")

def list_cell_of(valid: Bool, items: Cells) -> T.Cell:
  match valid:
    case True{}: T.ListVal{items}
    case False{}: T.Null{}

def slice_list_wrap(valid: Bool, s: SliceItems<T.Cell>, acc: Cells) -> Cells & Cells:
  SliceItems{chunk, rest} = s
  (rest, list_cell_of(valid, chunk) <> acc)

def slice_list_step(valid: Bool, prev: U32, next: U32, pool: Cells, acc: Cells) -> F.R(Cells & Cells):
  do F.R<Cells & Cells>:
    s : SliceItems<T.Cell> <- take_items_go(T.Cell, pool, (next - prev : U32), Nil{})
    return slice_list_wrap(valid, s, acc)

def slice_list_flagged(flags: Bools, offs: List<&2, U32>, prev: U32, state: F.R(Cells & Cells)) -> F.R(Cells):
  match flags offs state:
    case _ _ Fail{err}: Fail{err}
    case Nil{} Nil{} Done{Tuple{_, acc}}: Done{List.reverse(&2, T.Cell, acc)}
    case v <> ft +next <> ot Done{Tuple{pool, acc}}:
      slice_list_flagged(ft, ot, next, slice_list_step(v, prev, next, pool, acc))
    case _ _ _: F.fail(Cells, "list offset count mismatch")

def slice_list_all(offs: List<&2, U32>, prev: U32, state: F.R(Cells & Cells)) -> F.R(Cells):
  match offs state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{Tuple{_, acc}}: Done{List.reverse(&2, T.Cell, acc)}
    case +next <> ot Done{Tuple{pool, acc}}:
      slice_list_all(ot, next, slice_list_step(True{}, prev, next, pool, acc))

def slice_list_for(v: Validity, first: U32, rest_offs: List<&2, U32>, pool: Cells) -> F.R(Cells):
  match v:
    case AllValid{_}: slice_list_all(rest_offs, first, Done{(pool, Nil{})})
    case Bitmap{flags}: slice_list_flagged(flags, rest_offs, first, Done{(pool, Nil{})})

def slice_list_cells(v: Validity, offs: List<&2, U32>, child_cells: Cells) -> F.R(Cells):
  match offs:
    case +first <> rest:
      do F.R<Cells>:
        pool : Cells <- drop_items(T.Cell, child_cells, first)
        slice_list_for(v, first, rest, pool)
    case Nil{}: F.fail(Cells, "missing list offsets")

# Map reconstruction from offsets + zipped (key, value) entries.
def zip_entries_go(ks: Cells, vs: Cells, acc: List<&2, T.MapEntry>) -> F.R(List<&2, T.MapEntry>):
  match ks vs:
    case Nil{} Nil{}: Done{List.reverse(&2, T.MapEntry, acc)}
    case k <> kt v <> vt: zip_entries_go(kt, vt, (k, v) <> acc)
    case _ _: F.fail(List<&2, T.MapEntry>, "map key/value array lengths differ")

def map_cell_of(valid: Bool, items: List<&2, T.MapEntry>) -> T.Cell:
  match valid:
    case True{}: T.MapVal{items}
    case False{}: T.Null{}

def slice_map_wrap(valid: Bool, s: SliceItems<T.MapEntry>, acc: Cells) -> List<&2, T.MapEntry> & Cells:
  SliceItems{chunk, rest} = s
  (rest, map_cell_of(valid, chunk) <> acc)

def slice_map_step(valid: Bool, prev: U32, next: U32, pool: List<&2, T.MapEntry>, acc: Cells) -> F.R(List<&2, T.MapEntry> & Cells):
  do F.R<List<&2, T.MapEntry> & Cells>:
    s : SliceItems<T.MapEntry> <- take_items_go(T.MapEntry, pool, (next - prev : U32), Nil{})
    return slice_map_wrap(valid, s, acc)

def slice_map_flagged(flags: Bools, offs: List<&2, U32>, prev: U32, state: F.R(List<&2, T.MapEntry> & Cells)) -> F.R(Cells):
  match flags offs state:
    case _ _ Fail{err}: Fail{err}
    case Nil{} Nil{} Done{Tuple{_, acc}}: Done{List.reverse(&2, T.Cell, acc)}
    case v <> ft +next <> ot Done{Tuple{pool, acc}}:
      slice_map_flagged(ft, ot, next, slice_map_step(v, prev, next, pool, acc))
    case _ _ _: F.fail(Cells, "map offset count mismatch")

def slice_map_all(offs: List<&2, U32>, prev: U32, state: F.R(List<&2, T.MapEntry> & Cells)) -> F.R(Cells):
  match offs state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{Tuple{_, acc}}: Done{List.reverse(&2, T.Cell, acc)}
    case +next <> ot Done{Tuple{pool, acc}}:
      slice_map_all(ot, next, slice_map_step(True{}, prev, next, pool, acc))

def slice_map_for(v: Validity, first: U32, rest_offs: List<&2, U32>, pool: List<&2, T.MapEntry>) -> F.R(Cells):
  match v:
    case AllValid{_}: slice_map_all(rest_offs, first, Done{(pool, Nil{})})
    case Bitmap{flags}: slice_map_flagged(flags, rest_offs, first, Done{(pool, Nil{})})

def slice_map_cells(v: Validity, offs: List<&2, U32>, keys: Cells, vals: Cells) -> F.R(Cells):
  match offs:
    case +first <> rest:
      do F.R<Cells>:
        entries : List<&2, T.MapEntry> <- zip_entries_go(keys, vals, Nil{})
        pool : List<&2, T.MapEntry> <- drop_items(T.MapEntry, entries, first)
        slice_map_for(v, first, rest, pool)
    case Nil{}: F.fail(Cells, "missing map offsets")

# Struct reconstruction from transposed child columns + validity mask.
def empty_structs_all(n: Nat, acc: Cells) -> Cells:
  match n:
    case 0n: acc
    case 1n+k: empty_structs_all(k, T.StructVal{Nil{}} <> acc)

def empty_structs_flagged(flags: Bools, acc: Cells) -> Cells:
  match flags:
    case Nil{}: List.reverse(&2, T.Cell, acc)
    case True{} <> t: empty_structs_flagged(t, T.StructVal{Nil{}} <> acc)
    case False{} <> t: empty_structs_flagged(t, T.Null{} <> acc)

def prepend_col_go(col: Cells, rows: T.Rows, acc: T.Rows) -> F.R(T.Rows):
  match col rows:
    case Nil{} Nil{}: Done{List.reverse(&2, Cells, acc)}
    case c <> ct r <> rt: prepend_col_go(ct, rt, (c <> r) <> acc)
    case _ _: F.fail(T.Rows, "struct child array length mismatch")

def single_col_rows_go(col: Cells, acc: T.Rows) -> T.Rows:
  match col:
    case Nil{}: List.reverse(&2, Cells, acc)
    case c <> ct: single_col_rows_go(ct, [c] <> acc)

def transpose_cols(cols: List<&2, Cells>) -> F.R(T.Rows):
  match cols:
    case Nil{}: Done{Nil{}}
    case col <> Nil{}: Done{single_col_rows_go(col, Nil{})}
    case col <> rest:
      do F.R<T.Rows>:
        rows : T.Rows <- transpose_cols(rest)
        prepend_col_go(col, rows, Nil{})

def wrap_structs_all(rows: T.Rows, acc: Cells) -> Cells:
  match rows:
    case Nil{}: List.reverse(&2, T.Cell, acc)
    case r <> rt: wrap_structs_all(rt, T.StructVal{r} <> acc)

def wrap_structs_flagged(flags: Bools, rows: T.Rows, acc: Cells) -> F.R(Cells):
  match flags rows:
    case Nil{} Nil{}: Done{List.reverse(&2, T.Cell, acc)}
    case True{} <> ft r <> rt: wrap_structs_flagged(ft, rt, T.StructVal{r} <> acc)
    case False{} <> ft _ <> rt: wrap_structs_flagged(ft, rt, T.Null{} <> acc)
    case _ _: F.fail(Cells, "struct row count mismatch")

def struct_cells_nonempty(v: Validity, rows: T.Rows) -> F.R(Cells):
  match v:
    case AllValid{_}: Done{wrap_structs_all(rows, Nil{})}
    case Bitmap{flags}: wrap_structs_flagged(flags, rows, Nil{})

def struct_cells(v: Validity, child_cols: List<&2, Cells>) -> F.R(Cells):
  match v child_cols:
    case AllValid{n} Nil{}: Done{empty_structs_all(U32.to_nat(n), Nil{})}
    case Bitmap{flags} Nil{}: Done{empty_structs_flagged(flags, Nil{})}
    case val cols:
      do F.R<Cells>:
        rows : T.Rows <- transpose_cols(cols)
        struct_cells_nonempty(val, rows)
