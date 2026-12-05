import Base

# The high and low words preserve every bit of 64-bit numbers, including signed
# two's-complement integers and IEEE 754 binary64 values.
type Cell is Data:
  Null{}
  Boolean{value: Bool}
  Signed{upper: U32, lower: U32}
  Unsigned{upper: U32, lower: U32}
  WideSigned{a: U32, b: U32, c: U32, d: U32}
  WideUnsigned{a: U32, b: U32, c: U32, d: U32}
  Float{value: F32}
  Double{upper: U32, lower: U32}
  Utf8{value: String}
  Bytes{value: List<&2, U32>}

type Column is Data:
  Column{name: String, sql_type: String}

type Table is Data:
  Table{columns: List<&2, Column>, rows: List<&2, List<&2, Cell>>}

def Rows() -> Data:
  List<&2, List<&2, Cell>>

type RowBatch is Data:
  RowBatch{rows: Rows, rest: Rows}

def take_rows_done(rows: Rows, done: Bool, +n: U32, acc: Rows) -> RowBatch:
  match rows:
    case Nil{}: RowBatch{List.reverse(&2, List<&2, Cell>, acc), Nil{}}
    case row <> tail:
      match done:
        case True{}: RowBatch{List.reverse(&2, List<&2, Cell>, acc), row <> tail}
        case False{}:
          +rem = (n - 1 : U32)
          take_rows_done(tail, U32.is_zero(rem), rem, row <> acc)

def take_rows(rows: Rows, +n: U32, acc: Rows) -> RowBatch:
  take_rows_done(rows, U32.is_zero(n), n, acc)

def batch_size() -> U32:
  2048

# Named POSIX errno constants used across bend-arrow Fallible outcomes.
def err_noent() -> U32:
  2

def err_io() -> U32:
  5

def err_badf() -> U32:
  9

def err_again() -> U32:
  11

def err_acces() -> U32:
  13

def err_exist() -> U32:
  17

def err_inval() -> U32:
  22

def err_rofs() -> U32:
  30

def err_overflow() -> U32:
  75

def err_inprogress() -> U32:
  115

def err_name(+code: U32) -> String:
  Bool.pick(String, U32.is_eq(code, 2), "ENOENT",
    Bool.pick(String, U32.is_eq(code, 5), "EIO",
      Bool.pick(String, U32.is_eq(code, 9), "EBADF",
        Bool.pick(String, U32.is_eq(code, 11), "EAGAIN",
          Bool.pick(String, U32.is_eq(code, 13), "EACCES",
            Bool.pick(String, U32.is_eq(code, 17), "EEXIST",
              Bool.pick(String, U32.is_eq(code, 22), "EINVAL",
                Bool.pick(String, U32.is_eq(code, 30), "EROFS",
                  Bool.pick(String, U32.is_eq(code, 75), "EOVERFLOW",
                    Bool.pick(String, U32.is_eq(code, 115), "EINPROGRESS",
                      "ERR_" ++ U32.show(code)))))))))))

def Words64() -> Data:
  Sigma<&2, &2, U32, _ => U32>

# Ergonomic 64-bit integer and IEEE 754 floating-point cell constructors and accessors.
def int64_from_u32(n: U32) -> Cell:
  Signed{0, n}

def int64_from_i32(+bits: U32) -> Cell:
  Signed{(0 - (bits >> 31n) : U32), bits}

def int64_neg_u32(+mag: U32) -> Cell:
  Signed{Bool.pick(U32, U32.is_zero(mag), 0, 4294967295), (0 - mag : U32)}

def int64_parts(cell: Cell) -> Maybe<&2, Words64>:
  match cell:
    case Signed{upper, lower}: Some{(upper, lower)}
    case _: None{}

def uint64_from_u32(n: U32) -> Cell:
  Unsigned{0, n}

def uint64_parts(cell: Cell) -> Maybe<&2, Words64>:
  match cell:
    case Unsigned{upper, lower}: Some{(upper, lower)}
    case _: None{}

def float_bits(bits: U32) -> F32:
  U32{w} = bits
  F32{w}

def double_bits(upper: U32, lower: U32) -> Cell:
  Double{upper, lower}

def double_parts(cell: Cell) -> Maybe<&2, Words64>:
  match cell:
    case Double{upper, lower}: Some{(upper, lower)}
    case _: None{}

def double_pack_mag(fits_hi: Bool, +k: U32, exp: U32, +frac: U32, sign: U32) -> Cell:
  match fits_hi:
    case True{}:
      hi_mant = (frac << U32.to_nat((20 - k : U32)) : U32)
      Double{(sign .|. (exp << 20n) .|. hi_mant : U32), 0}
    case False{}:
      hi_mant = (frac >> U32.to_nat((k - 20 : U32)) : U32)
      lo_mant = (frac << U32.to_nat((52 - k : U32)) : U32)
      Double{(sign .|. (exp << 20n) .|. hi_mant : U32), lo_mant}

def double_from_mag_nonzero(zero: Bool, +mag: U32, bias: U32, sign: U32) -> Cell:
  match zero:
    case True{}: Double{sign, 0}
    case False{}:
      +k = U32.from_nat(U32.log2(mag))
      rem = (mag .^. (1 << U32.to_nat(k)) : U32)
      double_pack_mag(U32.is_le(k, 20), k, (bias + k : U32), rem, sign)

def double_from_u32(+n: U32) -> Cell:
  double_from_mag_nonzero(U32.is_zero(n), n, 1023, 0)

def double_from_i32(+bits: U32) -> Cell:
  +neg = U32.is_ge(bits, 2147483648)
  +mag = Bool.pick(U32, neg, (0 - bits : U32), bits)
  double_from_mag_nonzero(U32.is_zero(mag), mag, 1023, Bool.pick(U32, neg, 2147483648, 0))

def double_from_f32_finite(subnormal: Bool, sign: U32, exp: U32, +frac: U32) -> Cell:
  match subnormal:
    case True{}: double_from_mag_nonzero(U32.is_zero(frac), frac, 874, sign)
    case False{}: Double{(sign .|. ((exp + 896 : U32) << 20n) .|. (frac >> 3n) : U32), (frac << 29n : U32)}

def double_from_f32_parts(special: Bool, sign: U32, +exp: U32, +frac: U32) -> Cell:
  match special:
    case True{}: Double{(sign .|. 2146435072 .|. (frac >> 3n) : U32), (frac << 29n : U32)}
    case False{}: double_from_f32_finite(U32.is_zero(exp), sign, exp, frac)

def double_from_f32(value: F32) -> Cell:
  +bits = F32.bits(value)
  sign = (bits .&. 2147483648 : U32)
  +exp = ((bits >> 23n) .&. 255 : U32)
  frac = (bits .&. 8388607 : U32)
  double_from_f32_parts(U32.is_eq(exp, 255), sign, exp, frac)

def cell_null() -> Cell:
  Null{}

def cell_bool(value: Bool) -> Cell:
  Boolean{value}

def cell_i32(bits: U32) -> Cell:
  int64_from_i32(bits)

def cell_i64(upper: U32, lower: U32) -> Cell:
  Signed{upper, lower}

def cell_u32(value: U32) -> Cell:
  uint64_from_u32(value)

def cell_u64(upper: U32, lower: U32) -> Cell:
  Unsigned{upper, lower}

def cell_f32(value: F32) -> Cell:
  Float{value}

def cell_f64(upper: U32, lower: U32) -> Cell:
  Double{upper, lower}

def cell_text(value: String) -> Cell:
  Utf8{value}

def cell_blob(value: List<&2, U32>) -> Cell:
  Bytes{value}
