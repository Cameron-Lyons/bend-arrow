import Base
import ../src/table.bend as T
import ../src/file_bytes.bend as FileBytes
import ../src/utf8.bend as UTF8
import ../src/arrow_layout.bend as Layout
import ../src/ipc_flatbuffer.bend as F
import ../src/ipc_array.bend as ArrayData
import ../src/ipc_read.bend as Reader
import ../src/ipc_write.bend as Writer
import ../src/parquet_write.bend as ParquetWriter
import ../src/parquet_read.bend as ParquetReader

# The fixture was made by PyArrow 26.0.1 using ipc.new_stream and write_batch.
# The source batch contains lower bounds, upper bounds and nulls. PyArrow
# wrote that batch, a zero-row slice, and a slice containing the last two rows.
def expected() -> T.Table:
  names : List<&2, T.Column> = [T.Column{"bool", "BOOLEAN"}, T.Column{"int8", "TINYINT"}, T.Column{"int16", "SMALLINT"},
           T.Column{"int32", "INTEGER"}, T.Column{"int64", "BIGINT"}, T.Column{"uint8", "UTINYINT"},
           T.Column{"uint16", "USMALLINT"}, T.Column{"uint32", "UINTEGER"}, T.Column{"uint64", "UBIGINT"},
           T.Column{"float", "FLOAT"}, T.Column{"double", "DOUBLE"}, T.Column{"string", "VARCHAR"}, T.Column{"binary", "BLOB"}]
  lower : List<&2, T.Cell> = [T.Boolean{True{}}, T.Signed{4294967295, 4294967168}, T.Signed{4294967295, 4294934528},
           T.Signed{4294967295, 2147483648}, T.Signed{2147483648, 0}, T.Unsigned{0, 0}, T.Unsigned{0, 0},
           T.Unsigned{0, 0}, T.Unsigned{0, 0}, T.Float{1.25}, T.Double{1072955392, 0}, T.Utf8{"☃🙃"}, T.Bytes{[0,255]}]
  +upper : List<&2, T.Cell> = [T.Boolean{False{}}, T.Signed{0, 127}, T.Signed{0, 32767}, T.Signed{0, 2147483647},
            T.Signed{2147483647, 4294967295}, T.Unsigned{0, 255}, T.Unsigned{0, 65535},
            T.Unsigned{0, 4294967295}, T.Unsigned{4294967295, 4294967295}, T.Float{(0.0 - 0.375 : F32)},
            T.Double{3218604032, 0}, T.Utf8{""}, T.Bytes{Nil{}}]
  +nulls = List.replicate(T.Cell, 13n, T.Null{})
  T.Table{names, [lower, upper, nulls, upper, nulls]}

def equal_bytes(a: F.Bytes, b: F.Bytes) -> Bool:
  match a b:
    case Nil{} Nil{}: True{}
    case h <> t x <> u: U32.is_eq(h, x) && equal_bytes(t, u)
    case _ _: False{}

def rejected(r: F.R(T.Table)) -> F.R(Unit):
  match r:
    case Fail{_}: Done{Unit{}}
    case Done{_}: Fail{(1, "expected malformed Arrow IPC input to fail")}

def check_normalized(encoded: F.Bytes, expected: F.Bytes) -> F.R(Unit):
  do F.R<Unit>:
    reread : T.Table <- Reader.decode(encoded)
    again : F.Bytes <- Writer.encode(reread)
    F.check(equal_bytes(expected, again), "Bend IPC stream failed to round-trip")

def check_parquet(table: T.Table, expected: F.Bytes) -> F.R(Unit):
  do F.R<Unit>:
    parquet : F.Bytes <- ParquetWriter.encode(table)
    restored : T.Table <- ParquetReader.decode(parquet)
    normalized : F.Bytes <- Writer.encode(restored)
    F.check(equal_bytes(expected, normalized), "Parquet changed the scalar schema or values")

def check_stream(external: F.Bytes) -> F.R(Unit):
  do F.R<Unit>:
    +table : T.Table <- Reader.decode(external)
    +wanted : F.Bytes <- Writer.encode(expected())
    +actual : F.Bytes <- Writer.encode(table)
    F.check(equal_bytes(wanted, actual), "PyArrow fixture differs from expected schema or values")
    check_normalized(actual, wanted)
    check_parquet(table, wanted)

