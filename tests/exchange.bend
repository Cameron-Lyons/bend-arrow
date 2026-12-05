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

def check_table_helpers(base: String) -> IO(Unit):
  check_table_helpers_pair(base, Arrow.schema(Arrow.from_table(sample_table())))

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
