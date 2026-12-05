import Base
import ../src/table.bend as T
import ../src/arrow_layout.bend as A
import ../src/file_bytes.bend as Files
import ../src/parquet_wire.bend as Wire
import ../src/parquet_read.bend as Reader
import ../src/parquet_write.bend as Writer
import ../src/parquet_hybrid.bend as Hybrid
import ../src/parquet_snappy.bend as Snappy

def expect(test: Bool, description: String) -> IO(Unit):
  match test:
    case True{}: IO.pure(Unit, Unit{})
    case False{}: IO.die(Unit, 1, description)

def failed(-A: Type, result: Result<&1, &1, (U32 & String), A>) -> Bool:
  match result:
    case Fail{_}: True{}
    case _: False{}

# The fixtures were written by PyArrow with its default Snappy and dictionary
# encodings. The first column is required; all other columns are optional.
def expected(i: U32, row: List<&2, T.Cell>) -> Bool:
  match i row:
    case 0 T.Signed{4294967295, 4294967294} <> T.Null{} <> T.Signed{256, 1} <> T.Bytes{0 <> 255 <> Nil{}} <> Nil{}: True{}
    case 1 T.Signed{0, 1} <> T.Utf8{"xy"} <> T.Signed{4294967295, 4294967294} <> T.Bytes{Nil{}} <> Nil{}: True{}
    case 2 T.Signed{0, 2} <> T.Utf8{"Bénd"} <> T.Signed{0, 3} <> T.Null{} <> Nil{}: True{}
    case 3 T.Signed{0, 3} <> T.Utf8{"𝄞"} <> T.Null{} <> T.Bytes{120 <> Nil{}} <> Nil{}: True{}
    case 4 T.Signed{0, 4} <> T.Utf8{""} <> T.Signed{4026531840, 2} <> T.Bytes{121 <> Nil{}} <> Nil{}: True{}
    case 5 T.Signed{0, 5} <> T.Null{} <> T.Null{} <> T.Bytes{102 <> 111 <> 111 <> Nil{}} <> Nil{}: True{}
    case _ _: False{}

def check_cells(rows: List<&2, List<&2, T.Cell>>, +i: U32) -> Bool:
  match rows:
    case Nil{}: U32.is_eq(i, 6)
    case row <> rest: expected(i, row) && check_cells(rest, (i + 1 : U32))

def check_rows(table: T.Table) -> Bool:
  match table:
    case T.Table{T.Column{"a", "INTEGER"} <> T.Column{"β", "VARCHAR"} <> T.Column{"C", "BIGINT"} <> T.Column{"b", "BLOB"} <> Nil{}, rows}:
      check_cells(rows, 0)
    case _: False{}

def primitives(row: List<&2, T.Cell>, b: Bool) -> Bool:
  match row:
    case T.Signed{4294967295, 4294967168} <> T.Unsigned{0, 255} <> T.Signed{4294967295, 4294934528} <> T.Unsigned{0, 65535} <> T.Unsigned{0, 4294967295} <> T.Unsigned{4294967295, 4294967295} <> T.Float{x} <> T.Double{1086324800, 0} <> T.Boolean{actual} <> Nil{}:
      F32.is_eq(x, (0.0 - 1.25 : F32)) && Bool.not(Bool.xor(actual, b))
    case _: False{}

def primitive_table(table: T.Table) -> Bool:
  match table:
    case T.Table{_, first <> (T.Null{} <> T.Null{} <> T.Null{} <> T.Null{} <> T.Null{} <> T.Null{} <> T.Null{} <> T.Null{} <> T.Null{} <> Nil{}) <> last <> Nil{}}:
      primitives(first, True{}) && primitives(last, False{})
    case _: False{}

def empty_table(table: T.Table) -> Bool:
  match table:
    case T.Table{T.Column{"x", "INTEGER"} <> T.Column{"s", "VARCHAR"} <> Nil{}, Nil{}}: True{}
    case _: False{}

def legacy_rows(rows: List<&2, List<&2, T.Cell>>) -> Bool:
  match rows:
    case (T.Utf8{"Ada"} <> T.Signed{0, 12} <> Nil{}) <> (T.Utf8{"Lin"} <> T.Signed{0, 7} <> Nil{}) <> (T.Utf8{"Ada"} <> T.Null{} <> Nil{}) <> (T.Utf8{"Eli"} <> T.Signed{0, 3} <> Nil{}) <> Nil{}: True{}
    case _: False{}

