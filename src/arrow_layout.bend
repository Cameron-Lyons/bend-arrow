import Base
import ./table.bend as T

def Bytes() -> Data:
  List<&2, U32>

def Outcome(-A: Type) -> Type:
  Result<&1, &1, (U32 & String), A>

# Flat Arrow types supported by the IPC reader and writer.
type Physical is Data:
  Integer{width: U32, signed: Bool}
  Real{width: U32}
  Utf8Type{}
  Binary{}
  Bit{}

def kind(name: String) -> Maybe<&2, Physical>:
  match name:
    case "TINYINT": Some{Integer{8, True{}}}
    case "UTINYINT": Some{Integer{8, False{}}}
    case "SMALLINT": Some{Integer{16, True{}}}
    case "USMALLINT": Some{Integer{16, False{}}}
    case "INTEGER": Some{Integer{32, True{}}}
    case "INT": Some{Integer{32, True{}}}
    case "UINTEGER": Some{Integer{32, False{}}}
    case "BIGINT": Some{Integer{64, True{}}}
    case "UBIGINT": Some{Integer{64, False{}}}
    case "FLOAT": Some{Real{32}}
    case "DOUBLE": Some{Real{64}}
    case "VARCHAR": Some{Utf8Type{}}
    case "BLOB": Some{Binary{}}
    case "BOOLEAN": Some{Bit{}}
    case _: None{}

def signed_name(width: U32) -> String:
  match width:
    case 8: "TINYINT"
    case 16: "SMALLINT"
    case 32: "INTEGER"
    case _: "BIGINT"

def unsigned_name(width: U32) -> String:
  match width:
    case 8: "UTINYINT"
    case 16: "USMALLINT"
    case 32: "UINTEGER"
    case _: "UBIGINT"

def integer_name(width: U32, signed: Bool) -> String:
  match signed:
    case True{}: signed_name(width)
    case False{}: unsigned_name(width)

def sql_type(kind: Physical) -> String:
  match kind:
    case Integer{w, s}: integer_name(w, s)
    case Real{32}: "FLOAT"
    case Real{_}: "DOUBLE"
    case Utf8Type{}: "VARCHAR"
    case Binary{}: "BLOB"
    case Bit{}: "BOOLEAN"

def length_go(-A: Data, xs: List<&2, A>, acc: U32) -> U32:
  match xs:
    case Nil{}: acc
    case _ <> tail: length_go(A, tail, U32.inc(acc))

def length(-A: Data, xs: List<&2, A>) -> U32:
  length_go(A, xs, 0)

def valid_bytes(bs: Bytes) -> Bool:
  match bs:
    case Nil{}: True{}
    case b <> tail: U32.is_le(b, 255) && valid_bytes(tail)

def float_bits(x: U32) -> F32:
  U32{w} = x
  F32{w}

def le32_word(a: U32, b: U32, c: U32, d: U32) -> U32:
  (a .|. (b << 8n) .|. (c << 16n) .|. (d << 24n) : U32)

def join(xs: Bytes, ys: Bytes) -> Bytes:
  List.append(&2, U32, xs, ys)

def zeros(n: U32) -> Bytes:
  List.replicate(U32, U32.to_nat(n), 0)

def pad_size(+n: U32, +alignment: U32) -> U32:
  ((alignment - (n % alignment : U32) : U32) % alignment : U32)

def padded(+xs: Bytes, alignment: U32) -> Bytes:
  join(xs, zeros(pad_size(length(U32, xs), alignment)))

def u16(+n: U32) -> Bytes:
  [(n .&. 255 : U32), ((n >> 8n : U32) .&. 255 : U32)]

def u32(+n: U32) -> Bytes:
  [(n .&. 255 : U32), ((n >> 8n : U32) .&. 255 : U32), ((n >> 16n : U32) .&. 255 : U32), (n >> 24n : U32)]

