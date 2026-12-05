import Base
import ./sql_lexer.bend as L
import ./table.bend as T

def Digits() -> Data:
  List<&2, U32>

def digits_step(ok: Bool, code: U32, acc: Digits) -> L.Checked(Digits):
  match ok:
    case True{}: Done{U32.sub(code, 48) <> acc}
    case False{}: L.error(Digits, "invalid decimal digits")

def digits_go(s: String, state: L.Checked(Digits)) -> L.Checked(Digits):
  match s state:
    case _ Fail{err}: Fail{err}
    case SNil{} Done{acc}: Done{List.reverse(&2, U32, acc)}
    case SCon{Chr{+code}, tail} Done{acc}: digits_go(tail, digits_step(Char.is_digit(Chr{code}), code, acc))

def digits(s: String, acc: Digits) -> L.Checked(Digits):
  digits_go(s, Done{acc})

def exp_step_val(capped: Bool, acc: U32, d: U32) -> U32:
  match capped:
    case True{}: 2000000000
    case False{}:
      +next = U32.add(U32.mul(acc, 10), d)
      Bool.pick(U32, U32.is_gt(next, 2000000000), 2000000000, next)

def exp_step(ok: Bool, code: U32, +acc: U32) -> L.Checked(U32):
  match ok:
    case True{}: Done{exp_step_val(U32.is_ge(acc, 200000000), acc, U32.sub(code, 48))}
    case False{}: L.error(U32, "invalid numeric literal exponent")

def exp_go(s: String, state: L.Checked(U32)) -> L.Checked(U32):
  match s state:
    case _ Fail{err}: Fail{err}
    case SNil{} Done{acc}: Done{acc}
    case SCon{Chr{+code}, tail} Done{acc}: exp_go(tail, exp_step(Char.is_digit(Chr{code}), code, acc))

def parse_exp(s: String) -> L.Checked(U32):
  match s:
    case SNil{}: L.error(U32, "invalid numeric literal exponent")
    case non_empty: exp_go(non_empty, Done{0})

def trim(xs: Digits) -> Digits:
  match xs:
    case 0 <> t: trim(t)
    case other: other

type Leading is Data:
  Leading{digits: Digits, skipped: U32}

def strip_leading(xs: Digits, skipped: U32) -> Leading:
  match xs:
    case 0 <> t: strip_leading(t, U32.inc(skipped))
    case other: Leading{other, skipped}

type SignedPos is Data:
  SignedPos{neg: Bool, mag: U32}

def sat_add_rem(capped: Bool, +a: U32, +b: U32) -> U32:
  match capped:
    case True{}: 2000000000
    case False{}:
      +room = U32.sub(2000000000, a)
      Bool.pick(U32, U32.is_ge(b, room), 2000000000, U32.add(a, b))

def sat_add(+a: U32, b: U32) -> U32:
  sat_add_rem(U32.is_ge(a, 2000000000), a, b)

def sub_signed_ge(ge: Bool, a: U32, b: U32) -> SignedPos:
  match ge:
    case True{}: SignedPos{False{}, U32.sub(a, b)}
    case False{}: SignedPos{True{}, U32.sub(b, a)}

def sub_signed(+a: U32, +b: U32) -> SignedPos:
  sub_signed_ge(U32.is_ge(a, b), a, b)

def add_opposite(ge: Bool, an: Bool, +am: U32, bn: Bool, +bm: U32) -> SignedPos:
  match ge:
    case True{}:
      +d = U32.sub(am, bm)
      SignedPos{Bool.pick(Bool, U32.is_zero(d), False{}, an), d}
    case False{}: SignedPos{bn, U32.sub(bm, am)}

def add_signed_same(same: Bool, an: Bool, +am: U32, bn: Bool, +bm: U32) -> SignedPos:
  match same:
    case True{}: SignedPos{an, sat_add(am, bm)}
    case False{}: add_opposite(U32.is_ge(am, bm), an, am, bn, bm)