# Captured from the original DuckDB 1.5.6 round-trip example. Its optional
# score column stores four definition levels in a padded 256-value packed run.
def legacy_scores(table: T.Table) -> Bool:
  match table:
    case T.Table{T.Column{"name", "VARCHAR"} <> T.Column{"score", "INTEGER"} <> Nil{}, rows}:
      legacy_rows(rows)
    case _: False{}

# PyArrow 26.0.1, data_page_version=2.0, Snappy, three row groups of 12 and four rows per page.
# The plain string values compress. The short required, dictionary ID and RLE
# boolean pages are explicitly stored uncompressed in the same Snappy file.
def v2_row(i: U32, row: List<&2, T.Cell>) -> Bool:
  match i row:
    case 0 T.Null{} <> T.Null{} <> T.Null{} <> Nil{}: True{}
    case 2 T.Utf8{name} <> T.Boolean{False{}} <> T.Null{} <> Nil{}: String.eq(name, "blue")
    case n T.Utf8{name} <> T.Boolean{True{}} <> T.Utf8{plain} <> Nil{}:
      Bool.not(U32.is_even(n)) && String.eq(name, "green") && String.eq(plain, "abcdefghijklmnopqrstuvwxyz")
    case _ _: False{}

def v2_rows(rows: T.Rows, +i: U32) -> Bool:
  match rows:
    case Nil{}: U32.is_eq(i, 36)
    case (T.Signed{0, id} <> row) <> rest:
      U32.is_eq(id, i) && v2_row((i % 4 : U32), row) && v2_rows(rest, (i + 1 : U32))
    case _: False{}

def v2_table(table: T.Table) -> Bool:
  T.Table{_, rows} = table
  v2_rows(rows, 0)

def change_byte(bs: Files.Bytes, pos: U32, value: U32) -> Files.Bytes:
  match bs pos:
    case _ <> rest 0: value <> rest
    case h <> rest i: h <> change_byte(rest, (i - 1 : U32), value)
    case Nil{} _: Nil{}

def damaged(bytes: List<&2, U32>) -> List<&2, U32>:
  match bytes:
    case a <> b <> c <> d <> _ <> tail: a <> b <> c <> d <> 255 <> tail
    case _: Nil{}

def test_v2() -> IO(Unit):
  do IO<Unit>:
    +v2 : Files.Bytes <- IO.try(Files.Bytes, Files.read("tests/fixtures/data-page-v2.parquet"))
    table : T.Table <- IO.try(T.Table, IO.pure(Files.Outcome(T.Table), Reader.decode(v2)))
    expect(v2_table(table), "Data Page V2 levels, compression, encoding, or row-group order changed")
    # In the first (required) column page, offsets 14, 16 and 22 carry the
    # zigzag-encoded num_nulls, num_rows and repetition_levels_byte_length.
    expect(failed(T.Table, Reader.decode(change_byte(v2, 14, 2))), "an inconsistent V2 null count was accepted")
    expect(failed(T.Table, Reader.decode(change_byte(v2, 16, 2))), "an inconsistent V2 row count was accepted")
    expect(failed(T.Table, Reader.decode(change_byte(v2, 22, 2))), "flat V2 repetition levels were accepted")

def checksum_error(result: Files.Outcome(T.Table)) -> Bool:
  match result:
    case Fail{(22, message)}: String.eq(message, "Parquet: page checksum mismatch")
    case _: False{}

def checksum_rows(table: T.Table) -> Bool:
  match table:
    case T.Table{_, (T.Signed{0, 17} <> T.Utf8{"apricot"} <> Nil{}) <> (T.Null{} <> T.Utf8{"plum"} <> Nil{}) <> (T.Signed{4294967295, 4294967294} <> T.Utf8{"apricot"} <> Nil{}) <> Nil{}}: True{}
    case _: False{}

# PyArrow 26.0.1, Snappy, V2, write_page_checksum=True. Each mutation
# changes a value without changing its encoded size or the number of rows.
def test_checksums() -> IO(Unit):
  do IO<Unit>:
    +raw : Files.Bytes <- IO.try(Files.Bytes, Files.read("tests/fixtures/page-checksums.parquet"))
    t : T.Table <- IO.try(T.Table, IO.pure(Files.Outcome(T.Table), Reader.decode(raw)))
    expect(checksum_rows(t), "checksummed pages changed values")
    expect(checksum_error(Reader.decode(change_byte(raw, 36, 18))), "corrupt PLAIN value passed its checksum")
    expect(checksum_error(Reader.decode(change_byte(raw, 70, 65))), "corrupt Snappy dictionary passed its checksum")
    expect(checksum_error(Reader.decode(change_byte(raw, 119, 3))), "corrupt dictionary IDs passed their checksum")

