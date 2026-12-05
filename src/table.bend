import Base

# The high and low words preserve every bit of 64-bit numbers, including signed
# two's-complement integers and IEEE 754 binary64 values.
type TimeUnit is Data:
  Second{}
  Millisecond{}
  Microsecond{}
  Nanosecond{}

type DataType is Data:
  TBoolean{}
  TInt{width: U32, signed: Bool}
  TFloat{}
  TDouble{}
  TUtf8{}
  TBinary{}
  TDate32{}
  TTimestamp{unit: TimeUnit, tz: Maybe<&2, String>}
  TDecimal128{precision: U32, scale: U32}
  TList{elem_type: DataType, elem_nullable: Bool}
  TStruct{fields: List<&2, Sigma<&2, &2, String, _ => Sigma<&2, &2, DataType, _ => Bool>>>}
  TMap{key_type: DataType, val_type: DataType, val_nullable: Bool}

def StructField() -> Data:
  Sigma<&2, &2, String, _ => Sigma<&2, &2, DataType, _ => Bool>>

def struct_field(name: String, dtype: DataType, nullable: Bool) -> StructField:
  (name, (dtype, nullable))

def field_name(f: StructField) -> String:
  (name, _) = f
  name

def field_type(f: StructField) -> DataType:
  (_, (dtype, _)) = f
  dtype

def field_nullable(f: StructField) -> Bool:
  (_, (_, nullable)) = f
  nullable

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
  Date32{days: U32}
  Timestamp{upper: U32, lower: U32}
  Decimal128{a: U32, b: U32, c: U32, d: U32}
  ListVal{items: List<&2, Cell>}
  StructVal{fields: List<&2, Cell>}
  MapVal{entries: List<&2, Sigma<&2, &2, Cell, _ => Cell>>}

def MapEntry() -> Data:
  Sigma<&2, &2, Cell, _ => Cell>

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

def cell_date32(days: U32) -> Cell:
  Date32{days}

def cell_timestamp(upper: U32, lower: U32) -> Cell:
  Timestamp{upper, lower}

def cell_decimal128(a: U32, b: U32, c: U32, d: U32) -> Cell:
  Decimal128{a, b, c, d}

def cell_list(items: List<&2, Cell>) -> Cell:
  ListVal{items}

def cell_struct(fields: List<&2, Cell>) -> Cell:
  StructVal{fields}

def cell_map(entries: List<&2, MapEntry>) -> Cell:
  MapVal{entries}

# Canonical formatting and parsing of logical and nested DataTypes into Column.sql_type strings.
def show_i32_neg(is_min: Bool, +bits: U32) -> String:
  match is_min:
    case True{}: "-2147483648"
    case False{}: "-" ++ U32.show((0 - bits : U32))

def show_i32_signed(neg: Bool, +bits: U32) -> String:
  match neg:
    case True{}: show_i32_neg(U32.is_eq(bits, 2147483648), bits)
    case False{}: U32.show(bits)

def show_i32(+bits: U32) -> String:
  show_i32_signed(U32.is_ge(bits, 2147483648), bits)

def escape_char_step(need: Bool, c: Char, rest: String) -> String:
  match need:
    case True{}: SCon{Chr{92}, SCon{c, rest}}
    case False{}: SCon{c, rest}

def escape_str(s: String, +delim: U32) -> String:
  match s:
    case SNil{}: SNil{}
    case SCon{Chr{+code}, t}:
      escape_char_step(U32.is_eq(code, 92) || U32.is_eq(code, delim), Chr{code}, escape_str(t, delim))

def is_ident_char(+c: U32) -> Bool:
  (U32.is_ge(c, 65) && U32.is_le(c, 90))
    || (U32.is_ge(c, 97) && U32.is_le(c, 122))
    || (U32.is_ge(c, 48) && U32.is_le(c, 57))
    || U32.is_eq(c, 95)