def add_signed(a: SignedPos, b: SignedPos) -> SignedPos:
  SignedPos{+an, am} = a
  SignedPos{+bn, bm} = b
  add_signed_same(Bool.not(Bool.xor(an, bn)), an, am, bn, bm)

type DecimalParts is Data:
  DecimalParts{whole: Digits, fraction: Digits}

def prepend_zeros(n: Nat, xs: Digits) -> Digits:
  match n:
    case 0n: xs
    case 1n+k: prepend_zeros(k, 0 <> xs)

def split_at(n: Nat, xs: Digits, acc: Digits) -> DecimalParts:
  match n xs:
    case 0n rest: DecimalParts{List.reverse(&2, U32, acc), rest}
    case 1n+k Nil{}: split_at(k, Nil{}, 0 <> acc)
    case 1n+k d <> rest: split_at(k, rest, d <> acc)

def decimal_parts(pos: SignedPos, ds: Digits) -> DecimalParts:
  SignedPos{neg, mag} = pos
  match neg:
    case True{}: DecimalParts{Nil{}, prepend_zeros(U32.to_nat(mag), ds)}
    case False{}: split_at(U32.to_nat(mag), ds, Nil{})

type Division is Data:
  Division{digits: Digits, bit: U32}

def div_digits(d: Division) -> Digits:
  Division{ds, _} = d
  ds

def div_bit(d: Division) -> U32:
  Division{_, b} = d
  b

# Long division by two on the whole-number digits, most significant first.
def half(xs: Digits, carry: U32, acc: Digits) -> Division:
  match xs:
    case Nil{}: Division{trim(List.reverse(&2, U32, acc)), carry}
    case d <> rest:
      +value = U32.add(U32.mul(carry, 10), d)
      half(rest, U32.and(value, 1), U32.shr(value) <> acc)

def integer_bits(fuel: Nat, xs: Digits, acc: Digits, msg: String) -> L.Checked(Digits):
  match fuel xs:
    case _ Nil{}: Done{acc}
    case 0n _: L.error(Digits, msg)
    case 1n+k ds:
      +part = half(ds, 0, Nil{})
      integer_bits(k, div_digits(part), div_bit(part) <> acc, msg)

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

def nb_bit(step: NextBit) -> U32:
  NextBit{b, _} = step
  b

def nb_source(step: NextBit) -> BitSource:
  NextBit{_, s} = step
  s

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

def mantissa(n: Nat, source: BitSource, hi: U32, +lo: U32, exp: U32, sign: U32) -> L.Checked(T.Cell):
  match n:
    case 0n: pack(U32.or(hi, U32.shln(exp, 20n)), lo, sign, next_bit(source))
    case 1n+k:
      +step = next_bit(source)
      mantissa(k, nb_source(step), U32.or(U32.shl(hi), U32.shrn(lo, 31n)), U32.or(U32.shl(lo), nb_bit(step)), exp, sign)

def leading_go(fuel: Nat, step: NextBit, +exp: U32, sign: U32) -> L.Checked(T.Cell):
  match fuel step:
    case 0n NextBit{0, source}: mantissa(52n, source, 0, 0, 0, sign)
    case 0n NextBit{_, source}: mantissa(52n, source, 0, 0, exp, sign)
    case 1n+k NextBit{0, source}: leading_go(k, next_bit(source), U32.sub(exp, 1), sign)
    case _ NextBit{_, source}: mantissa(52n, source, 0, 0, exp, sign)

def count_digits(xs: Digits, acc: U32) -> U32:
  match xs:
    case Nil{}: acc
    case _ <> t: count_digits(t, U32.inc(acc))

def start_zero(fraction: Digits, sign: U32) -> L.Checked(T.Cell):
  match fraction:
    case Nil{}: Done{T.Double{sign, 0}}
    case f: leading_go(1021n, next_bit(Source{Nil{}, f}), 1022, sign)