def ascending(n: Nat, +first: U32) -> Files.Bytes:
  match n:
    case 0n: Nil{}
    case 1n+p: first <> ascending(p, U32.inc(first))

def same_bytes(xs: Files.Bytes, ys: Files.Bytes) -> Bool:
  match xs ys:
    case Nil{} Nil{}: True{}
    case x <> xt y <> yt: U32.is_eq(x, y) && same_bytes(xt, yt)
    case _ _: False{}

def decoded_levels(expected: Files.Bytes, result: Files.Outcome(Files.Bytes)) -> Bool:
  match result:
    case Done{actual}: same_bytes(expected, actual)
    case Fail{_}: False{}

def level_roundtrip(+bits: Files.Bytes) -> Bool:
  decoded_levels(bits, Hybrid.decode(Writer.byte_count(bits, 0), 1, Writer.level_bytes(bits)))

def level_pattern(n: Nat, +word: U32) -> Files.Bytes:
  match n:
    case 0n: Nil{}
    case 1n+p: (word .&. 1 : U32) <> level_pattern(p, (word >> 1n : U32))

def level_tails(+bits: Files.Bytes) -> Bool:
  match bits:
    case Nil{}: level_roundtrip(Nil{})
    case _ <> tail: level_roundtrip(bits) && level_tails(tail)

def level_variants(n: Nat) -> Bool:
  match n:
    case 0n: True{}
    case 1n+ +p:
      +bits = level_pattern(8n, U32.from_nat(p))
      # Mixed and uniform blocks in both directions, followed by a short tail.
      combined = List.concat(&2, U32, [List.replicate(U32, 16n, 1), bits, bits, List.replicate(U32, 8n, 0), [1, 0, 1]])
      level_tails(bits) && level_roundtrip(combined) && level_variants(p)

def alternating(n: Nat, +bit: U32) -> Files.Bytes:
  match n:
    case 0n: Nil{}
    case 1n+p: bit <> alternating(p, (1 - bit : U32))

def nullable_rows(bits: Files.Bytes) -> T.Rows:
  match bits:
    case Nil{}: Nil{}
    case h <> t: [Bool.pick(T.Cell, U32.is_zero(h), T.Null{}, T.Signed{0, 17})] <> nullable_rows(t)

def nullable_cells(bits: Files.Bytes, rows: T.Rows) -> Bool:
  match bits rows:
    case Nil{} Nil{}: True{}
    case Con{0, t} Con{Con{T.Null{}, Nil{}}, rest}: nullable_cells(t, rest)
    case Con{1, t} Con{Con{T.Signed{0, 17}, Nil{}}, rest}: nullable_cells(t, rest)
    case _ _: False{}

def nullable_table(bits: Files.Bytes, table: T.Table) -> Bool:
  match table:
    case T.Table{T.Column{"n", "INTEGER"} <> Nil{}, rows}: nullable_cells(bits, rows)
    case _: False{}

def test_levels() -> IO(Unit):
  +mixed = alternating(256n, 0)
  +bits = List.concat(&2, U32, [List.replicate(U32, 80n, 1), mixed, List.replicate(U32, 16n, 0), [1, 0, 1]])
  do IO<Unit>:
    expect(level_variants(256n), "hybrid definition levels changed null positions at a run or padding boundary")
    expect(U32.is_eq(Writer.byte_count(Writer.level_bytes(mixed), 0), 33), "alternating nulls are not bit packed")
    expect(U32.is_eq(Writer.byte_count(Writer.level_bytes(List.replicate(U32, 256n, 1)), 0), 3), "uniform definition levels lost RLE compression")
    bytes : Files.Bytes <- IO.try(Files.Bytes, IO.pure(Files.Outcome(Files.Bytes), Writer.encode(T.Table{[T.Column{"n", "INTEGER"}], nullable_rows(bits)})))
    table : T.Table <- IO.try(T.Table, IO.pure(Files.Outcome(T.Table), Reader.decode(bytes)))
    expect(nullable_table(bits, table), "Parquet hybrid validity round trip changed rows")

