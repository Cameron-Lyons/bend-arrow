import Base
import ../src/table.bend as T
import ../src/arrow_layout.bend as A
import ../src/file_bytes.bend as Files
import ../src/parquet_wire.bend as Wire
import ../src/parquet_read.bend as Reader
import ../src/parquet_write.bend as Writer
import ../src/parquet_hybrid.bend as Hybrid
import ../src/parquet_snappy.bend as Snappy
import ../src/parquet_gzip.bend as Gzip
import ../src/parquet_zstd.bend as Zstd

def expect(test: Bool, description: String) -> IO(Unit):
  match test:
    case True{}: IO.pure(Unit, Unit{})
    case False{}: IO.die(Unit, 1, description)

def failed(-A: Type, result: Result<&1, &1, (U32 & String), A>) -> Bool:
  match result:
    case Fail{_}: True{}
    case _: False{}

def same_bytes(xs: Files.Bytes, ys: Files.Bytes) -> Bool:
  match xs ys:
    case Nil{} Nil{}: True{}
    case x <> xt y <> yt: U32.is_eq(x, y) && same_bytes(xt, yt)
    case _ _: False{}

def signed_eq(c: T.Cell, hi: U32, lo: U32) -> Bool:
  match c:
    case T.Signed{h, l}: U32.is_eq(h, hi) && U32.is_eq(l, lo)
    case _: False{}

def utf8_eq(c: T.Cell, want: String) -> Bool:
  match c:
    case T.Utf8{s}: String.eq(s, want)
    case _: False{}

def is_null(c: T.Cell) -> Bool:
  match c:
    case T.Null{}: True{}
    case _: False{}

def bytes_eq(c: T.Cell, want: Files.Bytes) -> Bool:
  match c:
    case T.Bytes{bs}: same_bytes(bs, want)
    case _: False{}

# The fixtures were written by PyArrow with its default Snappy and dictionary
# encodings. The first column is required; all other columns are optional.
def expected_row(i: U32, c0: T.Cell, c1: T.Cell, c2: T.Cell, c3: T.Cell) -> Bool:
  match i:
    case 0: signed_eq(c0, 4294967295, 4294967294) && is_null(c1) && signed_eq(c2, 256, 1) && bytes_eq(c3, [0, 255])
    case 1: signed_eq(c0, 0, 1) && utf8_eq(c1, "xy") && signed_eq(c2, 4294967295, 4294967294) && bytes_eq(c3, Nil{})
    case 2: signed_eq(c0, 0, 2) && utf8_eq(c1, "Bénd") && signed_eq(c2, 0, 3) && is_null(c3)
    case 3: signed_eq(c0, 0, 3) && utf8_eq(c1, "𝄞") && is_null(c2) && bytes_eq(c3, [120])
    case 4: signed_eq(c0, 0, 4) && utf8_eq(c1, "") && signed_eq(c2, 4026531840, 2) && bytes_eq(c3, [121])
    case 5: signed_eq(c0, 0, 5) && is_null(c1) && is_null(c2) && bytes_eq(c3, [102, 111, 111])
    case _: False{}

def expected(i: U32, row: List<&2, T.Cell>) -> Bool:
  match row:
    case c0 <> c1 <> c2 <> c3 <> Nil{}: expected_row(i, c0, c1, c2, c3)
    case _: False{}

def check_cells(rows: List<&2, List<&2, T.Cell>>, +i: U32) -> Bool:
  match rows:
    case Nil{}: U32.is_eq(i, 6)
    case row <> rest: expected(i, row) && check_cells(rest, (i + 1 : U32))

def col_eq(c: T.Column, name: String, kind: String) -> Bool:
  T.Column{n, k} = c
  String.eq(n, name) && String.eq(k, kind)

def check_rows(table: T.Table) -> Bool:
  match table:
    case T.Table{c1 <> c2 <> c3 <> c4 <> Nil{}, rows}:
      col_eq(c1, "a", "INTEGER") && col_eq(c2, "β", "VARCHAR")
        && col_eq(c3, "C", "BIGINT") && col_eq(c4, "b", "BLOB")
        && check_cells(rows, 0)
    case _: False{}