def all_ident_chars(s: String) -> Bool:
  match s:
    case SNil{}: True{}
    case SCon{Chr{c}, t}: is_ident_char(c) && all_ident_chars(t)

def is_bare_ident(s: String) -> Bool:
  match s:
    case SNil{}: False{}
    case non_empty: all_ident_chars(non_empty)

def format_field_name(+name: String) -> String:
  Bool.pick(String, is_bare_ident(name), name, "\"" ++ escape_str(name, 34) ++ "\"")

def format_time_unit(u: TimeUnit) -> String:
  match u:
    case Second{}: "TIMESTAMP_S"
    case Millisecond{}: "TIMESTAMP_MS"
    case Microsecond{}: "TIMESTAMP_US"
    case Nanosecond{}: "TIMESTAMP_NS"

def format_tz(tz: Maybe<&2, String>) -> String:
  match tz:
    case None{}: ""
    case Some{z}: "[" ++ escape_str(z, 93) ++ "]"

def format_int_type(width: U32, signed: Bool) -> String:
  match width signed:
    case 8 True{}: "TINYINT"
    case 16 True{}: "SMALLINT"
    case 32 True{}: "INTEGER"
    case _ True{}: "BIGINT"
    case 8 False{}: "UTINYINT"
    case 16 False{}: "USMALLINT"
    case 32 False{}: "UINTEGER"
    case _ False{}: "UBIGINT"

def null_suffix(nullable: Bool) -> String:
  Bool.pick(String, nullable, "", " NOT NULL")

type FmtMode is Data:
  FmtType{dt: DataType}
  FmtFields{first: Bool}

def format_go(+depth: Nat, fs: List<&2, StructField>, mode: FmtMode) -> String:
  match depth fs mode:
    case 0n _ _: ""
    case 1n+ +d _ FmtType{dt}:
      match dt:
        case TBoolean{}: "BOOLEAN"
        case TInt{w, s}: format_int_type(w, s)
        case TFloat{}: "FLOAT"
        case TDouble{}: "DOUBLE"
        case TUtf8{}: "VARCHAR"
        case TBinary{}: "BLOB"
        case TDate32{}: "DATE"
        case TTimestamp{u, tz}: format_time_unit(u) ++ format_tz(tz)
        case TDecimal128{p, s}: "DECIMAL(" ++ U32.show(p) ++ "," ++ show_i32(s) ++ ")"
        case TList{et, nl}: "LIST<" ++ format_go(d, Nil{}, FmtType{et}) ++ null_suffix(nl) ++ ">"
        case TStruct{fields}: "STRUCT<" ++ format_go(d, fields, FmtFields{True{}}) ++ ">"
        case TMap{kt, vt, vnl}:
          "MAP<" ++ format_go(d, Nil{}, FmtType{kt}) ++ "," ++ format_go(d, Nil{}, FmtType{vt}) ++ null_suffix(vnl) ++ ">"
    case 1n+ +d Nil{} FmtFields{_}: ""
    case 1n+ +d Con{Tuple{name, Tuple{ft, nl}}, rest} FmtFields{first}:
      sep = Bool.pick(String, first, "", ",")
      sep ++ format_field_name(name) ++ ":" ++ format_go(d, Nil{}, FmtType{ft}) ++ null_suffix(nl)
        ++ format_go(depth, rest, FmtFields{False{}})

def format_type(dt: DataType) -> String:
  format_go(64n, Nil{}, FmtType{dt})

def column_of(name: String, dt: DataType) -> Column:
  Column{name, format_type(dt)}

def type_eq(a: DataType, b: DataType) -> Bool:
  String.eq(format_type(a), format_type(b))

# Parser for DataType strings.
type StrStep is Data:
  StrStep{value: String, rest: String}

type U32Step is Data:
  U32Step{value: U32, rest: String}

type TypeStep is Data:
  TypeStep{dtype: DataType, rest: String}

