import Base
import ./table.bend as T
import ./arrow_layout.bend as A
import ./utf8.bend as UTF8

def Bytes() -> Data:
  A.Bytes

def Rows() -> Data:
  T.Rows

def Error() -> Type:
  U32 & String

def push_rev(xs: Bytes(), acc: Bytes()) -> Bytes():
  List.reverse.go(&2, U32, xs, acc)

def join_go(parts: List<&2, Bytes()>, acc: Bytes()) -> Bytes():
  match parts:
    case Nil{}: List.reverse(&2, U32, acc)
    case p <> rest: join_go(rest, push_rev(p, acc))

def join(parts: List<&2, Bytes()>) -> Bytes():
  join_go(parts, Nil{})

def byte_count(xs: Bytes(), acc: U32) -> U32:
  A.length_go(U32, xs, acc)

def le32(+x: U32) -> Bytes():
  A.u32(x)

# A U32 varint needs at most five bytes. Compact Thrift zigzags signed integers.
def varint.go(fuel: Nat, +n: U32, small: Bool) -> Bytes():
  match fuel small:
    case 0n _: [n]
    case _ True{}: [n]
    case 1n+p False{}:
      +next = (n >> 7n : U32)
      ((n .&. 127) .|. 128 : U32) <> varint.go(p, next, U32.is_lt(next, 128))

def varint(+n: U32) -> Bytes():
  varint.go(4n, n, U32.is_lt(n, 128))

def number(n: U32) -> Bytes():
  varint((n << 1n : U32))

def list_header(+num: U32, item: U32, short: Bool) -> Bytes():
  match short:
    case True{}: [((num << 4n) .|. item : U32)]
    case False{}: (240 .|. item : U32) <> varint(num)

def structs(+count: U32) -> Bytes():
  list_header(count, 12, U32.is_lt(count, 15))

def physical(kind: Maybe<&2, A.Physical>, name: String) -> Result<&1, &1, Error(), A.Physical>:
  match kind:
    case Some{p}: Done{p}
    case None{}: Fail{(22, "Unsupported Parquet column type " ++ name)}

def type_id(kind: A.Physical) -> U32:
  match kind:
    case A.Bit{}: 0
    case A.Integer{64, _}: 2
    case A.Integer{_, _}: 1
    case A.Real{32}: 4
    case A.Real{64}: 5
    case _: 6

def push_int_bytes_ok(w: U32, hi: U32, lo: U32, acc: Bytes()) -> Result<&1, &1, Error(), Bytes()>:
  match w:
    case 64: Done{A.push_u32(hi, A.push_u32(lo, acc))}
    case _: Done{A.push_u32(lo, acc)}

def push_int_bytes(ok: Bool, w: U32, hi: U32, lo: U32, acc: Bytes()) -> Result<&1, &1, Error(), Bytes()>:
  match ok:
    case False{}: Fail{(22, "Parquet integer out of range")}
    case True{}: push_int_bytes_ok(w, hi, lo, acc)

def push_binary_checked(+bytes: Bytes(), ok: Bool, acc: Bytes()) -> Result<&1, &1, Error(), Bytes()>:
  match ok:
    case False{}: Fail{(22, "BLOB cell contains a non-byte value")}
    case True{}:
      +n = A.length(U32, bytes)
      Done{push_rev(bytes, A.push_u32(n, acc))}

def push_utf8_result(r: Result<&1, &1, Error(), Bytes()>, acc: Bytes()) -> Result<&1, &1, Error(), Bytes()>:
  match r:
    case Fail{err}: Fail{err}
    case Done{bytes}: push_binary_checked(bytes, True{}, acc)

def push_plain(cell: T.Cell, kind: A.Physical, acc: Bytes()) -> Result<&1, &1, Error(), Bytes()>:
  match cell kind:
    case T.Null{} _: Done{acc}
    case T.Signed{+hi, +lo} A.Integer{+w, True{}}: push_int_bytes(A.integer_fits(w, True{}, hi, lo), w, hi, lo, acc)
    case T.Unsigned{+hi, +lo} A.Integer{+w, False{}}: push_int_bytes(A.integer_fits(w, False{}, hi, lo), w, hi, lo, acc)
    case T.Float{value} A.Real{32}: Done{A.push_u32(F32.bits(value), acc)}
    case T.Double{hi, lo} A.Real{64}: Done{A.push_u32(hi, A.push_u32(lo, acc))}
    case T.Bytes{+bs} A.Binary{}: push_binary_checked(bs, A.valid_bytes(bs), acc)
    case T.Utf8{s} A.Utf8Type{}: push_utf8_result(UTF8.encode(s), acc)
    case _ _: Fail{(22, "Parquet cell does not match its column type")}