def start(whole: Digits, fraction: Digits, sign: U32) -> L.Checked(T.Cell):
  match whole:
    case Nil{}: start_zero(fraction, sign)
    case Con{_, +t}:
      exp = U32.add(1023, count_digits(t, 0))
      mantissa(52n, Source{t, fraction}, 0, 0, exp, sign)

def finite_float(finite: Bool, word: U32) -> L.Checked(T.Cell):
  match finite:
    case True{}: Done{T.Float{T.float_bits(word)}}
    case False{}: L.error(T.Cell, "FLOAT literal is out of range")

def pack_f32(+word: U32, sign: U32, guard: NextBit) -> L.Checked(T.Cell):
  NextBit{bit, rest} = guard
  up = U32.is_ne(bit, 0) && (U32.is_ne(U32.and(word, 1), 0) || sticky(rest))
  +rounded = U32.add(word, Bool.to_u32(up))
  finite_float(U32.is_lt(rounded, 2139095040), U32.or(rounded, sign))

def mantissa_f32(n: Nat, source: BitSource, mant: U32, exp: U32, sign: U32) -> L.Checked(T.Cell):
  match n:
    case 0n: pack_f32(U32.or(mant, U32.shln(exp, 23n)), sign, next_bit(source))
    case 1n+k:
      +step = next_bit(source)
      mantissa_f32(k, nb_source(step), U32.or(U32.shl(mant), nb_bit(step)), exp, sign)

def leading_f32(fuel: Nat, step: NextBit, +exp: U32, sign: U32) -> L.Checked(T.Cell):
  match fuel step:
    case 0n NextBit{0, source}: mantissa_f32(23n, source, 0, 0, sign)
    case 0n NextBit{_, source}: mantissa_f32(23n, source, 0, exp, sign)
    case 1n+k NextBit{0, source}: leading_f32(k, next_bit(source), U32.sub(exp, 1), sign)
    case _ NextBit{_, source}: mantissa_f32(23n, source, 0, exp, sign)

def start_f32_zero(fraction: Digits, sign: U32) -> L.Checked(T.Cell):
  match fraction:
    case Nil{}: Done{T.Float{T.float_bits(sign)}}
    case f: leading_f32(125n, next_bit(Source{Nil{}, f}), 126, sign)

def start_f32(whole: Digits, fraction: Digits, sign: U32) -> L.Checked(T.Cell):
  match whole:
    case Nil{}: start_f32_zero(fraction, sign)
    case Con{_, +t}:
      exp = U32.add(127, count_digits(t, 0))
      mantissa_f32(23n, Source{t, fraction}, 0, exp, sign)

def double_parts_build(parts: DecimalParts, sign: U32) -> L.Checked(T.Cell):
  DecimalParts{w, f} = parts
  do L.Checked<T.Cell>:
    bits : Digits <- integer_bits(1024n, trim(w), Nil{}, "DOUBLE literal is out of range")
    start(bits, trim(List.reverse(&2, U32, f)), sign)

def double_bounded(over: Bool, under: Bool, pos: SignedPos, ds: Digits, sign: U32) -> L.Checked(T.Cell):
  match over under:
    case True{} _: L.error(T.Cell, "DOUBLE literal is out of range")
    case _ True{}: Done{T.Double{sign, 0}}
    case _ _: double_parts_build(decimal_parts(pos, ds), sign)

def double_nonzero(ds: Digits, pos: SignedPos, sign: U32) -> L.Checked(T.Cell):
  match ds:
    case Nil{}: Done{T.Double{sign, 0}}
    case non_empty:
      SignedPos{+neg, +mag} = pos
      over = Bool.not(neg) && U32.is_gt(mag, 309)
      under = neg && U32.is_gt(mag, 324)
      double_bounded(over, under, SignedPos{neg, mag}, non_empty, sign)