type FieldsStep is Data:
  FieldsStep{fields: List<&2, StructField>, rest: String}

def skip_ws(s: String) -> String:
  match s:
    case SCon{Chr{32}, t}: skip_ws(t)
    case SCon{Chr{9}, t}: skip_ws(t)
    case other: other

def strip_prefix_go(prefix: String, s: String, ok: Bool) -> Maybe<&2, String>:
  match prefix s ok:
    case _ _ False{}: None{}
    case SNil{} rest True{}: Some{rest}
    case SCon{Chr{a}, pt} SCon{Chr{b}, st} True{}: strip_prefix_go(pt, st, U32.is_eq(a, b))
    case _ _ True{}: None{}

def strip_prefix(prefix: String, s: String) -> Maybe<&2, String>:
  strip_prefix_go(prefix, s, True{})

type EscState is Data:
  EscDone{res: Maybe<&2, StrStep>}
  EscCont{esc: Bool, acc: String}

def esc_step(is_end: Bool, is_esc: Bool, code: U32, t: String, acc: String) -> EscState:
  match is_end is_esc:
    case True{} _: EscDone{Some{StrStep{String.reverse(acc), t}}}
    case False{} True{}: EscCont{True{}, acc}
    case False{} False{}: EscCont{False{}, SCon{Chr{code}, acc}}

def take_escaped_go(s: String, st: EscState, +delim: U32) -> Maybe<&2, StrStep>:
  match s st:
    case _ EscDone{res}: res
    case SNil{} EscCont{_, _}: None{}
    case SCon{c, rest} EscCont{True{}, acc}: take_escaped_go(rest, EscCont{False{}, SCon{c, acc}}, delim)
    case SCon{Chr{+code}, +t} EscCont{False{}, acc}:
      take_escaped_go(t, esc_step(U32.is_eq(code, delim), U32.is_eq(code, 92), code, t, acc), delim)

type ScanState is Data:
  ScanDone{step: StrStep}
  ScanCont{acc: String}

def scan_step(keep: Bool, code: U32, t: String, acc: String) -> ScanState:
  match keep:
    case True{}: ScanCont{SCon{Chr{code}, acc}}
    case False{}: ScanDone{StrStep{String.reverse(acc), SCon{Chr{code}, t}}}

def take_ident_go(s: String, st: ScanState) -> StrStep:
  match s st:
    case _ ScanDone{res}: res
    case SNil{} ScanCont{acc}: StrStep{String.reverse(acc), SNil{}}
    case SCon{Chr{+code}, +t} ScanCont{acc}:
      stop = U32.is_eq(code, 58) || U32.is_eq(code, 44) || U32.is_eq(code, 62) || U32.is_eq(code, 32)
      take_ident_go(t, scan_step(Bool.not(stop), code, t, acc))

def check_nonempty_ident(step: StrStep) -> Maybe<&2, StrStep>:
  match step:
    case StrStep{SNil{}, _}: None{}
    case StrStep{name, rest}: Some{StrStep{name, rest}}

def parse_field_name_go(s: String) -> Maybe<&2, StrStep>:
  match s:
    case SCon{Chr{34}, t}: take_escaped_go(t, EscCont{False{}, SNil{}}, 34)
    case other: check_nonempty_ident(take_ident_go(other, ScanCont{SNil{}}))

def parse_field_name(s: String) -> Maybe<&2, StrStep>:
  parse_field_name_go(skip_ws(s))

def take_digits_go(s: String, st: ScanState) -> StrStep:
  match s st:
    case _ ScanDone{res}: res
    case SNil{} ScanCont{acc}: StrStep{String.reverse(acc), SNil{}}
    case SCon{Chr{+code}, +t} ScanCont{acc}:
      take_digits_go(t, scan_step(U32.is_ge(code, 48) && U32.is_le(code, 57), code, t, acc))

