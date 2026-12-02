import Base
import ./sql_lexer.bend as L
import ./table.bend as T

def Digits() -> Data:
  List<&2, U32>

@unsafe def digits_step(ok: Bool, code: U32, tail: String, acc: Digits) -> L.Checked(Digits):
  match ok:
    case True{}: digits(tail, U32.sub(code, 48) <> acc)
    case False{}: L.error(Digits, "invalid decimal digits")

@unsafe def digits(s: String, acc: Digits) -> L.Checked(Digits):
  match s:
    case SNil{}: Done{List.reverse(&2, U32, acc)}
    case SCon{Chr{+code}, tail}: digits_step(Char.is_digit(Chr{code}), code, tail, acc)

def trim(xs: Digits) -> Digits:
  match xs:
    case 0 <> t: trim(t)
    case other: other

type Division is Data:
  Division{digits: Digits, bit: U32}

# Long division by two on the whole-number digits, most significant first.
def half(xs: Digits, carry: U32, acc: Digits) -> Division:
  match xs:
    case Nil{}: Division{trim(List.reverse(&2, U32, acc)), carry}
    case d <> rest:
      +value = U32.add(U32.mul(carry, 10), d)
      half(rest, U32.and(value, 1), U32.shr(value) <> acc)

@unsafe def integer_bits_step(k: U32, part: Division, acc: Digits) -> L.Checked(Digits):
  Division{rest, bit} = part
  integer_bits(k, rest, bit <> acc)

@unsafe def integer_bits_more(fuel: U32, ds: Digits, acc: Digits) -> L.Checked(Digits):
  match fuel:
    case 0: L.error(Digits, "DOUBLE literal is out of range")
    case k: integer_bits_step((k - 1 : U32), half(ds, 0, Nil{}), acc)

@unsafe def integer_bits(fuel: U32, xs: Digits, acc: Digits) -> L.Checked(Digits):
  match xs:
    case Nil{}: Done{acc}
    case ds: integer_bits_more(fuel, ds, acc)

# Double fractional decimal digits, least significant first. The carry is
# the next binary digit. Keeping the remainder lets us round ties to even.
def twice(xs: Digits, carry: U32, acc: Digits) -> Division:
  match xs:
    case Nil{}: Division{trim(List.reverse(&2, U32, acc)), carry}
    case d <> rest:
      +value = U32.add(U32.mul(d, 2), carry)
      twice(rest, U32.div(value, 10), U32.mod(value, 10) <> acc)

type BitSource is Data:
  Source{whole: Digits, fraction: Digits}

type NextBit is Data:
  NextBit{bit: U32, source: BitSource}

def fraction_bit(part: Division) -> NextBit:
  Division{digits, bit} = part
  NextBit{bit, Source{Nil{}, digits}}

def next_bit(source: BitSource) -> NextBit:
  match source:
    case Source{h <> t, f}: NextBit{h, Source{t, f}}
    case Source{Nil{}, f}: fraction_bit(twice(f, 0, Nil{}))

def sticky(source: BitSource) -> Bool:
  Source{whole, fraction} = source
  Bool.not(List.is_empty(&2, U32, trim(whole)) && List.is_empty(&2, U32, fraction))

def finite_double(finite: Bool, hi: U32, lo: U32) -> L.Checked(T.Cell):
  match finite:
    case True{}: Done{T.Double{hi, lo}}
    case False{}: L.error(T.Cell, "DOUBLE literal is out of range")

def pack(+hi: U32, +lo: U32, sign: U32, guard: NextBit) -> L.Checked(T.Cell):
  NextBit{bit, rest} = guard
  up = U32.is_ne(bit, 0) && (U32.is_ne(U32.and(lo, 1), 0) || sticky(rest))
  +low = U32.add(lo, Bool.to_u32(up))
  +high = U32.add(hi, Bool.to_u32(U32.is_lt(low, lo)))
  finite = U32.is_lt(high, 2146435072)
  finite_double(finite, U32.or(high, sign), low)