def primitives(row: List<&2, T.Cell>, b: Bool) -> Bool:
  match row:
    case T.Signed{h1, l1} <> T.Unsigned{h2, l2} <> T.Signed{h3, l3} <> T.Unsigned{h4, l4} <> T.Unsigned{h5, l5} <> T.Unsigned{h6, l6} <> T.Float{x} <> T.Double{h7, l7} <> T.Boolean{actual} <> Nil{}:
      U32.is_eq(h1, 4294967295) && U32.is_eq(l1, 4294967168)
        && U32.is_eq(h2, 0) && U32.is_eq(l2, 255)
        && U32.is_eq(h3, 4294967295) && U32.is_eq(l3, 4294934528)
        && U32.is_eq(h4, 0) && U32.is_eq(l4, 65535)
        && U32.is_eq(h5, 0) && U32.is_eq(l5, 4294967295)
        && U32.is_eq(h6, 4294967295) && U32.is_eq(l6, 4294967295)
        && F32.is_eq(x, (0.0 - 1.25 : F32))
        && U32.is_eq(h7, 1086324800) && U32.is_eq(l7, 0)
        && Bool.not(Bool.xor(actual, b))
    case _: False{}

def all_nulls(cells: List<&2, T.Cell>, n: Nat) -> Bool:
  match cells n:
    case Nil{} 0n: True{}
    case T.Null{} <> t 1n+k: all_nulls(t, k)
    case _ _: False{}

def primitive_table(table: T.Table) -> Bool:
  match table:
    case T.Table{_, first <> mid <> last <> Nil{}}:
      primitives(first, True{}) && all_nulls(mid, 9n) && primitives(last, False{})
    case _: False{}

def empty_table(table: T.Table) -> Bool:
  match table:
    case T.Table{c1 <> c2 <> Nil{}, Nil{}}:
      col_eq(c1, "x", "INTEGER") && col_eq(c2, "s", "VARCHAR")
    case _: False{}

def legacy_row(row: List<&2, T.Cell>, name: String, has_score: Bool, score: U32) -> Bool:
  match row has_score:
    case T.Utf8{s} <> T.Signed{h, l} <> Nil{} True{}:
      String.eq(s, name) && U32.is_eq(h, 0) && U32.is_eq(l, score)
    case T.Utf8{s} <> T.Null{} <> Nil{} False{}:
      String.eq(s, name)
    case _ _: False{}

def legacy_rows(rows: List<&2, List<&2, T.Cell>>) -> Bool:
  match rows:
    case r1 <> r2 <> r3 <> r4 <> Nil{}:
      legacy_row(r1, "Ada", True{}, 12) && legacy_row(r2, "Lin", True{}, 7)
        && legacy_row(r3, "Ada", False{}, 0) && legacy_row(r4, "Eli", True{}, 3)
    case _: False{}

# Captured from the original DuckDB 1.5.6 round-trip example. Its optional
# score column stores four definition levels in a padded 256-value packed run.
def legacy_scores(table: T.Table) -> Bool:
  match table:
    case T.Table{c1 <> c2 <> Nil{}, rows}:
      col_eq(c1, "name", "VARCHAR") && col_eq(c2, "score", "INTEGER") && legacy_rows(rows)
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
    case T.Table{_, (T.Signed{h1, l1} <> T.Utf8{s1} <> Nil{}) <> (T.Null{} <> T.Utf8{s2} <> Nil{}) <> (T.Signed{h3, l3} <> T.Utf8{s3} <> Nil{}) <> Nil{}}:
      U32.is_eq(h1, 0) && U32.is_eq(l1, 17) && String.eq(s1, "apricot")
        && String.eq(s2, "plum")
        && U32.is_eq(h3, 4294967295) && U32.is_eq(l3, 4294967294) && String.eq(s3, "apricot")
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
    case T.Table{c1 <> Nil{}, rows}: col_eq(c1, "n", "INTEGER") && nullable_cells(bits, rows)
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

def thrift_flags_eq(xs: List<&2, Wire.Value>, want: List<&2, Bool>) -> Bool:
  match xs want:
    case Nil{} Nil{}: True{}
    case Wire.Flag{b} <> xt w <> wt: Bool.not(Bool.xor(b, w)) && thrift_flags_eq(xt, wt)
    case _ _: False{}