def wrap_u32_step(m: Maybe<&2, U32>, rest: String) -> Maybe<&2, U32Step>:
  match m:
    case None{}: None{}
    case Some{n}: Some{U32Step{n, rest}}

def parse_u32_step(step: StrStep) -> Maybe<&2, U32Step>:
  StrStep{digits, rest} = step
  wrap_u32_step(U32.read(digits), rest)

def parse_u32_prefix(s: String) -> Maybe<&2, U32Step>:
  parse_u32_step(take_digits_go(skip_ws(s), ScanCont{SNil{}}))

def parse_i32_neg(r: Maybe<&2, U32Step>) -> Maybe<&2, U32Step>:
  match r:
    case None{}: None{}
    case Some{U32Step{+n, rest}}:
      Bool.pick(Maybe<&2, U32Step>, U32.is_le(n, 2147483648), Some{U32Step{(0 - n : U32), rest}}, None{})

def parse_i32_pos(r: Maybe<&2, U32Step>) -> Maybe<&2, U32Step>:
  match r:
    case None{}: None{}
    case Some{U32Step{+n, rest}}:
      Bool.pick(Maybe<&2, U32Step>, U32.is_le(n, 2147483647), Some{U32Step{n, rest}}, None{})

def parse_i32_go(s: String) -> Maybe<&2, U32Step>:
  match s:
    case SCon{Chr{45}, t}: parse_i32_neg(parse_u32_prefix(t))
    case other: parse_i32_pos(parse_u32_prefix(other))

def parse_i32_prefix(s: String) -> Maybe<&2, U32Step>:
  parse_i32_go(skip_ws(s))

def take_word_go(s: String, st: ScanState) -> StrStep:
  match s st:
    case _ ScanDone{res}: res
    case SNil{} ScanCont{acc}: StrStep{String.reverse(acc), SNil{}}
    case SCon{Chr{+code}, +t} ScanCont{acc}:
      take_word_go(t, scan_step(is_ident_char(code), code, t, acc))

def wrap_tz(unit: TimeUnit, r: Maybe<&2, StrStep>) -> Maybe<&2, TypeStep>:
  match r:
    case None{}: None{}
    case Some{StrStep{tz, rest}}: Some{TypeStep{TTimestamp{unit, Some{tz}}, rest}}

def parse_opt_tz(unit: TimeUnit, s: String) -> Maybe<&2, TypeStep>:
  match s:
    case SCon{Chr{91}, t}: wrap_tz(unit, take_escaped_go(t, EscCont{False{}, SNil{}}, 93))
    case rest: Some{TypeStep{TTimestamp{unit, None{}}, rest}}

def parse_dec_close(p: U32, sc: U32, s: String) -> Maybe<&2, TypeStep>:
  match s:
    case SCon{Chr{41}, r4}: Some{TypeStep{TDecimal128{p, sc}, r4}}
    case _: None{}

def parse_dec_scale(p: U32, r: Maybe<&2, U32Step>) -> Maybe<&2, TypeStep>:
  match r:
    case None{}: None{}
    case Some{U32Step{sc, r3}}: parse_dec_close(p, sc, skip_ws(r3))

def parse_dec_comma(p: U32, s: String) -> Maybe<&2, TypeStep>:
  match s:
    case SCon{Chr{44}, r2}: parse_dec_scale(p, parse_i32_prefix(r2))
    case _: None{}

def parse_dec_prec(ok: Bool, p: U32, r1: String) -> Maybe<&2, TypeStep>:
  match ok:
    case False{}: None{}
    case True{}: parse_dec_comma(p, skip_ws(r1))

def parse_dec_p(r: Maybe<&2, U32Step>) -> Maybe<&2, TypeStep>:
  match r:
    case None{}: None{}
    case Some{U32Step{+p, r1}}: parse_dec_prec(U32.is_ge(p, 1) && U32.is_le(p, 38), p, r1)

