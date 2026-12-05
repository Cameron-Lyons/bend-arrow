import Base
import ../src/arrow.bend as Arrow
import ../src/db.bend as DB
import ../src/table.bend as T
import ../src/parquet.bend as Parquet

def existing(r: Result<&1, &1, U32 & String, Unit>) -> IO(Unit):
  match r:
    case Fail{_}: IO.pure(Unit, Unit{})
    case Done{_}: IO.die(Unit, 1, "existing output was overwritten")

def total(t: T.Table) -> IO(Unit):
  match t:
    case T.Table{_, (T.Signed{0, 2098176} <> Nil{}) <> Nil{}}: IO.pure(Unit, Unit{})
    case _: IO.die(Unit, 1, "wrong total")

def expect(ok: Bool, msg: String) -> IO(Unit):
  match ok:
    case True{}: IO.pure(Unit, Unit{})
    case False{}: IO.die(Unit, 1, msg)

def sample_table() -> T.Table:
  T.Table{
    [T.Column{"id", "INTEGER"}, T.Column{"name", "VARCHAR"}, T.Column{"raw", "BLOB"}],
    [[T.Signed{0, 1}, T.Utf8{"ada"}, T.Bytes{[1, 2]}], [T.Signed{0, 2}, T.Null{}, T.Bytes{Nil{}}]]}

def check_sample_cols(cols: List<&2, T.Column>) -> Bool:
  match cols:
    case T.Column{n1, t1} <> T.Column{n2, t2} <> T.Column{n3, t3} <> Nil{}:
      String.eq(n1, "id") && String.eq(t1, "INTEGER")
        && String.eq(n2, "name") && String.eq(t2, "VARCHAR")
        && String.eq(n3, "raw") && String.eq(t3, "BLOB")
    case _: False{}

def check_sample_table(t: T.Table) -> Bool:
  match t:
    case T.Table{cols, [T.Signed{h1, l1}, T.Utf8{s1}, T.Bytes{b1 <> b2 <> Nil{}}] <> [T.Signed{h2, l2}, T.Null{}, T.Bytes{Nil{}}] <> Nil{}}:
      check_sample_cols(cols)
        && U32.is_eq(h1, 0) && U32.is_eq(l1, 1) && String.eq(s1, "ada")
        && U32.is_eq(b1, 1) && U32.is_eq(b2, 2)
        && U32.is_eq(h2, 0) && U32.is_eq(l2, 2)
    case _: False{}

def check_empty_table(t: T.Table) -> Bool:
  match t:
    case T.Table{cols, Nil{}}: check_sample_cols(cols)
    case _: False{}

def check_table_helpers_pair(+base: String, pair: Arrow.Stream & List<&2, T.Column>) -> IO(Unit):
  (s1, cols) = pair
  +arrow_tbl_path = base ++ ".table.arrows"
  +pq_tbl_path = base ++ ".table.parquet"
  +pq_empty_path = base ++ ".empty.parquet"
  +empty_tbl : T.Table = T.Table{[T.Column{"id", "INTEGER"}, T.Column{"name", "VARCHAR"}, T.Column{"raw", "BLOB"}], Nil{}}
  +unwrapped = Arrow.to_table(s1)
  do IO<Unit>:
    expect(check_sample_cols(cols), "Arrow.schema returned wrong columns")
    expect(check_sample_table(unwrapped), "Arrow.from_table/to_table altered table")
    # Arrow.write_table / Arrow.read_table
    IO.try(Unit, Arrow.write_table(unwrapped, arrow_tbl_path))
    arrow_dup : Result<&1, &1, U32 & String, Unit> <- Arrow.write_table(unwrapped, arrow_tbl_path)
    existing(arrow_dup)
    arrow_back : T.Table <- IO.try(T.Table, Arrow.read_table(arrow_tbl_path))
    expect(check_sample_table(arrow_back), "Arrow.write_table/read_table altered table")
    # Parquet.write_table / Parquet.read_table (non-empty and 0-row round-trip)
    IO.try(Unit, Parquet.write_table(unwrapped, pq_tbl_path))
    pq_back : T.Table <- IO.try(T.Table, Parquet.read_table(pq_tbl_path))
    expect(check_sample_table(pq_back), "Parquet.write_table/read_table altered table")
    IO.try(Unit, Parquet.write_table(empty_tbl, pq_empty_path))
    pq_empty_back : T.Table <- IO.try(T.Table, Parquet.read_table(pq_empty_path))
    expect(check_empty_table(pq_empty_back), "0-row Parquet.write_table/read_table lost schema or rows")