def thrift_bool_list_ok(r: Wire.R(Wire.Bytes & Wire.Value)) -> Bool:
  match r:
    case Done{Tuple{Nil{}, Wire.Struct{Wire.Field{id, Wire.Seq{xs}} <> Nil{}}}}:
      U32.is_eq(id, 1) && thrift_flags_eq(xs, [True{}, False{}, True{}, False{}])
    case _: False{}

def thrift_other_field(f: Wire.Field, want_id: U32) -> Bool:
  match f:
    case Wire.Field{id, Wire.Other{}}: U32.is_eq(id, want_id)
    case _: False{}

def thrift_map_uuid_ok(r: Wire.R(Wire.Bytes & Wire.Value)) -> Bool:
  match r:
    case Done{Tuple{Nil{}, Wire.Struct{Wire.Field{id4, Wire.Int{Wire.Small{v}}} <> f3 <> f2 <> f1 <> Nil{}}}}:
      U32.is_eq(id4, 4) && U32.is_eq(v, 42)
        && thrift_other_field(f3, 3) && thrift_other_field(f2, 2) && thrift_other_field(f1, 1)
    case _: False{}

def single_42_table(r: Files.Outcome(T.Table)) -> Bool:
  match r:
    case Done{T.Table{c1 <> Nil{}, (T.Signed{h, l} <> Nil{}) <> Nil{}}}:
      col_eq(c1, "n", "INTEGER") && U32.is_eq(h, 0) && U32.is_eq(l, 42)
    case _: False{}

def empty_n_table(r: Files.Outcome(T.Table)) -> Bool:
  match r:
    case Done{T.Table{c1 <> Nil{}, Nil{}}}: col_eq(c1, "n", "INTEGER")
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

def test_more_fixtures() -> IO(Unit):
  do IO<Unit>:
    raw : Files.Bytes <- IO.try(Files.Bytes, Files.read("tests/fixtures/primitive-types.parquet"))
    typed : T.Table <- IO.try(T.Table, IO.pure(Files.Outcome(T.Table), Reader.decode(raw)))
    expect(primitive_table(typed), "numeric widths, floating-point words or packed booleans changed")
    empty : Files.Bytes <- IO.try(Files.Bytes, Files.read("tests/fixtures/empty-snappy.parquet"))
    table : T.Table <- IO.try(T.Table, IO.pure(Files.Outcome(T.Table), Reader.decode(empty)))
    expect(empty_table(table), "empty dictionary-only chunks lost their schema")
    legacy : Files.Bytes <- IO.try(Files.Bytes, Files.read("tests/fixtures/duckdb-scores.parquet"))
    scores : T.Table <- IO.try(T.Table, IO.pure(Files.Outcome(T.Table), Reader.decode(legacy)))
    expect(legacy_scores(scores), "DuckDB padded definition levels changed scores or nulls")

def test_invalid_inputs(bytes: Files.Bytes) -> IO(Unit):
  do IO<Unit>:
    expect(failed(Files.Bytes, Hybrid.decode(1, 1, [5, 1])), "truncated padded run was accepted")
    expect(failed(Files.Bytes, Hybrid.decode(1, 1, [5, 1, 0, 2, 1])), "extra run after padded final run was accepted")
    expect(failed(T.Table, Reader.decode(damaged(bytes))), "invalid dictionary page header was accepted")
    expect(failed(T.Table, Reader.decode([80, 65, 82, 49, 255, 255, 255, 255, 80, 65, 82, 49])), "invalid footer length was accepted")
    expect(failed(Files.Bytes, Hybrid.decode(1, 1, [2, 2])), "out-of-range RLE value was accepted")
    expect(failed(Files.Bytes, Hybrid.decode(2, 7, [3, 1])), "truncated packed values were accepted")
    expect(failed(Files.Bytes, Snappy.decode(4, [4, 1, 0])), "invalid Snappy back-reference was accepted")

def repeat_bytes(n: Nat, +b: U32, acc: Files.Bytes) -> Files.Bytes:
  match n:
    case 0n: acc
    case 1n+k: repeat_bytes(k, b, b <> acc)