def parse_dec_open(s: String) -> Maybe<&2, TypeStep>:
  match s:
    case SCon{Chr{40}, after}: parse_dec_p(parse_u32_prefix(after))
    case _: None{}

def parse_not_null_res(r: Maybe<&2, String>, fallback: String) -> Bool & String:
  match r:
    case Some{rest}: (False{}, skip_ws(rest))
    case None{}: (True{}, fallback)

def parse_not_null(s: String) -> Bool & String:
  +trimmed = skip_ws(s)
  parse_not_null_res(strip_prefix("NOT NULL", trimmed), trimmed)

type WordKind is Data:
  WList{}
  WStruct{}
  WMap{}
  WOther{}

def classify_word(+word: String) -> WordKind:
  Bool.pick(WordKind, String.eq(word, "LIST"), WList{},
    Bool.pick(WordKind, String.eq(word, "STRUCT"), WStruct{},
      Bool.pick(WordKind, String.eq(word, "MAP"), WMap{}, WOther{})))

type SimpleType is Data:
  SimpleType{key: String, dt: DataType}

def simple_type_entries() -> List<&2, SimpleType>:
  SimpleType{"BOOLEAN", TBoolean{}} <> SimpleType{"BOOL", TBoolean{}}
    <> SimpleType{"TINYINT", TInt{8, True{}}} <> SimpleType{"UTINYINT", TInt{8, False{}}}
    <> SimpleType{"SMALLINT", TInt{16, True{}}} <> SimpleType{"USMALLINT", TInt{16, False{}}}
    <> SimpleType{"INTEGER", TInt{32, True{}}} <> SimpleType{"INT", TInt{32, True{}}}
    <> SimpleType{"UINTEGER", TInt{32, False{}}} <> SimpleType{"UINT", TInt{32, False{}}}
    <> SimpleType{"BIGINT", TInt{64, True{}}} <> SimpleType{"UBIGINT", TInt{64, False{}}}
    <> SimpleType{"FLOAT", TFloat{}} <> SimpleType{"REAL", TFloat{}} <> SimpleType{"DOUBLE", TDouble{}}
    <> SimpleType{"VARCHAR", TUtf8{}} <> SimpleType{"TEXT", TUtf8{}}
    <> SimpleType{"BLOB", TBinary{}} <> SimpleType{"BYTEA", TBinary{}}
    <> SimpleType{"DATE", TDate32{}} <> SimpleType{"DATE32", TDate32{}}
    <> SimpleType{"TIMESTAMPTZ", TTimestamp{Microsecond{}, Some{"UTC"}}}
    <> Nil{}

def lookup_simple(entries: List<&2, SimpleType>, +word: String, acc: Maybe<&2, DataType>) -> Maybe<&2, DataType>:
  match entries:
    case Nil{}: acc
    case SimpleType{k, dt} <> tail:
      lookup_simple(tail, word, Bool.pick(Maybe<&2, DataType>, String.eq(word, k), Some{dt}, acc))

type SpecialWord is Data:
  SWNone{}
  SWDecimal{}
  SWTs{unit: TimeUnit}

def classify_special(+word: String) -> SpecialWord:
  Bool.pick(SpecialWord, String.eq(word, "DECIMAL"), SWDecimal{},
    Bool.pick(SpecialWord, String.eq(word, "TIMESTAMP"), SWTs{Microsecond{}},
      Bool.pick(SpecialWord, String.eq(word, "TIMESTAMP_S"), SWTs{Second{}},
        Bool.pick(SpecialWord, String.eq(word, "TIMESTAMP_MS"), SWTs{Millisecond{}},
          Bool.pick(SpecialWord, String.eq(word, "TIMESTAMP_US"), SWTs{Microsecond{}},
            Bool.pick(SpecialWord, String.eq(word, "TIMESTAMP_NS"), SWTs{Nanosecond{}}, SWNone{}))))))