def test_snappy() -> IO(Unit):
  # A 128-byte literal, two long-distance copies spanning checkpoints, and
  # two overlapping copies. The commands use all three Snappy offset widths.
  +prefix = ascending(128n, 0)
  input = List.concat(&2, U32, [[137, 2, 240, 127], prefix, [246, 128, 0, 255, 128, 0, 0, 0, 13, 2, 1, 1]])
  expected = List.concat(&2, U32, [prefix, ascending(126n, 0), [124, 125, 124, 125, 124, 125, 124, 124, 124, 124, 124]])
  do IO<Unit>:
    output : Files.Bytes <- IO.try(Files.Bytes, IO.pure(Files.Outcome(Files.Bytes), Snappy.decode(265, input)))
    expect(same_bytes(output, expected), "Snappy copy changed bytes across checkpoints or overlaps")

def thrift_bool_list_ok(r: Wire.R(Wire.Bytes & Wire.Value)) -> Bool:
  match r:
    case Done{Tuple{Nil{}, Wire.Struct{Wire.Field{1, Wire.Seq{Wire.Flag{True{}} <> Wire.Flag{False{}} <> Wire.Flag{True{}} <> Wire.Flag{False{}} <> Nil{}}} <> Nil{}}}}: True{}
    case _: False{}

def thrift_map_uuid_ok(r: Wire.R(Wire.Bytes & Wire.Value)) -> Bool:
  match r:
    case Done{Tuple{Nil{}, Wire.Struct{Wire.Field{4, Wire.Int{Wire.Small{42}}} <> Wire.Field{3, Wire.Other{}} <> Wire.Field{2, Wire.Other{}} <> Wire.Field{1, Wire.Other{}} <> Nil{}}}}: True{}
    case _: False{}

def single_42_table(r: Files.Outcome(T.Table)) -> Bool:
  match r:
    case Done{T.Table{T.Column{"n", "INTEGER"} <> Nil{}, (T.Signed{0, 42} <> Nil{}) <> Nil{}}}: True{}
    case _: False{}

def empty_n_table(r: Files.Outcome(T.Table)) -> Bool:
  match r:
    case Done{T.Table{T.Column{"n", "INTEGER"} <> Nil{}, Nil{}}}: True{}
    case _: False{}

def encrypted_error(r: Files.Outcome(T.Table)) -> Bool:
  match r:
    case Fail{(22, msg)}: String.eq(msg, "Parquet: encrypted Parquet files are unsupported")
    case _: False{}

def test_thrift_and_metadata_edges() -> IO(Unit):
  # Thrift Compact list<bool> uses 1=true and 0=false; byte 2 is invalid in a list.
  bool_list : Files.Bytes = [25, 66, 1, 0, 1, 0, 0]
  bad_bool_list : Files.Bytes = [25, 18, 2, 0]
  # Field 1: empty MAP; field 2: MAP<i32,bool> of 2 entries; field 3: UUID (16 bytes); field 4: i32(42).
  map_and_uuid = List.concat(&2, U32, [[27, 0, 27, 2, 82, 2, 0, 4, 1, 29], ascending(16n, 0), [21, 84, 0]])
  # Valid Parquet file whose ColumnMetaData explicitly sets dictionary_page_offset = 0.
  +page_bytes = Writer.data_page(1, Writer.join([Writer.le32(2), [2, 1], Writer.le32(42)]))
  +chunk_size = Writer.byte_count(page_bytes, 0)
  chunk = Writer.join([Writer.i64_field(2, 0), [28], Writer.i32_field(1, 1), [25, 37, 0, 6, 25, 24, 1, 110],
    Writer.i32_field(1, 0), Writer.i64_field(1, 1), Writer.i64_field(1, chunk_size), Writer.i64_field(1, chunk_size),
    Writer.i64_field(2, 4), Writer.i64_field(2, 0), [0, 0]])
  group = Writer.join([[28, 25], Writer.structs(1), chunk, [22], Writer.number(chunk_size), [22, 2, 0]])
  +dict_zero_foot = Writer.join([[21, 2, 25], Writer.structs(2), [72, 6, 115, 99, 104, 101, 109, 97, 21, 2, 0],
    Writer.leaf(A.Integer{32, True{}}, [1, 110]), [22, 2, 25], group, [0]])
  dict_zero_pq = Writer.join([Writer.magic(), page_bytes, dict_zero_foot, Writer.le32(Writer.byte_count(dict_zero_foot, 0)), Writer.magic()])
  # Zero-row-group Parquet file with and without FileMetaData.encryption_algorithm (field 8).
  +plain_zero_foot = Writer.join([[21, 2, 25], Writer.structs(2), [72, 6, 115, 99, 104, 101, 109, 97, 21, 2, 0],
    Writer.leaf(A.Integer{32, True{}}, [1, 110]), [22, 0, 25, 12, 0]])
  plain_zero_pq = Writer.join([Writer.magic(), plain_zero_foot, Writer.le32(Writer.byte_count(plain_zero_foot, 0)), Writer.magic()])
  +enc_zero_foot = Writer.join([[21, 2, 25], Writer.structs(2), [72, 6, 115, 99, 104, 101, 109, 97, 21, 2, 0],
    Writer.leaf(A.Integer{32, True{}}, [1, 110]), [22, 0, 25, 12, 76, 0, 0]])
  enc_zero_pq = Writer.join([Writer.magic(), enc_zero_foot, Writer.le32(Writer.byte_count(enc_zero_foot, 0)), Writer.magic()])
  do IO<Unit>:
    expect(thrift_bool_list_ok(Wire.fields(64, 0, Nil{}, bool_list)), "Thrift Compact list<bool> did not decode 1/0 as True/False")
    expect(failed(Wire.Bytes & Wire.Value, Wire.fields(64, 0, Nil{}, bad_bool_list)), "Thrift Compact list<bool> accepted invalid boolean byte 2")
    expect(thrift_map_uuid_ok(Wire.fields(64, 0, Nil{}, map_and_uuid)), "Thrift Compact MAP/UUID skipping failed")
    expect(single_42_table(Reader.decode(dict_zero_pq)), "Parquet dictionary_page_offset == 0 was not treated as absent")
    expect(empty_n_table(Reader.decode(plain_zero_pq)), "zero-row-group plain Parquet failed")
    expect(encrypted_error(Reader.decode(enc_zero_pq)), "encrypted zero-row-group Parquet was accepted")