# PyArrow wrote two dictionaries, appended "green" with a delta, then
# replaced both dictionaries. The score dictionary itself contains a null.
def check_dictionaries(external: F.Bytes) -> F.R(Unit):
  cols : List<&2, T.Column> = [T.Column{"label", "VARCHAR"}, T.Column{"score", "INTEGER"}]
  rows : T.Rows = [[T.Utf8{"blue"}, T.Null{}], [T.Null{}, T.Signed{0, 40}], [T.Utf8{"red"}, T.Signed{0, 40}],
    [T.Utf8{"green"}, T.Signed{0, 40}], [T.Utf8{"blue"}, T.Null{}], [T.Utf8{"new"}, T.Signed{0, 7}]]
  do F.R<Unit>:
    t : T.Table <- Reader.decode(external)
    actual : F.Bytes <- Writer.encode(t)
    expected : F.Bytes <- Writer.encode(T.Table{cols, rows})
    F.check(equal_bytes(actual, expected), "PyArrow dictionary values differ")

def index_record(row: List<&2, T.Cell>) -> F.R(F.Bytes):
  cols : List<&2, T.Column> = [T.Column{"label", "TINYINT"}, T.Column{"score", "USMALLINT"}]
  do F.R<F.Bytes>:
    batch : Writer.Batch <- Writer.columns(cols, [row])
    Writer.record(batch, 1)

def null_dictionary_row(table: T.Table) -> Bool:
  match table:
    case T.Table{_, (T.Null{} <> T.Null{} <> Nil{}) <> Nil{}}: True{}
    case _: False{}

def check_keys(+external: F.Bytes) -> F.R(Unit):
  do F.R<Unit>:
    # A stream may carry an entirely null record before the dictionaries.
    header : F.Bytes <- F.drop(external, 4)
    size : U32 <- F.u32(header)
    schema : F.Span <- F.split(external, (8 + size : U32))
    +initial : F.Bytes = F.head(schema)
    nulls : F.Bytes <- index_record([T.Null{}, T.Null{}])
    t : T.Table <- Reader.decode(List.append(&2, U32, initial, nulls))
    F.check(null_dictionary_row(t), "lost null indices preceding their dictionaries")
    used : F.Bytes <- index_record([T.Signed{0, 0}, T.Null{}])
    rejected(Reader.decode(List.append(&2, U32, initial, used)))
    # Add a batch after the fixture's replacements, before its EOS marker.
    backwards : F.Bytes <- F.drop(List.reverse(&2, U32, external), 8)
    +prior : F.Bytes = List.reverse(&2, U32, backwards)
    negative : F.Bytes <- index_record([T.Signed{4294967295, 4294967295}, T.Null{}])
    rejected(Reader.decode(List.append(&2, U32, prior, negative)))
    past_end : F.Bytes <- index_record([T.Null{}, T.Unsigned{0, 1}])
    rejected(Reader.decode(List.append(&2, U32, prior, past_end)))

def empty_rows(t: T.Table) -> Bool:
  match t:
    case T.Table{Nil{}, Nil{} <> Nil{} <> Nil{}}: True{}
    case _: False{}

def check_zero_columns() -> F.R(Unit):
  do F.R<Unit>:
    bytes : F.Bytes <- Writer.encode(T.Table{Nil{}, [Nil{}, Nil{}]})
    result : T.Table <- Reader.decode(bytes)
    F.check(empty_rows(result), "zero-column record batch lost rows")

def null_payload(cells: ArrayData.Cells) -> F.R(Unit):
  match cells:
    case T.Null{} <> T.Utf8{"ok"} <> Nil{}: Done{Unit{}}
    case _: F.fail(Unit, "null variable-width payload changed the following value")

def check_null_payload() -> F.R(Unit):
  do F.R<Unit>:
    # A null string may occupy nonempty, invalid UTF-8 bytes. Offsets must
    # still advance over that payload before decoding the next valid string.
    cells : ArrayData.Cells <- ArrayData.var_values(True{}, 2, 1,
      ArrayData.Buffer{[2], 1},
      ArrayData.Buffer{Writer.chunks([Layout.u32(0), Layout.u32(3), Layout.u32(5)]), 12},
      ArrayData.Buffer{[255, 255, 255, 111, 107], 5})
    null_payload(cells)