def defined(cell: T.Cell) -> U32:
  match cell:
    case T.Null{}: 0
    case _: 1

type Slice is Data:
  Slice{levels: Bytes(), values: Bytes(), tails: Rows()}

# Peel one cell from each row in a single tail-recursive pass.
def slice_bool_go(rows: Rows(), levels: Bytes(), +mask: U32, word: U32, values: Bytes(), tails: Rows()) -> Result<&1, &1, Error(), Slice>:
  match rows:
    case Nil{}: Done{Slice{List.reverse(&2, U32, levels), A.bits_done(U32.is_eq(mask, 1), word, values), List.reverse(&2, List<&2, T.Cell>, tails)}}
    case Nil{} <> _: Fail{(22, "Parquet row has too few cells")}
    case (T.Null{} <> tail) <> rest:
      slice_bool_go(rest, 0 <> levels, mask, word, values, tail <> tails)
    case (T.Boolean{b} <> tail) <> rest:
      +full = U32.is_eq(mask, 128)
      +next_word = A.bit_or(b, word, mask)
      slice_bool_go(rest, 1 <> levels, Bool.pick(U32, full, 1, (mask << 1n : U32)), Bool.pick(U32, full, 0, next_word), A.push_if(full, next_word, values), tail <> tails)
    case _ <> _: Fail{(22, "Parquet cell does not match its column type")}

def slice_other_go(rows: Rows(), +kind: A.Physical, levels: Bytes(), values: Result<&1, &1, Error(), Bytes()>, tails: Rows()) -> Result<&1, &1, Error(), Slice>:
  match rows values:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{vs}:
      Done{Slice{List.reverse(&2, U32, levels), List.reverse(&2, U32, vs), List.reverse(&2, List<&2, T.Cell>, tails)}}
    case Nil{} <> _ _: Fail{(22, "Parquet row has too few cells")}
    case (+cell <> tail) <> rest Done{vs}:
      slice_other_go(rest, kind, defined(cell) <> levels, push_plain(cell, kind, vs), tail <> tails)

def slice(rows: Rows(), kind: A.Physical) -> Result<&1, &1, Error(), Slice>:
  match kind:
    case A.Bit{}: slice_bool_go(rows, Nil{}, 1, 0, Nil{}, Nil{})
    case k: slice_other_go(rows, k, Nil{}, Done{Nil{}}, Nil{})

# Definition levels use RLE for uniform groups and packed bytes for mixed
# groups. Grouping at eight-value boundaries avoids padding before a later
# run while keeping alternating nulls to one bit per row.
def level_run(n: U32, value: U32) -> Bytes():
  join([varint((n << 1n : U32)), [value]])

type LevelRun is Data:
  NoLevels{}
  RepeatedLevels{count: U32, value: U32}
  PackedLevels{groups: U32, reversed: Bytes()}

def level_flush(run: LevelRun, parts: List<&2, Bytes()>) -> List<&2, Bytes()>:
  match run:
    case NoLevels{}: parts
    case RepeatedLevels{n, value}: level_run(n, value) <> parts
    case PackedLevels{n, bytes}:
      join([varint(((n << 1n) .|. 1 : U32)), List.reverse(&2, U32, bytes)]) <> parts

type LevelState is Data:
  LevelState{run: LevelRun, parts: List<&2, Bytes()>}

def level_repeat(count: U32, bits: U32, n: U32, value: U32, parts: List<&2, Bytes()>, same: Bool) -> LevelState:
  match same:
    case True{}: LevelState{RepeatedLevels{(n + count : U32), value}, parts}
    case False{}: LevelState{RepeatedLevels{count, (bits .&. 1 : U32)}, level_flush(RepeatedLevels{n, value}, parts)}

def level_push(count: U32, +bits: U32, state: LevelState, uniform: Bool) -> LevelState:
  match state uniform:
    case LevelState{RepeatedLevels{n, +value}, parts} True{}:
      level_repeat(count, bits, n, value, parts, U32.is_eq(value, (bits .&. 1 : U32)))
    case LevelState{old, parts} True{}: LevelState{RepeatedLevels{count, (bits .&. 1 : U32)}, level_flush(old, parts)}
    case LevelState{PackedLevels{n, bytes}, parts} False{}: LevelState{PackedLevels{(n + 1 : U32), bits <> bytes}, parts}
    case LevelState{old, parts} False{}: LevelState{PackedLevels{1, [bits]}, level_flush(old, parts)}

def level_emit(count: U32, full_mask: U32, +bits: U32, state: LevelState) -> LevelState:
  uniform = U32.is_zero(bits) || U32.is_eq(bits, full_mask)
  level_push(count, bits, state, uniform)