def parse_special_word(sw: SpecialWord, rest: String) -> Maybe<&2, TypeStep>:
  match sw:
    case SWDecimal{}: parse_dec_open(skip_ws(rest))
    case SWTs{u}: parse_opt_tz(u, rest)
    case SWNone{}: None{}

def parse_simple_found(found: Maybe<&2, DataType>, word: String, rest: String) -> Maybe<&2, TypeStep>:
  match found:
    case Some{dt}: Some{TypeStep{dt, rest}}
    case None{}: parse_special_word(classify_special(word), rest)

def parse_simple_word(+word: String, rest: String) -> Maybe<&2, TypeStep>:
  parse_simple_found(lookup_simple(simple_type_entries(), word, None{}), word, rest)

type ParseMode is Data:
  PMType{}
  PMWord{word: String, rest: String}
  PMListOpen{s: String}
  PMStructOpen{s: String}
  PMStructEmpty{s: String}
  PMMapOpen{s: String}
  PMMapKey{res: Maybe<&2, TypeStep>}
  PMMapComma{kt: DataType, s: String}
  PMFields{acc: List<&2, StructField>}
  PMFieldName{r: Maybe<&2, StrStep>, acc: List<&2, StructField>}
  PMFieldColon{fname: String, s: String, acc: List<&2, StructField>}
  PMFieldVal{fname: String, res: Maybe<&2, TypeStep>, acc: List<&2, StructField>}
  PMFieldSep{s: String, acc: List<&2, StructField>}

type ParseOut is Data:
  POType{step: TypeStep}
  POFields{step: FieldsStep}

def unwrap_po_type(r: Maybe<&2, ParseOut>) -> Maybe<&2, TypeStep>:
  match r:
    case Some{POType{ts}}: Some{ts}
    case _: None{}

def parse_close_gt_list(et: DataType, pair: Bool & String) -> Maybe<&2, ParseOut>:
  (nl, r2) = pair
  match r2:
    case SCon{Chr{62}, r3}: Some{POType{TypeStep{TList{et, nl}, r3}}}
    case _: None{}

def parse_finish_list(res: Maybe<&2, ParseOut>) -> Maybe<&2, ParseOut>:
  match res:
    case Some{POType{TypeStep{et, r1}}}: parse_close_gt_list(et, parse_not_null(r1))
    case _: None{}

def parse_finish_struct(res: Maybe<&2, ParseOut>) -> Maybe<&2, ParseOut>:
  match res:
    case Some{POFields{FieldsStep{fs, r1}}}: Some{POType{TypeStep{TStruct{fs}, r1}}}
    case _: None{}

def parse_close_gt_map(kt: DataType, vt: DataType, pair: Bool & String) -> Maybe<&2, ParseOut>:
  (vnl, r2) = pair
  match r2:
    case SCon{Chr{62}, r3}: Some{POType{TypeStep{TMap{kt, vt, vnl}, r3}}}
    case _: None{}

def parse_finish_map_val(kt: DataType, res: Maybe<&2, ParseOut>) -> Maybe<&2, ParseOut>:
  match res:
    case Some{POType{TypeStep{vt, r1}}}: parse_close_gt_map(kt, vt, parse_not_null(r1))
    case _: None{}

def wrap_simple(r: Maybe<&2, TypeStep>) -> Maybe<&2, ParseOut>:
  match r:
    case Some{ts}: Some{POType{ts}}
    case None{}: None{}

def parse_word_kind(kind: WordKind, word: String, rest: String) -> ParseMode:
  match kind:
    case WList{}: PMListOpen{skip_ws(rest)}
    case WStruct{}: PMStructOpen{skip_ws(rest)}
    case WMap{}: PMMapOpen{skip_ws(rest)}
    case WOther{}: PMWord{word, rest}

def word_mode(step: StrStep) -> ParseMode:
  StrStep{+w, r} = step
  parse_word_kind(classify_word(w), w, r)