# PyArrow 26.0.1 wrote the same 14 rows using legacy V4 and modern V5 framing.
# Both schemas have binary-valued field metadata and a pandas metadata key.
# The V5 record batch carries its own application metadata.
def metadata_rows(n: Nat, +i: U32) -> T.Rows:
  match n:
    case 0n: Nil{}
    case 1n+k:
      id = Bool.pick(T.Cell, U32.is_eq((i % 4 : U32), 2), T.Null{}, T.Signed{0, i})
      ok = Bool.pick(T.Cell, U32.is_eq((i % 5 : U32), 3), T.Null{}, T.Boolean{U32.is_even(i)})
      [id, ok] <> metadata_rows(k, U32.inc(i))

def check_metadata(stream: F.Bytes) -> F.R(Unit):
  expected : T.Table = T.Table{[T.Column{"id", "INTEGER"}, T.Column{"ok", "BOOLEAN"}], metadata_rows(14n, 0)}
  do F.R<Unit>:
    table : T.Table <- Reader.decode(stream)
    actual : F.Bytes <- Writer.encode(table)
    wanted : F.Bytes <- Writer.encode(expected)
    F.check(equal_bytes(actual, wanted), "application metadata changed table values")

def overwrite(bs: F.Bytes, position: U32, +replacement: F.Bytes) -> F.R(F.Bytes):
  do F.R<F.Bytes>:
    +parts : F.Span <- F.split(bs, position)
    rest : F.Bytes <- F.drop(F.tail(parts), Layout.length(U32, replacement))
    return Writer.chunks([F.head(parts), replacement, rest])

def rejected_with(result: F.R(T.Table), message: String) -> F.R(Unit):
  match result:
    case Fail{(22, +why)}: F.check(String.eq(why, "Arrow IPC: " ++ message), why)
    case _: F.fail(Unit, "invalid IPC metadata was accepted")

def check_metadata_errors(+stream: F.Bytes) -> F.R(Unit):
  do F.R<Unit>:
    # Replace the fixture's 20-byte field key with an extension declaration.
    name : F.Bytes <- UTF8.encode("ARROW:extension:name")
    extension : F.Bytes <- overwrite(stream, 264, name)
    rejected_with(Reader.decode(extension), "unsupported metadata key ARROW:extension:name")
    # Change the batch metadata version to V4 and turn its application key
    # into the old experimental body-compression marker.
    v4 : F.Bytes <- overwrite(stream, 350, [3])
    marker : F.Bytes <- UTF8.encode("ARROW")
    compressed : F.Bytes <- overwrite(v4, 408, marker)
    rejected_with(Reader.decode(compressed), "unsupported metadata key ARROW:experimental_compression")
    # Shorten the declared 80-byte body while leaving the physical bytes and
    # next frame intact. A buffer may never consume either as part of its data.
    short : F.Bytes <- overwrite(stream, 360, [72])
    rejected_with(Reader.decode(short), "buffer extends past message body")
    unterminated : F.Bytes <- overwrite(stream, 98, [1])
    rejected_with(Reader.decode(unterminated), "unterminated string")

# Shorten descriptors while leaving their bytes in the stream. Array decoders
# must honor each declared length even when enough padding or data follows.
def check_buffer_bounds(+metadata: F.Bytes, +scalars: F.Bytes) -> F.R(Unit):
  do F.R<Unit>:
    bitmap : F.Bytes <- overwrite(metadata, 536, [1])
    rejected_with(Reader.decode(bitmap), "truncated bitmap")
    fixed : F.Bytes <- overwrite(metadata, 504, [55])
    rejected_with(Reader.decode(fixed), "truncated primitive array")
    offsets : F.Bytes <- overwrite(scalars, 1184, [12])
    rejected_with(Reader.decode(offsets), "truncated variable-width offsets")
    text : F.Bytes <- overwrite(scalars, 1200, [6])
    rejected_with(Reader.decode(text), "invalid variable-width offset")