def check_single_row(t: T.Table, want_id: U32, want_name: String) -> Bool:
  match t:
    case T.Table{_, (T.Signed{0, id} <> T.Utf8{name} <> Nil{}) <> Nil{}}:
      U32.is_eq(id, want_id) && String.eq(name, want_name)
    case _: False{}

def expect_batch(rb: Arrow.ReadBatch, want_id: U32, want_name: String) -> IO(Arrow.FileReader):
  match rb:
    case Arrow.BatchNext{batch, reader}:
      do IO<Arrow.FileReader>:
        expect(check_single_row(batch, want_id, want_name), "streaming Arrow batch content mismatch")
        return reader
    case Arrow.BatchEnd{}: IO.die(Arrow.FileReader, 1, "expected Arrow batch, got end")

def expect_batch_end(rb: Arrow.ReadBatch) -> IO(Unit):
  match rb:
    case Arrow.BatchEnd{}: IO.pure(Unit, Unit{})
    case Arrow.BatchNext{_, reader}:
      do IO<Unit>:
        Arrow.close_reader(reader)
        IO.die(Unit, 1, "expected end of Arrow stream")

def check_arrow_stream_io(+path: String, use_file: Bool) -> IO(Unit):
  +cols : List<&2, T.Column> = [T.Column{"id", "INTEGER"}, T.Column{"name", "VARCHAR"}]
  b1 : T.Table = T.Table{cols, [[T.Signed{0, 10}, T.Utf8{"first"}]]}
  b2 : T.Table = T.Table{cols, [[T.Signed{0, 20}, T.Utf8{"second"}]]}
  fmt = Bool.pick(Arrow.Format, use_file, Arrow.FileFormat{}, Arrow.StreamFormat{})
  do IO<Unit>:
    w0 : Arrow.FileWriter <- IO.try(Arrow.FileWriter, Arrow.open_writer_with(cols, path, fmt))
    w1 : Arrow.FileWriter <- IO.try(Arrow.FileWriter, Arrow.write_batch(w0, b1))
    w2 : Arrow.FileWriter <- IO.try(Arrow.FileWriter, Arrow.write_batch(w1, b2))
    IO.try(Unit, Arrow.finish_writer(w2))
    r0 : Arrow.FileReader <- IO.try(Arrow.FileReader, Arrow.open_reader(path))
    rb1 : Arrow.ReadBatch <- IO.try(Arrow.ReadBatch, Arrow.next_batch(r0))
    r1 : Arrow.FileReader <- expect_batch(rb1, 10, "first")
    rb2 : Arrow.ReadBatch <- IO.try(Arrow.ReadBatch, Arrow.next_batch(r1))
    r2 : Arrow.FileReader <- expect_batch(rb2, 20, "second")
    rb3 : Arrow.ReadBatch <- IO.try(Arrow.ReadBatch, Arrow.next_batch(r2))
    expect_batch_end(rb3)

def check_rg_pair(pair: Parquet.FileReader & T.Table, want_id: U32, want_name: String) -> IO(Parquet.FileReader):
  (reader, tbl) = pair
  do IO<Parquet.FileReader>:
    expect(check_single_row(tbl, want_id, want_name), "Parquet random-access row group mismatch")
    return reader