def codec_rt_ok(expected: Files.Bytes, r: Files.Outcome(Files.Bytes)) -> Bool:
  match r:
    case Done{actual}: same_bytes(expected, actual)
    case Fail{_}: False{}

def test_codec_units() -> IO(Unit):
  +sample = List.concat(&2, U32, [ascending(64n, 1), repeat_bytes(120n, 65, Nil{}), ascending(64n, 1)])
  +sn_enc = Snappy.encode(sample)
  +gz_enc = Gzip.encode(sample)
  +zs_enc = Zstd.encode(sample)
  +n = Writer.byte_count(sample, 0)
  do IO<Unit>:
    expect(codec_rt_ok(sample, Snappy.decode(n, sn_enc)), "Snappy encode/decode round-trip failed")
    expect(codec_rt_ok(Nil{}, Snappy.decode(0, Snappy.encode(Nil{}))), "Snappy empty round-trip failed")
    expect(codec_rt_ok(sample, Gzip.decode(n, gz_enc)), "GZIP encode/decode round-trip failed")
    expect(codec_rt_ok(Nil{}, Gzip.decode(0, Gzip.encode(Nil{}))), "GZIP empty round-trip failed")
    expect(failed(Files.Bytes, Gzip.decode(n, change_byte(gz_enc, 0, 0))), "GZIP bad magic was accepted")
    expect(failed(Files.Bytes, Gzip.decode(n, change_byte(gz_enc, (Writer.byte_count(gz_enc, 0) - 5 : U32), 0))), "GZIP bad CRC was accepted")
    expect(codec_rt_ok(sample, Zstd.decode(n, zs_enc)), "ZSTD encode/decode round-trip failed")
    expect(codec_rt_ok(Nil{}, Zstd.decode(0, Zstd.encode(Nil{}))), "ZSTD empty round-trip failed")
    expect(failed(Files.Bytes, Zstd.decode(n, change_byte(zs_enc, 0, 0))), "ZSTD bad magic was accepted")
    expect(failed(Files.Bytes, Zstd.decode(n, change_byte(zs_enc, (Writer.byte_count(zs_enc, 0) - 1 : U32), 255))), "ZSTD bad checksum was accepted")

def check_codec_r1(r: List<&2, T.Cell>) -> Bool:
  match r:
    case T.Signed{0, 1} <> T.Utf8{"alpha"} <> T.Boolean{True{}} <> Nil{}: True{}
    case _: False{}

def check_codec_r2(r: List<&2, T.Cell>) -> Bool:
  match r:
    case T.Signed{0, 2} <> T.Null{} <> T.Boolean{False{}} <> Nil{}: True{}
    case _: False{}

def check_codec_r3(r: List<&2, T.Cell>) -> Bool:
  match r:
    case T.Signed{0, 3} <> T.Utf8{"alpha"} <> T.Null{} <> Nil{}: True{}
    case _: False{}

def check_codec_rows(t: T.Table) -> Bool:
  match t:
    case T.Table{c1 <> c2 <> c3 <> Nil{}, r1 <> r2 <> r3 <> Nil{}}:
      col_eq(c1, "id", "INTEGER") && col_eq(c2, "label", "VARCHAR") && col_eq(c3, "flag", "BOOLEAN")
        && check_codec_r1(r1) && check_codec_r2(r2) && check_codec_r3(r3)
    case _: False{}

def check_codec_table(codec: Writer.Codec) -> IO(Unit):
  cols : List<&2, T.Column> = [T.Column{"id", "INTEGER"}, T.Column{"label", "VARCHAR"}, T.Column{"flag", "BOOLEAN"}]
  rows : T.Rows = [[T.Signed{0, 1}, T.Utf8{"alpha"}, T.Boolean{True{}}],
           [T.Signed{0, 2}, T.Null{}, T.Boolean{False{}}],
           [T.Signed{0, 3}, T.Utf8{"alpha"}, T.Null{}]]
  do IO<Unit>:
    raw : Files.Bytes <- IO.try(Files.Bytes, IO.pure(Files.Outcome(Files.Bytes), Writer.encode_with(T.Table{cols, rows}, codec)))
    got : T.Table <- IO.try(T.Table, IO.pure(Files.Outcome(T.Table), Reader.decode(raw)))
    expect(check_codec_rows(got), "Parquet compressed table round-trip changed rows")