@unsafe def mantissa_step(k: U32, step: NextBit, hi: U32, lo: U32, exp: U32, sign: U32) -> L.Checked(T.Cell):
  NextBit{bit, source} = step
  mantissa(k, source, hi, U32.or(lo, bit), exp, sign)

@unsafe def mantissa(n: U32, source: BitSource, hi: U32, +lo: U32, exp: U32, sign: U32) -> L.Checked(T.Cell):
  match n:
    case 0: pack(U32.or(hi, U32.shln(exp, 20n)), lo, sign, next_bit(source))
    case k:
      mantissa_step((k - 1 : U32), next_bit(source), U32.or(U32.shl(hi), U32.shrn(lo, 31n)), U32.shl(lo), exp, sign)

@unsafe def leading_step(k: U32, step: NextBit, +exp: U32, sign: U32) -> L.Checked(T.Cell):
  match step:
    case NextBit{0, source}: leading(k, source, U32.sub(exp, 1), sign)
    case NextBit{_, source}: mantissa(52, source, 0, 0, exp, sign)

@unsafe def leading(fuel: U32, source: BitSource, exp: U32, sign: U32) -> L.Checked(T.Cell):
  match fuel:
    case 0: mantissa(52, source, 0, 0, 0, sign)
    case k: leading_step((k - 1 : U32), next_bit(source), exp, sign)

def count_digits(xs: Digits, acc: U32) -> U32:
  match xs:
    case Nil{}: acc
    case _ <> t: count_digits(t, U32.inc(acc))

def start_zero(fraction: Digits, sign: U32) -> L.Checked(T.Cell):
  match fraction:
    case Nil{}: Done{T.Double{sign, 0}}
    case f: leading(1022, Source{Nil{}, f}, 1022, sign)

def start(whole: Digits, fraction: Digits, sign: U32) -> L.Checked(T.Cell):
  match whole:
    case Nil{}: start_zero(fraction, sign)
    case Con{_, +t}:
      exp = U32.add(1023, count_digits(t, 0))
      mantissa(52, Source{t, fraction}, 0, 0, exp, sign)

def double(whole: String, fraction: String, negative: Bool) -> L.Checked(T.Cell):
  do L.Checked<T.Cell>:
    w : Digits <- digits(whole, Nil{})
    f : Digits <- digits(fraction, Nil{})
    bits : Digits <- integer_bits(1024, trim(w), Nil{})
    start(bits, trim(List.reverse(&2, U32, f)), Bool.pick(U32, negative, 2147483648, 0))

def finite_float(finite: Bool, f: F32) -> L.Checked(T.Cell):
  match finite:
    case True{}: Done{T.Float{f}}
    case False{}: L.error(T.Cell, "FLOAT literal is out of range")

def float_value(value: Maybe<&2, F32>) -> L.Checked(T.Cell):
  match value:
    case None{}: L.error(T.Cell, "invalid FLOAT literal")
    case Some{+f}: finite_float(U32.is_ne(U32.and(F32.bits(f), 2139095040), 2139095040), f)

def parse_float(is_float: Bool, whole: String, fraction: String, negative: Bool) -> L.Checked(T.Cell):
  match is_float:
    case True{}: float_value(F32.read(Bool.pick(String, negative, "-", "") ++ whole ++ "." ++ fraction))
    case False{}: L.error(T.Cell, "decimal literal requires FLOAT or DOUBLE")

def parse_kind(is_double: Bool, whole: String, fraction: String, negative: Bool, kind: String) -> L.Checked(T.Cell):
  match is_double:
    case True{}: double(whole, fraction, negative)
    case False{}: parse_float(String.eq(kind, "FLOAT"), whole, fraction, negative)

def parse(whole: String, fraction: String, negative: Bool, +kind: String) -> L.Checked(T.Cell):
  parse_kind(String.eq(kind, "DOUBLE"), whole, fraction, negative, kind)