def check_rg_count(pair: Parquet.FileReader & U32, want: U32) -> IO(Parquet.FileReader):
  (reader, n) = pair
  do IO<Parquet.FileReader>:
    expect(U32.is_eq(n, want), "wrong Parquet row group count")
    return reader

def check_parquet_streaming(+base: String) -> IO(Unit):
  +cols : List<&2, T.Column> = [T.Column{"id", "INTEGER"}, T.Column{"name", "VARCHAR"}]
  b0 : T.Table = T.Table{cols, [[T.Signed{0, 1}, T.Utf8{"rg0"}]]}
  b1 : T.Table = T.Table{cols, [[T.Signed{0, 2}, T.Utf8{"rg1"}]]}
  b2 : T.Table = T.Table{cols, [[T.Signed{0, 3}, T.Utf8{"rg2"}]]}
  b_empty : T.Table = T.Table{cols, Nil{}}
  +pq_path = base ++ ".stream.parquet"
  do IO<Unit>:
    w0 : Parquet.FileWriter <- IO.try(Parquet.FileWriter, Parquet.open_writer(cols, pq_path, Parquet.Zstd{}))
    w1 : Parquet.FileWriter <- IO.try(Parquet.FileWriter, Parquet.write_row_group(w0, b0))
    w2 : Parquet.FileWriter <- IO.try(Parquet.FileWriter, Parquet.write_row_group(w1, b_empty))
    w3 : Parquet.FileWriter <- IO.try(Parquet.FileWriter, Parquet.write_row_group(w2, b1))
    w4 : Parquet.FileWriter <- IO.try(Parquet.FileWriter, Parquet.write_row_group(w3, b2))
    IO.try(Unit, Parquet.finish_writer(w4))
    r0 : Parquet.FileReader <- IO.try(Parquet.FileReader, Parquet.open_reader(pq_path))
    r1 : Parquet.FileReader <- check_rg_count(Parquet.row_group_count(r0), 3)
    # Read row groups out of order (2, 0, 1) without materializing the rest.
    p2 : Parquet.FileReader & T.Table <- IO.try(Parquet.FileReader & T.Table, Parquet.read_row_group(r1, 2))
    r2 : Parquet.FileReader <- check_rg_pair(p2, 3, "rg2")
    p0 : Parquet.FileReader & T.Table <- IO.try(Parquet.FileReader & T.Table, Parquet.read_row_group(r2, 0))
    r3 : Parquet.FileReader <- check_rg_pair(p0, 1, "rg0")
    p1 : Parquet.FileReader & T.Table <- IO.try(Parquet.FileReader & T.Table, Parquet.read_row_group(r3, 1))
    r4 : Parquet.FileReader <- check_rg_pair(p1, 2, "rg1")
    Parquet.close_reader(r4)

def check_codecs_and_file_api(+base: String) -> IO(Unit):
  +sample = sample_table()
  +f_path = base ++ ".file.arrow"
  +sn_path = base ++ ".snappy.parquet"
  +gz_path = base ++ ".gzip.parquet"
  +zs_path = base ++ ".zstd.parquet"
  do IO<Unit>:
    IO.try(Unit, Arrow.write_file_table(sample, f_path))
    f_back : T.Table <- IO.try(T.Table, Arrow.read_file_table(f_path))
    expect(check_sample_table(f_back), "Arrow.write_file_table/read_file_table altered table")
    IO.try(Unit, Parquet.write_table_with(sample, sn_path, Parquet.Snappy{}))
    sn_back : T.Table <- IO.try(T.Table, Parquet.read_table(sn_path))
    expect(check_sample_table(sn_back), "Parquet Snappy write_table_with/read_table altered table")
    IO.try(Unit, Parquet.write_table_with(sample, gz_path, Parquet.Gzip{}))
    gz_back : T.Table <- IO.try(T.Table, Parquet.read_table(gz_path))
    expect(check_sample_table(gz_back), "Parquet GZIP write_table_with/read_table altered table")
    IO.try(Unit, Parquet.write_table_with(sample, zs_path, Parquet.Zstd{}))
    zs_back : T.Table <- IO.try(T.Table, Parquet.read_table(zs_path))
    expect(check_sample_table(zs_back), "Parquet ZSTD write_table_with/read_table altered table")