def u64(+n: U32) -> Bytes:
  [(n .&. 255 : U32), ((n >> 8n : U32) .&. 255 : U32), ((n >> 16n : U32) .&. 255 : U32), (n >> 24n : U32), 0, 0, 0, 0]

def push_u32(+n: U32, acc: Bytes) -> Bytes:
  (n >> 24n : U32) <> ((n >> 16n : U32) .&. 255 : U32) <> ((n >> 8n : U32) .&. 255 : U32) <> (n .&. 255 : U32) <> acc

def push_u64(+n: U32, acc: Bytes) -> Bytes:
  0 <> 0 <> 0 <> 0 <> push_u32(n, acc)

def flag(b: Bool) -> U32:
  match b:
    case True{}: 1
    case False{}: 0

def bit_or(b: Bool, word: U32, mask: U32) -> U32:
  match b:
    case True{}: (word .|. mask : U32)
    case False{}: word

def bits_done(empty: Bool, word: U32, acc: Bytes) -> Bytes:
  match empty:
    case True{}: List.reverse(&2, U32, acc)
    case False{}: List.reverse(&2, U32, word <> acc)

def push_if(full: Bool, word: U32, acc: Bytes) -> Bytes:
  match full:
    case True{}: word <> acc
    case False{}: acc

def bits_go(xs: List<&2, Bool>, +mask: U32, word: U32, acc: Bytes) -> Bytes:
  match xs:
    case Nil{}: bits_done(U32.is_eq(mask, 1), word, acc)
    case h <> t:
      +full = U32.is_eq(mask, 128)
      +next_word = bit_or(h, word, mask)
      bits_go(t, Bool.pick(U32, full, 1, (mask << 1n : U32)), Bool.pick(U32, full, 0, next_word), push_if(full, next_word, acc))

def bits(xs: List<&2, Bool>, shift: U32, acc: U32) -> Bytes:
  bits_go(xs, (1 << U32.to_nat(shift) : U32), acc, Nil{})

type Split is Data:
  Parts{cells: List<&2, T.Cell>, rest: List<&2, List<&2, T.Cell>>}

def first_column_go(rows: List<&2, List<&2, T.Cell>>, cells: List<&2, T.Cell>, rest: List<&2, List<&2, T.Cell>>) -> Outcome(Split):
  match rows:
    case Nil{}: Done{Parts{List.reverse(&2, T.Cell, cells), List.reverse(&2, List<&2, T.Cell>, rest)}}
    case Nil{} <> _: Fail{(22, "row has fewer cells than fields")}
    case (h <> t) <> next: first_column_go(next, h <> cells, t <> rest)

def first_column(rows: List<&2, List<&2, T.Cell>>) -> Outcome(Split):
  first_column_go(rows, Nil{}, Nil{})

def integer_fits_signed(width: U32, +high: U32, +low: U32) -> Bool:
  match width:
    case 64: True{}
    case 32: U32.is_eq(high, (0 - (low >> 31n) : U32))
    case 16:
      +ext = (0 - ((low >> 15n) .&. 1) : U32)
      U32.is_eq(high, ext) && U32.is_eq((low .&. 4294901760 : U32), (ext .&. 4294901760 : U32))
    case 8:
      +ext = (0 - ((low >> 7n) .&. 1) : U32)
      U32.is_eq(high, ext) && U32.is_eq((low .&. 4294967040 : U32), (ext .&. 4294967040 : U32))
    case _: False{}

def integer_fits_unsigned(width: U32, high: U32, low: U32) -> Bool:
  match width:
    case 64: True{}
    case 32: U32.is_zero(high)
    case 16: U32.is_zero(high) && U32.is_le(low, 65535)
    case 8: U32.is_zero(high) && U32.is_le(low, 255)
    case _: False{}

def integer_fits(width: U32, signed: Bool, high: U32, low: U32) -> Bool:
  match signed:
    case True{}: integer_fits_signed(width, high, low)
    case False{}: integer_fits_unsigned(width, high, low)