def level_result(state: LevelState) -> Bytes():
  LevelState{run, parts} = state
  join(List.reverse(&2, Bytes(), level_flush(run, parts)))

def level_finish(count: U32, mask: U32, bits: U32, state: LevelState) -> Bytes():
  match count:
    case 0: level_result(state)
    case n: level_result(level_emit(n, (mask - 1 : U32), bits, state))

def level_step_state(full: Bool, bits: U32, state: LevelState) -> LevelState:
  match full:
    case True{}: level_emit(8, 255, bits, state)
    case False{}: state

def levels.go(xs: Bytes(), count: U32, +mask: U32, bits: U32, state: LevelState) -> Bytes():
  match xs:
    case Nil{}: level_finish(count, mask, bits, state)
    case h <> t:
      +full = U32.is_eq(mask, 128)
      +next_bits = A.bit_or(U32.is_ne(h, 0), bits, mask)
      levels.go(t, Bool.pick(U32, full, 0, U32.inc(count)), Bool.pick(U32, full, 1, (mask << 1n : U32)), Bool.pick(U32, full, 0, next_bits), level_step_state(full, next_bits, state))

def level_bytes(xs: Bytes()) -> Bytes():
  levels.go(xs, 0, 1, 0, LevelState{NoLevels{}, Nil{}})

def data_page(rows: U32, +payload: Bytes()) -> Bytes():
  +size = number(A.length(U32, payload))
  # PageHeader, then DataPageHeader with PLAIN values and RLE levels.
  join([[21, 0, 21], size, [21], size, [44, 21], number(rows), [21, 0, 21, 6, 21, 6, 0, 0], payload])

# Compact field tags contain the field-ID delta and the wire type.
def i32_field(delta: U32, n: U32) -> Bytes():
  ((delta << 4n) .|. 5 : U32) <> number(n)

def i64_field(delta: U32, n: U32) -> Bytes():
  ((delta << 4n) .|. 6 : U32) <> number(n)

def converted_unsigned(width: U32) -> U32:
  match width:
    case 8: 11
    case 16: 12
    case 32: 13
    case 64: 14
    case _: 0

def converted_signed(width: U32) -> U32:
  match width:
    case 8: 15
    case _: 16

def converted_int(width: U32, signed: Bool) -> U32:
  match signed:
    case False{}: converted_unsigned(width)
    case True{}: converted_signed(width)

def annotation(kind: A.Physical) -> Bytes():
  match kind:
    case A.Utf8Type{}:
      # ConvertedType.UTF8 and LogicalType.STRING.
      join([i32_field(2, 0), [76, 28, 0, 0]])
    case A.Integer{32, True{}}: Nil{}
    case A.Integer{64, True{}}: Nil{}
    case A.Integer{+width, +signed}:
      # LogicalType.INTEGER contains a bitWidth byte and isSigned boolean.
      bool_field = Bool.pick(U32, signed, 17, 18)
      join([i32_field(2, converted_int(width, signed)), [76, 172, 19, width, bool_field, 0, 0]])
    case _: Nil{}

def leaf(+kind: A.Physical, name: Bytes()) -> Bytes():
  # SchemaElement with OPTIONAL repetition, a name and any type annotation.
  join([i32_field(1, type_id(kind)), i32_field(2, 1), [24], name, annotation(kind), [0]])

def column_chunk(kind: A.Physical, name: Bytes(), count: U32, +size: U32, offset: U32) -> Bytes():
  # ColumnChunk.file_offset (deprecated) and inline ColumnMetaData: type,
  # [PLAIN,RLE], path, UNCOMPRESSED, count, sizes and data-page offset.
  join([i64_field(2, 0), [28], i32_field(1, type_id(kind)), [25, 37, 0, 6, 25, 24], name,
        i32_field(1, 0), i64_field(1, count), i64_field(1, size), i64_field(1, size), i64_field(2, offset), [0, 0]])

type Parts is Data:
  Parts{schema: List<&2, Bytes()>, chunks: List<&2, Bytes()>, pages: List<&2, Bytes()>, end: U32}

def remaining(rows: Rows()) -> Result<&1, &1, Error(), Unit>:
  match rows:
    case Nil{}: Done{Unit{}}
    case Nil{} <> rest: remaining(rest)
    case _: Fail{(22, "Parquet row has too many cells")}

def within_limit(ok: Bool) -> Result<&1, &1, Error(), Unit>:
  match ok:
    case True{}: Done{Unit{}}
    case False{}: Fail{(75, "Parquet writer supports files smaller than 2 GiB")}