def main() -> IO(Unit):
  do IO<Unit>:
    +bytes : Files.Bytes <- IO.try(Files.Bytes, Files.read("tests/fixtures/flat-snappy.parquet"))
    table : T.Table <- IO.try(T.Table, IO.pure(Files.Outcome(T.Table), Reader.decode(bytes)))
    expect(check_rows(table), "Snappy dictionary values, validity, or row-group order changed")
    test_v2()
    test_checksums()
    test_snappy()
    test_levels()
    test_thrift_and_metadata_edges()
    raw : Files.Bytes <- IO.try(Files.Bytes, Files.read("tests/fixtures/primitive-types.parquet"))
    typed : T.Table <- IO.try(T.Table, IO.pure(Files.Outcome(T.Table), Reader.decode(raw)))
    expect(primitive_table(typed), "numeric widths, floating-point words or packed booleans changed")
    empty : Files.Bytes <- IO.try(Files.Bytes, Files.read("tests/fixtures/empty-snappy.parquet"))
    table : T.Table <- IO.try(T.Table, IO.pure(Files.Outcome(T.Table), Reader.decode(empty)))
    expect(empty_table(table), "empty dictionary-only chunks lost their schema")
    legacy : Files.Bytes <- IO.try(Files.Bytes, Files.read("tests/fixtures/duckdb-scores.parquet"))
    scores : T.Table <- IO.try(T.Table, IO.pure(Files.Outcome(T.Table), Reader.decode(legacy)))
    expect(legacy_scores(scores), "DuckDB padded definition levels changed scores or nulls")
    expect(failed(Files.Bytes, Hybrid.decode(1, 1, [5, 1])), "truncated padded run was accepted")
    expect(failed(Files.Bytes, Hybrid.decode(1, 1, [5, 1, 0, 2, 1])), "extra run after padded final run was accepted")
    expect(failed(T.Table, Reader.decode(damaged(bytes))), "invalid dictionary page header was accepted")
    expect(failed(T.Table, Reader.decode([80, 65, 82, 49, 255, 255, 255, 255, 80, 65, 82, 49])), "invalid footer length was accepted")
    expect(failed(Files.Bytes, Hybrid.decode(1, 1, [2, 2])), "out-of-range RLE value was accepted")
    expect(failed(Files.Bytes, Hybrid.decode(2, 7, [3, 1])), "truncated packed values were accepted")
    expect(failed(Files.Bytes, Snappy.decode(4, [4, 1, 0])), "invalid Snappy back-reference was accepted")
    IO.print("Parquet interoperability passed")