def overflow_error(-A: Type, r: F.R(A)) -> F.R(Unit):
  match r:
    case Fail{(75, _)}: Done{Unit{}}
    case _: F.fail(Unit, "expected 2 GiB overflow error (75)")

def valid_nonnull_dict_row(t: T.Table) -> Bool:
  match t:
    case T.Table{_, (T.Utf8{"red"} <> T.Signed{0, 40} <> Nil{}) <> Nil{}}: True{}
    case _: False{}

def check_empty_buffers_and_dict_nulls(+dictionaries: F.Bytes) -> F.R(Unit):
  do F.R<Unit>:
    # Compliant {offset: 0, length: 0} buffers after non-empty buffers (msg 3 buf 2 & msg 8 buf 2).
    z1 : F.Bytes <- overwrite(dictionaries, 752, [0])
    z2 : F.Bytes <- overwrite(z1, 1752, [0])
    check_dictionaries(z2)
    # Mark 'score' field (offset 62) non-nullable: referenced dictionary NULL must be rejected.
    +req_score : F.Bytes <- overwrite(dictionaries, 62, [0])
    rejected_with(Reader.decode(req_score), "null in a required field")
    # Same non-nullable 'score' with a dictionary containing an UNREFERENCED null must succeed.
    +prefix : F.Span <- F.split(req_score, 632)
    valid_batch : F.Bytes <- index_record([T.Signed{0, 0}, T.Unsigned{0, 0}])
    ok_table : T.Table <- Reader.decode(List.append(&2, U32, F.head(prefix), valid_batch))
    F.check(valid_nonnull_dict_row(ok_table), "non-nullable dictionary field rejected unreferenced dictionary null")
    # Writer < 2 GiB overflow guards for variable-width offsets and padded batch body offsets.
    overflow_error(Writer.VarAcc, Writer.var_step_counted((Nil{}, 1), Nil{}, 2147483647))
    overflow_error(Writer.BodyAcc, Writer.body_step_counted((Nil{}, 1), Nil{}, 2147483640, 0))

def check_corrupt(+external: F.Bytes) -> F.R(Unit):
  do F.R<Unit>:
    rejected(Reader.decode([255, 255, 255, 255, 8, 0, 0, 0, 254, 255, 255, 255, 0, 0, 0, 0]))
    rejected(Reader.decode(List.append(&2, U32, external, [0])))
    remaining : F.Bytes <- F.drop(List.reverse(&2, U32, external), 17)
    rejected(Reader.decode(List.reverse(&2, U32, remaining)))

def logical_nested_table() -> T.Table:
  st_ty : T.DataType = T.TStruct{[T.struct_field("k", T.TInt{32, True{}}, False{}), T.struct_field("v", T.TUtf8{}, True{})]}
  cols : List<&2, T.Column> = [
    T.column_of("d", T.TDate32{}),
    T.column_of("ts_s", T.TTimestamp{T.Second{}, None{}}),
    T.column_of("ts_tz", T.TTimestamp{T.Microsecond{}, Some{"America/New_York"}}),
    T.column_of("dec", T.TDecimal128{38, 6}),
    T.column_of("lst", T.TList{T.TInt{32, True{}}, True{}}),
    T.column_of("lst_nn", T.TList{T.TInt{32, True{}}, False{}}),
    T.column_of("st", st_ty),
    T.column_of("empty_st", T.TStruct{Nil{}}),
    T.column_of("mp", T.TMap{T.TUtf8{}, T.TInt{32, True{}}, True{}})
  ]
  r0 : List<&2, T.Cell> = [
    T.Date32{20427}, T.Timestamp{0, 1700000000}, T.Timestamp{0, 42},
    T.Decimal128{0, 0, 0, 123456},
    T.ListVal{[T.Signed{0, 1}, T.Null{}, T.Signed{0, 3}]},
    T.ListVal{[T.Signed{0, 10}, T.Signed{0, 20}]},
    T.StructVal{[T.Signed{0, 7}, T.Utf8{"ok"}]},
    T.StructVal{Nil{}},
    T.MapVal{[(T.Utf8{"a"}, T.Signed{0, 10}), (T.Utf8{"b"}, T.Null{})]}
  ]
  r1 : List<&2, T.Cell> = [
    T.Null{}, T.Timestamp{4294967295, 4294967295}, T.Null{},
    T.Decimal128{4294967295, 4294967295, 4294967295, 4294967295},
    T.ListVal{Nil{}},
    T.ListVal{Nil{}},
    T.Null{},
    T.Null{},
    T.MapVal{Nil{}}
  ]
  T.Table{cols, [r0, r1]}