type Page is Data:
  Page{bytes: Bytes(), tails: Rows()}

def make_page(count: U32, cells: Slice) -> Page:
  Slice{level_list, values, tails} = cells
  +levels = level_bytes(level_list)
  Page{data_page(count, join([le32(A.length(U32, levels)), levels, values])), tails}

type ColState is Data:
  ColState{rows: Rows(), offset: U32, schema: List<&2, Bytes()>, chunks: List<&2, Bytes()>, pages: List<&2, Bytes()>}

def col_push(made: Page, +kind: A.Physical, +path: Bytes(), +count: U32, +offset: U32,
  schema: List<&2, Bytes()>, chunks: List<&2, Bytes()>, pages: List<&2, Bytes()>) -> Result<&1, &1, Error(), ColState>:
  Page{+page, tails} = made
  +size = A.length(U32, page)
  do Result<&1, &1, Error(), ColState>:
    within_limit(U32.is_le(size, (2147483647 - offset : U32)))
    return ColState{tails, (offset + size : U32), leaf(kind, path) <> schema, column_chunk(kind, path, count, size, offset) <> chunks, page <> pages}

def col_step(col: T.Column, st: ColState, +count: U32) -> Result<&1, &1, Error(), ColState>:
  T.Column{name, +sql_type} = col
  ColState{rows, offset, schema, chunks, pages} = st
  do Result<&1, &1, Error(), ColState>:
    +kind : A.Physical <- physical(A.kind(sql_type), sql_type)
    +raw : Bytes() <- UTF8.encode(name)
    path : Bytes() = join([varint(A.length(U32, raw)), raw])
    cells : Slice <- slice(rows, kind)
    col_push(make_page(count, cells), kind, path, count, offset, schema, chunks, pages)

def columns_go(cols: List<&2, T.Column>, +count: U32, state: Result<&1, &1, Error(), ColState>) -> Result<&1, &1, Error(), Parts>:
  match cols state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{ColState{rows, offset, schema, chunks, pages}}:
      do Result<&1, &1, Error(), Parts>:
        remaining(rows)
        return Parts{List.reverse(&2, Bytes(), schema), List.reverse(&2, Bytes(), chunks), List.reverse(&2, Bytes(), pages), offset}
    case col <> rest Done{st}:
      columns_go(rest, count, col_step(col, st, count))

def columns(cols: List<&2, T.Column>, rows: Rows(), count: U32, offset: U32) -> Result<&1, &1, Error(), Parts>:
  columns_go(cols, count, Done{ColState{rows, offset, Nil{}, Nil{}, Nil{}}})

def body(chunks: List<&2, Bytes()>, pages: List<&2, Bytes()>, end: U32, cols: U32, +rows: U32) -> List<&2, Bytes()> & Bytes():
  match rows:
    case 0: (Nil{}, [12])
    case _:
      group = join([[28, 25], structs(cols), join(chunks), [22], number((end - 4 : U32)), [22], number(rows), [0]])
      (pages, group)

def magic() -> Bytes():
  [80, 65, 82, 49]

def footer(schema: List<&2, Bytes()>, +cols: U32, rows: U32, end: U32, content: List<&2, Bytes()> & Bytes()) -> Result<&1, &1, Error(), Bytes()>:
  (pages, groups) = content
  # FileMetaData.schema starts with the root group, then one leaf per column.
  +foot = join([[21, 2, 25], structs((cols + 1 : U32)), [72, 6, 115, 99, 104, 101, 109, 97, 21], number(cols), [0], join(schema), [22], number(rows), [25], groups, [0]])
  +length = A.length(U32, foot)
  do Result<&1, &1, Error(), Bytes()>:
    within_limit(U32.is_le((length + 8 : U32), (2147483647 - end : U32)))
    return join(magic() <> List.append(&2, Bytes(), pages, [foot, le32(length), magic()]))

def assemble(parts: Parts, +cols: U32, +rows: U32) -> Result<&1, &1, Error(), Bytes()>:
  Parts{schema, chunks, pages, +end} = parts
  footer(schema, cols, rows, end, body(chunks, pages, end, cols, rows))

def encode(table: T.Table) -> Result<&1, &1, (U32 & String), List<&2, U32>>:
  match table:
    case T.Table{Nil{}, _}: Fail{(22, "Parquet requires at least one column")}
    case T.Table{+cols, +rows}:
      +count = A.length(List<&2, T.Cell>, rows)
      do Result<&1, &1, Error(), Bytes()>:
        within_limit(U32.is_lt(count, 2147483648))
        parts : Parts <- columns(cols, rows, count, 4)
        assemble(parts, A.length(T.Column, cols), count)