type EqMode is Data:
  EqCell{a: T.Cell, b: T.Cell}
  EqList{}
  EqMap{}

def eq_go(+depth: Nat, xs: List<&2, T.Cell>, ys: List<&2, T.Cell>, ms1: List<&2, T.MapEntry>, ms2: List<&2, T.MapEntry>, mode: EqMode) -> Bool:
  match depth xs ys ms1 ms2 mode:
    case 0n _ _ _ _ _: False{}
    case 1n+ +d _ _ _ _ EqCell{a, b}:
      match a b:
        case T.Null{} T.Null{}: True{}
        case T.Boolean{x} T.Boolean{y}: Bool.not(Bool.xor(x, y))
        case T.Signed{ah, al} T.Signed{bh, bl}: U32.is_eq(ah, bh) && U32.is_eq(al, bl)
        case T.Unsigned{ah, al} T.Unsigned{bh, bl}: U32.is_eq(ah, bh) && U32.is_eq(al, bl)
        case T.Utf8{x} T.Utf8{y}: String.eq(x, y)
        case T.Bytes{x} T.Bytes{y}: same_bytes(x, y)
        case T.Date32{x} T.Date32{y}: U32.is_eq(x, y)
        case T.Timestamp{ah, al} T.Timestamp{bh, bl}: U32.is_eq(ah, bh) && U32.is_eq(al, bl)
        case T.Decimal128{a1, a2, a3, a4} T.Decimal128{b1, b2, b3, b4}:
          U32.is_eq(a1, b1) && U32.is_eq(a2, b2) && U32.is_eq(a3, b3) && U32.is_eq(a4, b4)
        case T.ListVal{l1} T.ListVal{l2}: eq_go(d, l1, l2, Nil{}, Nil{}, EqList{})
        case T.StructVal{l1} T.StructVal{l2}: eq_go(d, l1, l2, Nil{}, Nil{}, EqList{})
        case T.MapVal{e1} T.MapVal{e2}: eq_go(d, Nil{}, Nil{}, e1, e2, EqMap{})
        case _ _: False{}
    case 1n+ _ Nil{} Nil{} _ _ EqList{}: True{}
    case 1n+ +d x <> xt y <> yt m1 m2 EqList{}:
      eq_go(d, Nil{}, Nil{}, Nil{}, Nil{}, EqCell{x, y}) && eq_go(depth, xt, yt, m1, m2, EqList{})
    case 1n+ _ _ _ _ _ EqList{}: False{}
    case 1n+ _ _ _ Nil{} Nil{} EqMap{}: True{}
    case 1n+ +d l1 l2 Con{Tuple{k1, v1}, mt1} Con{Tuple{k2, v2}, mt2} EqMap{}:
      eq_go(d, Nil{}, Nil{}, Nil{}, Nil{}, EqCell{k1, k2})
        && eq_go(d, Nil{}, Nil{}, Nil{}, Nil{}, EqCell{v1, v2})
        && eq_go(depth, l1, l2, mt1, mt2, EqMap{})
    case 1n+ _ _ _ _ _ EqMap{}: False{}

def rows_eq(a: T.Rows, b: T.Rows) -> Bool:
  match a b:
    case Nil{} Nil{}: True{}
    case r1 <> t1 r2 <> t2: eq_go(32n, r1, r2, Nil{}, Nil{}, EqList{}) && rows_eq(t1, t2)
    case _ _: False{}

def cols_eq(a: List<&2, T.Column>, b: List<&2, T.Column>) -> Bool:
  match a b:
    case Nil{} Nil{}: True{}
    case T.Column{n1, t1} <> r1 T.Column{n2, t2} <> r2:
      String.eq(n1, n2) && String.eq(t1, t2) && cols_eq(r1, r2)
    case _ _: False{}

def tables_eq(a: T.Table, b: T.Table) -> Bool:
  T.Table{ca, ra} = a
  T.Table{cb, rb} = b
  cols_eq(ca, cb) && rows_eq(ra, rb)