def check_register_nested() -> IO(Unit):
  +good_cols : List<&2, T.Column> = [
    T.column_of("d", T.TDate32{}),
    T.column_of("ts", T.TTimestamp{T.Microsecond{}, Some{"UTC"}}),
    T.column_of("dec", T.TDecimal128{10, 2}),
    T.column_of("lst", T.TList{T.TInt{32, True{}}, False{}}),
    T.column_of("mp", T.TMap{T.TUtf8{}, T.TInt{32, True{}}, True{}})
  ]
  good_rows : T.Rows = [[
    T.Date32{100}, T.Timestamp{0, 500}, T.Decimal128{0, 0, 0, 999},
    T.ListVal{[T.Signed{0, 1}, T.Signed{0, 2}]},
    T.MapVal{[(T.Utf8{"k"}, T.Null{})]}
  ]]
  bad_rows : T.Rows = [[
    T.Date32{100}, T.Timestamp{0, 500}, T.Decimal128{0, 0, 0, 999},
    T.ListVal{[T.Null{}]},
    T.MapVal{Nil{}}
  ]]
  do IO<Unit>:
    +db : DB.Connection <- IO.try(DB.Connection, DB.memory())
    IO.try(Unit, DB.register(db, "good_nested", T.Table{good_cols, good_rows}))
    bad : Result<&1, &1, U32 & String, Unit> <- DB.register(db, "bad_nested", T.Table{good_cols, bad_rows})
    existing(bad)
    IO.try(Unit, DB.close(db))

def check_table_helpers(+base: String) -> IO(Unit):
  do IO<Unit>:
    check_table_helpers_pair(base, Arrow.schema(Arrow.from_table(sample_table())))
    check_codecs_and_file_api(base)
    check_arrow_stream_io(base ++ ".inc.arrows", False{})
    check_arrow_stream_io(base ++ ".inc.arrow", True{})
    check_parquet_streaming(base)
    check_register_nested()

def run(args: List<String>) -> IO(Unit):
  match args:
    case _ <> +base <> Nil{}:
      +ipc = base ++ ".arrows"
      +pq = base ++ ".parquet"
      do IO<Unit>:
        +db : DB.Connection <- IO.try(DB.Connection, DB.memory())
        s : Arrow.Stream <- IO.try(Arrow.Stream, Arrow.query(db, "SELECT i FROM range(2049) t(i)"))
        IO.try(Unit, Arrow.write(s, ipc))
        read : Arrow.Stream <- IO.try(Arrow.Stream, Arrow.read(ipc))
        IO.try(Unit, Arrow.into_table(db, "numbers", read))
        IO.try(Unit, Parquet.write(db, "select * from numbers", pq))
        collision : Result<&1, &1, U32 & String, Unit> <- Parquet.write(db, "select 0 as i", pq)
        existing(collision)
        IO.try(Unit, DB.exec(db, "create table scanned as select sum(i) as total from " ++ Parquet.scan(pq)))
        IO.try(Unit, DB.exec(db, "create temp table imported(n bigint); insert into imported select i from " ++ Parquet.scan(pq)))
        result : T.Table <- IO.try(T.Table, DB.query(db, "select sum(n) from imported"))
        original : T.Table <- IO.try(T.Table, DB.query(db, "select total from scanned"))
        IO.try(Unit, DB.close(db))
        total(original)
        total(result)
        check_table_helpers(base)
        IO.print("Arrow file exchange and Parquet table creation passed")
    case _: IO.die(Unit, 2, "provide a fresh path prefix")

def main() -> IO(Unit):
  do IO<Unit>:
    args : List<String> <- IO.args()
    run(args)