def float_parts_build(parts: DecimalParts, sign: U32) -> L.Checked(T.Cell):
  DecimalParts{w, f} = parts
  do L.Checked<T.Cell>:
    bits : Digits <- integer_bits(128n, trim(w), Nil{}, "FLOAT literal is out of range")
    start_f32(bits, trim(List.reverse(&2, U32, f)), sign)

def float_bounded(over: Bool, under: Bool, pos: SignedPos, ds: Digits, sign: U32) -> L.Checked(T.Cell):
  match over under:
    case True{} _: L.error(T.Cell, "FLOAT literal is out of range")
    case _ True{}: Done{T.Float{T.float_bits(sign)}}
    case _ _: float_parts_build(decimal_parts(pos, ds), sign)

def float_nonzero(ds: Digits, pos: SignedPos, sign: U32) -> L.Checked(T.Cell):
  match ds:
    case Nil{}: Done{T.Float{T.float_bits(sign)}}
    case non_empty:
      SignedPos{+neg, +mag} = pos
      over = Bool.not(neg) && U32.is_gt(mag, 39)
      under = neg && U32.is_gt(mag, 46)
      float_bounded(over, under, SignedPos{neg, mag}, non_empty, sign)

def convert_real(is_double: Bool, ds: Digits, pos: SignedPos, sign: U32) -> L.Checked(T.Cell):
  match is_double:
    case True{}: double_nonzero(ds, pos, sign)
    case False{}: float_nonzero(ds, pos, sign)

def parse_sci_stripped(is_double: Bool, w_len: U32, lead: Leading, exp_neg: Bool, em: U32, negative: Bool) -> L.Checked(T.Cell):
  Leading{trimmed, skipped} = lead
  clean = List.reverse(&2, U32, trim(List.reverse(&2, U32, trimmed)))
  pos = add_signed(sub_signed(w_len, skipped), SignedPos{exp_neg, em})
  convert_real(is_double, clean, pos, Bool.pick(U32, negative, 2147483648, 0))

def parse_sci_eval(is_double: Bool, +w: Digits, f: Digits, exp_neg: Bool, em: U32, negative: Bool) -> L.Checked(T.Cell):
  parse_sci_stripped(is_double, count_digits(w, 0), strip_leading(List.append(&2, U32, w, f), 0), exp_neg, em, negative)

def parse_sci_digits(is_double: Bool, whole: String, fraction: String, exp_neg: Bool, exp_digits: String, negative: Bool) -> L.Checked(T.Cell):
  do L.Checked<T.Cell>:
    w : Digits <- digits(whole, Nil{})
    f : Digits <- digits(fraction, Nil{})
    em : U32 <- parse_exp(exp_digits)
    parse_sci_eval(is_double, w, f, exp_neg, em, negative)

def parse_sci_kind(is_double: Bool, is_float: Bool, whole: String, fraction: String, exp_neg: Bool, exp_digits: String, negative: Bool) -> L.Checked(T.Cell):
  match is_double is_float:
    case True{} _: parse_sci_digits(True{}, whole, fraction, exp_neg, exp_digits, negative)
    case _ True{}: parse_sci_digits(False{}, whole, fraction, exp_neg, exp_digits, negative)
    case _ _: L.error(T.Cell, "decimal literal requires FLOAT or DOUBLE")

def parse_sci(whole: String, fraction: String, exp_neg: Bool, exp_digits: String, negative: Bool, +kind: String) -> L.Checked(T.Cell):
  parse_sci_kind(String.eq(kind, "DOUBLE"), String.eq(kind, "FLOAT"), whole, fraction, exp_neg, exp_digits, negative)

def double(whole: String, fraction: String, negative: Bool) -> L.Checked(T.Cell):
  parse_sci(whole, fraction, False{}, "0", negative, "DOUBLE")

def parse(whole: String, fraction: String, negative: Bool, +kind: String) -> L.Checked(T.Cell):
  parse_sci(whole, fraction, False{}, "0", negative, kind)