def logical_nested_table() -> T.Table:
  st_ty : T.DataType = T.TStruct{[T.struct_field("k", T.TInt{32, True{}}, False{}), T.struct_field("v", T.TUtf8{}, True{})]}
  cols : List<&2, T.Column> = [
    T.column_of("d", T.TDate32{}),
    T.column_of("ts_ms", T.TTimestamp{T.Millisecond{}, Some{"UTC"}}),
    T.column_of("ts_ns", T.TTimestamp{T.Nanosecond{}, None{}}),
    T.column_of("dec", T.TDecimal128{10, 2}),
    T.column_of("lst", T.TList{T.TInt{32, True{}}, True{}}),
    T.column_of("st", st_ty),
    T.column_of("mp", T.TMap{T.TUtf8{}, T.TInt{32, True{}}, True{}})
  ]
  r0 : List<&2, T.Cell> = [
    T.Date32{20427}, T.Timestamp{0, 1000}, T.Timestamp{0, 5000000},
    T.Decimal128{0, 0, 0, 12345},
    T.ListVal{[T.Signed{0, 1}, T.Null{}, T.Signed{0, 3}]},
    T.StructVal{[T.Signed{0, 7}, T.Utf8{"ok"}]},
    T.MapVal{[(T.Utf8{"a"}, T.Signed{0, 10}), (T.Utf8{"b"}, T.Null{})]}
  ]
  r1 : List<&2, T.Cell> = [
    T.Date32{4294967295}, T.Null{}, T.Timestamp{4294967295, 4294967295},
    T.Decimal128{4294967295, 4294967295, 4294967295, 4294967295},
    T.ListVal{Nil{}},
    T.Null{},
    T.MapVal{Nil{}}
  ]
  r2 : List<&2, T.Cell> = [
    T.Null{}, T.Timestamp{0, 0}, T.Null{}, T.Null{}, T.Null{},
    T.StructVal{[T.Signed{0, 9}, T.Null{}]},
    T.Null{}
  ]
  T.Table{cols, [r0, r1, r2]}

def test_logical_nested() -> IO(Unit):
  +tbl = logical_nested_table()
  bad_empty_struct : T.Table = T.Table{[T.column_of("e", T.TStruct{Nil{}})], [[T.StructVal{Nil{}}]]}
  bad_null_req : T.Table = T.Table{[T.column_of("l", T.TList{T.TInt{32, True{}}, False{}})], [[T.ListVal{[T.Null{}]}]]}
  do IO<Unit>:
    raw_u : Files.Bytes <- IO.try(Files.Bytes, IO.pure(Files.Outcome(Files.Bytes), Writer.encode_with(tbl, Writer.Uncompressed{})))
    got_u : T.Table <- IO.try(T.Table, IO.pure(Files.Outcome(T.Table), Reader.decode(raw_u)))
    expect(tables_eq(tbl, got_u), "Parquet logical/nested Uncompressed round-trip failed")
    raw_gz : Files.Bytes <- IO.try(Files.Bytes, IO.pure(Files.Outcome(Files.Bytes), Writer.encode_with(tbl, Writer.Gzip{})))
    got_gz : T.Table <- IO.try(T.Table, IO.pure(Files.Outcome(T.Table), Reader.decode(raw_gz)))
    expect(tables_eq(tbl, got_gz), "Parquet logical/nested GZIP round-trip failed")
    raw_zs : Files.Bytes <- IO.try(Files.Bytes, IO.pure(Files.Outcome(Files.Bytes), Writer.encode_with(tbl, Writer.Zstd{})))
    got_zs : T.Table <- IO.try(T.Table, IO.pure(Files.Outcome(T.Table), Reader.decode(raw_zs)))
    expect(tables_eq(tbl, got_zs), "Parquet logical/nested ZSTD round-trip failed")
    expect(failed(Files.Bytes, Writer.encode(bad_empty_struct)), "empty Parquet STRUCT was accepted")
    expect(failed(Files.Bytes, Writer.encode(bad_null_req)), "null in non-nullable Parquet LIST was accepted")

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
    test_more_fixtures()
    test_invalid_inputs(bytes)
    test_codec_units()
    check_codec_table(Writer.Uncompressed{})
    check_codec_table(Writer.Snappy{})
    check_codec_table(Writer.Gzip{})
    check_codec_table(Writer.Zstd{})
    test_logical_nested()
    IO.print("Parquet interoperability passed")