def has_arrow1_header(bs: F.Bytes) -> Bool:
  match bs:
    case 65 <> 82 <> 82 <> 79 <> 87 <> 49 <> 0 <> 0 <> _: True{}
    case _: False{}

def table_cols(t: T.Table) -> List<&2, T.Column>:
  T.Table{cols, _} = t
  cols

def check_logical_nested_and_file() -> F.R(Unit):
  +tbl = logical_nested_table()
  empty_tbl : T.Table = T.Table{table_cols(tbl), Nil{}}
  do F.R<Unit>:
    +stream1 : F.Bytes <- Writer.encode(tbl)
    t_stream : T.Table <- Reader.decode(stream1)
    stream2 : F.Bytes <- Writer.encode(t_stream)
    F.check(equal_bytes(stream1, stream2), "logical/nested IPC stream failed to round-trip")
    +file1 : F.Bytes <- Writer.encode_file(tbl)
    F.check(has_arrow1_header(file1), "IPC file missing ARROW1 header")
    t_file : T.Table <- Reader.decode_file(file1)
    file2 : F.Bytes <- Writer.encode_file(t_file)
    F.check(equal_bytes(file1, file2), "logical/nested IPC file failed to round-trip")
    # Empty IPC file round-trip and corrupt header/trailer rejection.
    +efile : F.Bytes <- Writer.encode_file(empty_tbl)
    et : T.Table <- Reader.decode_file(efile)
    efile2 : F.Bytes <- Writer.encode_file(et)
    F.check(equal_bytes(efile, efile2), "empty IPC file failed to round-trip")
    rejected(Reader.decode_file(stream1))
    rejected(Reader.decode_file([65, 82, 82, 79, 87, 49, 0, 0, 0, 0, 0, 0]))
    bad_trail : F.Bytes <- overwrite(file1, (Layout.length(U32, file1) - 1 : U32), [0])
    rejected(Reader.decode_file(bad_trail))

def main() -> IO(Unit):
  do IO<Unit>:
    +bytes : F.Bytes <- IO.try(F.Bytes, FileBytes.read("tests/fixtures/pyarrow-v5.arrows"))
    +dictionaries : F.Bytes <- IO.try(F.Bytes, FileBytes.read("tests/fixtures/pyarrow-dictionaries.arrows"))
    +metadata : F.Bytes <- IO.try(F.Bytes, FileBytes.read("tests/fixtures/pyarrow-metadata.arrows"))
    legacy : F.Bytes <- IO.try(F.Bytes, FileBytes.read("tests/fixtures/pyarrow-legacy-v4.arrows"))
    IO.try(Unit, IO.pure(F.R(Unit), check_stream(bytes)))
    IO.try(Unit, IO.pure(F.R(Unit), check_dictionaries(dictionaries)))
    IO.try(Unit, IO.pure(F.R(Unit), check_keys(dictionaries)))
    IO.try(Unit, IO.pure(F.R(Unit), check_corrupt(bytes)))
    IO.try(Unit, IO.pure(F.R(Unit), check_zero_columns()))
    IO.try(Unit, IO.pure(F.R(Unit), check_null_payload()))
    IO.try(Unit, IO.pure(F.R(Unit), check_metadata(metadata)))
    IO.try(Unit, IO.pure(F.R(Unit), check_metadata(legacy)))
    IO.try(Unit, IO.pure(F.R(Unit), check_metadata_errors(metadata)))
    IO.try(Unit, IO.pure(F.R(Unit), check_buffer_bounds(metadata, bytes)))
    IO.try(Unit, IO.pure(F.R(Unit), check_empty_buffers_and_dict_nulls(dictionaries)))
    IO.try(Unit, IO.pure(F.R(Unit), check_logical_nested_and_file()))
    IO.print("Arrow IPC interoperability passed")