def field_sep_mode(fname: String, ft: DataType, pair: Bool & String, acc: List<&2, StructField>) -> ParseMode:
  (nl, r4) = pair
  PMFieldSep{r4, struct_field(fname, ft, nl) <> acc}

def parse_go(fuel: Nat, s: String, mode: ParseMode) -> Maybe<&2, ParseOut>:
  match fuel mode:
    case 0n _: None{}
    case 1n+f PMType{}: parse_go(f, "", word_mode(take_word_go(skip_ws(s), ScanCont{SNil{}})))
    case 1n+f PMWord{word, rest}: wrap_simple(parse_simple_word(word, rest))
    case 1n+f PMListOpen{SCon{Chr{60}, after}}: parse_finish_list(parse_go(f, after, PMType{}))
    case 1n+f PMListOpen{_}: None{}
    case 1n+f PMStructOpen{SCon{Chr{60}, after}}: parse_go(f, "", PMStructEmpty{skip_ws(after)})
    case 1n+f PMStructOpen{_}: None{}
    case 1n+f PMStructEmpty{SCon{Chr{62}, done}}: Some{POType{TypeStep{TStruct{Nil{}}, done}}}
    case 1n+f PMStructEmpty{more}: parse_finish_struct(parse_go(f, more, PMFields{Nil{}}))
    case 1n+ +f PMMapOpen{SCon{Chr{60}, after}}: parse_go(f, "", PMMapKey{unwrap_po_type(parse_go(f, after, PMType{}))})
    case 1n+f PMMapOpen{_}: None{}
    case 1n+f PMMapKey{Some{TypeStep{kt, r1}}}: parse_go(f, "", PMMapComma{kt, skip_ws(r1)})
    case 1n+f PMMapKey{None{}}: None{}
    case 1n+f PMMapComma{kt, SCon{Chr{44}, r2}}: parse_finish_map_val(kt, parse_go(f, r2, PMType{}))
    case 1n+f PMMapComma{_, _}: None{}
    case 1n+f PMFields{acc}: parse_go(f, "", PMFieldName{parse_field_name(s), acc})
    case 1n+f PMFieldName{Some{StrStep{fname, r1}}, acc}: parse_go(f, "", PMFieldColon{fname, skip_ws(r1), acc})
    case 1n+f PMFieldName{None{}, _}: None{}
    case 1n+ +f PMFieldColon{fname, SCon{Chr{58}, r2}, acc}:
      parse_go(f, "", PMFieldVal{fname, unwrap_po_type(parse_go(f, r2, PMType{})), acc})
    case 1n+f PMFieldColon{_, _, _}: None{}
    case 1n+f PMFieldVal{fname, Some{TypeStep{ft, r3}}, acc}:
      parse_go(f, "", field_sep_mode(fname, ft, parse_not_null(r3), acc))
    case 1n+f PMFieldVal{_, None{}, _}: None{}
    case 1n+f PMFieldSep{SCon{Chr{62}, r5}, acc}: Some{POFields{FieldsStep{List.reverse(&2, StructField, acc), r5}}}
    case 1n+f PMFieldSep{SCon{Chr{44}, r5}, acc}: parse_go(f, r5, PMFields{acc})
    case 1n+f PMFieldSep{_, _}: None{}

def parse_eof_check(dt: DataType, rest: String) -> Maybe<&2, DataType>:
  match rest:
    case SNil{}: Some{dt}
    case _: None{}

def parse_type_done(res: Maybe<&2, ParseOut>) -> Maybe<&2, DataType>:
  match res:
    case Some{POType{TypeStep{dt, rest}}}: parse_eof_check(dt, skip_ws(rest))
    case _: None{}

def parse_type(+s: String) -> Maybe<&2, DataType>:
  parse_type_done(parse_go(Nat.mul(8n, Nat.add(32n, String.length(s))), s, PMType{}))
