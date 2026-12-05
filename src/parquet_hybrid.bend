import Base
import ./parquet_wire.bend as W

# RLE / bit-packed hybrid decoder shared by definition levels and dictionary IDs.
# A packed run occupies complete groups of eight values. DuckDB can pad the
# final run to a larger block, so its physical size and logical count differ.
type Bits is Data:
  Bits{bytes: W.Bytes, current: U32, available: U32}

def mask(n: U32) -> U32:
  match n:
    case 32: 4294967295
    case k: ((1 << U32.to_nat(k)) - 1 : U32)

# Fast path for 1-bit values (definition levels and PLAIN/RLE booleans).
def unpack_one(n: Nat, left: U32, bs: W.Bytes, +word: U32, acc: W.Bytes) -> W.R(W.Bytes):
  match n left:
    case 0n _: Done{acc}
    case 1n+k 0:
      match bs:
        case Nil{}: W.fail(W.Bytes, "truncated packed values")
        case +h <> t: unpack_one(k, 7, t, (h >> 1n : U32), (h .&. 1 : U32) <> acc)
    case 1n+k b: unpack_one(k, (b - 1 : U32), bs, (word >> 1n : U32), (word .&. 1 : U32) <> acc)

def bits_go(fuel: Nat, need: U32, cursor: Bits, acc: U32, +shift: U32) -> W.R(Bits & U32):
  match fuel need:
    case _ 0: Done{(cursor, acc)}
    case 0n _: W.fail(Bits & U32, "truncated packed values")
    case 1n+k +rem:
      match cursor:
        case Bits{Nil{}, _, 0}: W.fail(Bits & U32, "truncated packed values")
        case Bits{h <> rest, _, 0}: bits_go(k, rem, Bits{rest, h, 8}, acc, shift)
        case Bits{bs, +word, +available}:
          +used = U32.min(rem, available)
          next : Bits = Bits{bs, (word >> U32.to_nat(used) : U32), (available - used : U32)}
          value = (acc .|. ((word .&. mask(used)) << U32.to_nat(shift)) : U32)
          bits_go(k, (rem - used : U32), next, value, (shift + used : U32))

def unpack_next(pair: W.R(Bits & U32), acc: W.Bytes) -> W.R(Bits & W.Bytes):
  match pair:
    case Fail{err}: Fail{err}
    case Done{Tuple{cursor, v}}: Done{(cursor, v <> acc)}

def unpack_general(n: Nat, +width: U32, state: W.R(Bits & W.Bytes)) -> W.R(W.Bytes):
  match n state:
    case _ Fail{err}: Fail{err}
    case 0n Done{Tuple{_, acc}}: Done{acc}
    case 1n+k Done{Tuple{cursor, acc}}:
      unpack_general(k, width, unpack_next(bits_go(10n, width, cursor, 0, 0), acc))

def unpack_branch(one: Bool, n: U32, width: U32, cursor: Bits, acc: W.Bytes) -> W.R(W.Bytes):
  match one:
    case True{}:
      Bits{bs, word, avail} = cursor
      unpack_one(U32.to_nat(n), avail, bs, word, acc)
    case False{}: unpack_general(U32.to_nat(n), width, Done{(cursor, acc)})

def unpack(n: U32, +width: U32, cursor: Bits, acc: W.Bytes) -> W.R(W.Bytes):
  unpack_branch(U32.is_eq(width, 1), n, width, cursor, acc)

def repeat(n: Nat, +v: U32, acc: W.Bytes) -> W.Bytes:
  match n:
    case 0n: acc
    case 1n+k: repeat(k, v, v <> acc)

type RunState is Data:
  RunState{left: U32, bs: W.Bytes, acc: W.Bytes}

def run(+left: U32, +width: U32, bs: W.Bytes, acc: W.Bytes, +count: U32, rle: Bool) -> W.R(RunState):
  match rle:
    case True{}:
      do W.R<RunState>:
        W.check(U32.is_le(count, left), "RLE run exceeds value count")
        +step : W.Step<W.Bytes> <- W.step(W.Bytes, W.take(((width + 7) >> 3n : U32), bs))
        +v : U32 = W.little(W.parsed(W.Bytes, step))
        W.check(U32.is_eq(width, 32) || U32.is_le(v, mask(width)), "RLE value exceeds bit width")
        return RunState{(left - count : U32), W.rest(W.Bytes, step), repeat(U32.to_nat(count), v, acc)}
    case False{}:
      do W.R<RunState>:
        W.check(U32.is_le(count, 268435455), "packed run exceeds the Parquet length limit")
        W.check(U32.is_le(width, (4294967295 / count : U32)), "packed run byte length overflow")
        +n : U32 = U32.min(left, (count * 8 : U32))
        +step : W.Step<W.Bytes> <- W.step(W.Bytes, W.take((count * width : U32), bs))
        out : W.Bytes <- unpack(n, width, Bits{W.parsed(W.Bytes, step), 0, 0}, acc)
        return RunState{(left - n : U32), W.rest(W.Bytes, step), out}

def run_step(left: U32, width: U32, bs: W.Bytes, acc: W.Bytes) -> W.R(RunState):
  do W.R<RunState>:
    +step : W.Step<U32> <- W.step(U32, W.uint(bs))
    +header : U32 = W.parsed(U32, step)
    +count : U32 = (header >> 1n : U32)
    W.check(U32.is_ne(count, 0), "zero-length hybrid run")
    run(left, width, W.rest(U32, step), acc, count, U32.is_even(header))

def runs(fuel: Nat, +width: U32, state: W.R(RunState)) -> W.R(W.Bytes):
  match fuel state:
    case _ Fail{err}: Fail{err}
    case _ Done{RunState{0, bs, acc}}:
      do W.R<W.Bytes>:
        W.check(W.empty(U32, bs), "extra bytes after hybrid runs")
        return List.reverse(&2, U32, acc)
    case 0n Done{_}: W.fail(W.Bytes, "extra hybrid runs")
    case 1n+k Done{RunState{left, bs, acc}}:
      runs(k, width, run_step(left, width, bs, acc))

def decode(+n: U32, +width: U32, bs: W.Bytes) -> W.R(W.Bytes):
  do W.R<W.Bytes>:
    W.check(U32.is_le(width, 32), "hybrid bit width exceeds 32")
    runs(U32.to_nat(n), width, Done{RunState{n, bs, Nil{}}})
