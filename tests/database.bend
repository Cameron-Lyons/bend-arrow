import Base
import ../src/db.bend as DB
import ../src/table.bend as T
import ../src/arrow.bend as Arrow
import ../src/parquet.bend as Parquet

def expect_equal(ok: Bool) -> IO(Unit):
  match ok:
    case True{}: IO.pure(Unit, Unit{})
    case False{}: IO.die(Unit, 1, "unexpected database row count")

def check_count(table: T.Table, expected: U32) -> IO(Unit):
  match table:
    case T.Table{_, (T.Signed{0, n} <> Nil{}) <> Nil{}}:
      expect_equal(U32.is_eq(n, expected))
    case _: IO.die(Unit, 1, "expected a BIGINT count")

def expect_failure(r: Result<&1, &1, (U32 & String), T.Table>, message: String) -> IO(Unit):
  match r:
    case Fail{_}: IO.pure(Unit, Unit{})
    case Done{_}: IO.die(Unit, 1, message)

def count(db: DB.Connection, expected: U32) -> IO(Unit):
  do IO<Unit>:
    t : T.Table <- IO.try(T.Table, DB.query(db, "SELECT count(*) FROM items"))
    check_count(t, expected)

def expect_conflict(r: Result<&1, &1, (U32 & String), Unit>) -> IO(Unit):
  match r:
    case Fail{(11, _)}: IO.pure(Unit, Unit{})
    case _: IO.die(Unit, 1, "expected conflicting commit")

def transactions(+a: DB.Connection, +b: DB.Connection) -> IO(Unit):
  do IO<Unit>:
    IO.try(Unit, DB.exec(a, "BEGIN; INSERT INTO items VALUES (100)"))
    count(a, 2)
    count(b, 1)
    IO.try(Unit, DB.exec(a, "ROLLBACK"))
    count(a, 1)
    IO.try(Unit, DB.exec(a, "BEGIN; INSERT INTO items VALUES (101)"))
    IO.try(Unit, DB.exec(b, "INSERT INTO items VALUES (102)"))
    count(a, 2)
    conflict : Result<&1, &1, (U32 & String), Unit> <- DB.exec(a, "COMMIT")
    expect_conflict(conflict)
    count(a, 2)

def expect_command_error(r: Result<&1, &1, U32 & String, Unit>) -> IO(Unit):
  match r:
    case Fail{(22, _)}: IO.pure(Unit, Unit{})
    case _: IO.die(Unit, 1, "expected invalid table operation")

def invalid_command(db: DB.Connection, sql: String) -> IO(Unit):
  do IO<Unit>:
    result : Result<&1, &1, U32 & String, Unit> <- DB.exec(db, sql)
    expect_command_error(result)

def counted(db: DB.Connection, sql: String, expected: U32) -> IO(Unit):
  do IO<Unit>:
    result : T.Table <- IO.try(T.Table, DB.query(db, sql))
    check_count(result, expected)

def row_edits_core(+a: DB.Connection, +b: DB.Connection) -> IO(Unit):
  do IO<Unit>:
    IO.try(Unit, DB.exec(a, "CREATE TABLE edits(a INT, b BIGINT, v VARCHAR); INSERT INTO edits VALUES (1,10,'x'), (2,20,NULL), (3,30,'y')"))
    IO.try(Unit, DB.exec(a, "UPDATE edits SET b = a, a = 9, v = 'new' WHERE a = 1 OR (a = 2 AND v IS NULL)"))
    counted(b, "SELECT sum(b) FROM edits WHERE a = 9 AND v = 'new'", 3)
    IO.try(Unit, DB.exec(a, "BEGIN; DELETE FROM edits WHERE a = 9; UPDATE edits SET v = NULL"))
    counted(a, "SELECT count(*) FROM edits WHERE v IS NULL", 1)
    counted(b, "SELECT count(*) FROM edits", 3)
    IO.try(Unit, DB.exec(a, "ROLLBACK"))
    invalid_command(a, "UPDATE edits SET v = 'lost', missing = 3")
    invalid_command(a, "UPDATE edits SET a = 3, A = 4 WHERE false")
    invalid_command(a, "UPDATE edits SET v = 1 WHERE false")
    invalid_command(a, "UPDATE edits SET b = count(*)")
    invalid_command(a, "DELETE FROM edits WHERE missing IS NULL")
    invalid_command(a, "DELETE FROM read_parquet('missing/inexistent.parquet')")
    IO.try(Unit, DB.exec(a, "UPDATE edits SET a = 1::INT WHERE false"))
    counted(a, "SELECT count(*) FROM edits WHERE v = 'new'", 2)

def row_edits_tx_and_ctas(+a: DB.Connection, +b: DB.Connection) -> IO(Unit):
  do IO<Unit>:
    IO.try(Unit, DB.exec(a, "BEGIN; DELETE FROM edits WHERE false; UPDATE edits SET a = 1 WHERE a = 0"))
    IO.try(Unit, DB.exec(b, "INSERT INTO edits VALUES (4,40,'other')"))
    IO.try(Unit, DB.exec(a, "COMMIT; BEGIN; CREATE TEMP TABLE copied AS SELECT * FROM edits"))
    counted(a, "SELECT count(*) FROM copied", 4)
    IO.try(Unit, DB.exec(b, "DELETE FROM edits WHERE v = 'other'"))
    IO.try(Unit, DB.exec(a, "ROLLBACK; BEGIN; UPDATE edits SET v = 'keep' WHERE a = 3; COMMIT"))
    counted(b, "SELECT count(*) FROM edits WHERE v = 'keep'", 1)
    IO.try(Unit, DB.exec(a, "DELETE FROM edits"))
    counted(b, "SELECT count(*) FROM edits", 0)
    invalid_command(a, "UPDATE edits SET a = missing")
    invalid_command(a, "DELETE FROM edits WHERE")
    IO.try(Unit, DB.exec(a, "CREATE TEMP TABLE update(set INT, delete INT); INSERT INTO update VALUES (1, 2); UPDATE update SET set = delete, delete = set"))
    counted(a, "SELECT count(*) FROM update WHERE set = 2 AND delete = 1", 1)
    invalid_command(a, "CREATE TABLE dup_ctas AS SELECT 1 AS x, 2 AS x")
    invalid_command(a, "CREATE TEMP TABLE dup_ctas_ci AS SELECT 1 AS x, 2 AS X")
    invalid_command(a, "CREATE TABLE dup_ctas_src AS SELECT a, a FROM edits")
    IO.try(Unit, DB.exec(a, "DELETE FROM update WHERE set = 2; DROP TABLE edits"))

def row_edits(+a: DB.Connection, +b: DB.Connection) -> IO(Unit):
  do IO<Unit>:
    row_edits_core(a, b)
    row_edits_tx_and_ctas(a, b)

def check_catalog_insert(+a: DB.Connection, +b: DB.Connection) -> IO(Unit):
  do IO<Unit>:
    IO.try(Unit, DB.exec(a, "CREATE TEMP TABLE staging AS SELECT i FROM range(2) t(i); CREATE TABLE totals(n BIGINT)"))
    IO.try(Unit, DB.exec(a, "INSERT INTO totals SELECT * FROM staging; INSERT INTO totals SELECT n FROM totals; INSERT INTO totals SELECT 7"))
    total : T.Table <- IO.try(T.Table, DB.query(b, "SELECT sum(n) FROM totals"))
    check_count(total, 9)
    invalid : Result<&1, &1, U32 & String, Unit> <- DB.exec(a, "INSERT INTO totals SELECT 'wrong' WHERE false")
    expect_command_error(invalid)
    invalid : Result<&1, &1, U32 & String, Unit> <- DB.exec(a, "INSERT INTO totals SELECT 1, 2")
    expect_command_error(invalid)
    IO.try(Unit, DB.exec(a, "BEGIN; DROP TABLE totals; DROP TABLE staging; ROLLBACK"))
    total : T.Table <- IO.try(T.Table, DB.query(a, "SELECT count(*) FROM totals"))
    check_count(total, 5)

def check_catalog_drop(+a: DB.Connection, +b: DB.Connection) -> IO(Unit):
  do IO<Unit>:
    IO.try(Unit, DB.exec(a, "BEGIN; DROP TABLE staging; DROP TABLE IF EXISTS absent; INSERT INTO totals SELECT 1 WHERE false"))
    IO.try(Unit, DB.exec(b, "INSERT INTO totals VALUES (8)"))
    IO.try(Unit, DB.exec(a, "COMMIT"))
    missing : Result<&1, &1, U32 & String, T.Table> <- DB.query(a, "SELECT * FROM staging")
    expect_failure(missing, "temporary table survived DROP")
    invalid : Result<&1, &1, U32 & String, Unit> <- DB.exec(a, "DROP TABLE staging")
    expect_command_error(invalid)
    invalid : Result<&1, &1, U32 & String, Unit> <- DB.exec(a, "\"drop\" TABLE totals")
    expect_command_error(invalid)
    IO.try(Unit, DB.exec(a, "DROP TABLE IF EXISTS totals; DROP TABLE IF EXISTS totals"))
    missing : Result<&1, &1, U32 & String, T.Table> <- DB.query(b, "SELECT * FROM totals")
    expect_failure(missing, "another connection still sees a dropped table")
    IO.try(Unit, DB.exec(a, "CREATE TEMP TABLE txt(v VARCHAR); INSERT INTO txt SELECT NULL; INSERT INTO txt SELECT v FROM (VALUES (NULL)) AS t(v)"))
    nullable : T.Table <- IO.try(T.Table, DB.query(a, "SELECT count(*) FROM txt WHERE v IS NULL"))
    check_count(nullable, 2)
    IO.try(Unit, DB.exec(a, "CREATE TEMP TABLE if(drop INT); INSERT INTO if SELECT 1; DROP TABLE if"))

def check_catalog(+a: DB.Connection, +b: DB.Connection) -> IO(Unit):
  do IO<Unit>:
    check_catalog_insert(a, b)
    check_catalog_drop(a, b)

def expect_rev(ok: Bool) -> IO(Unit):
  match ok:
    case True{}: IO.pure(Unit, Unit{})
    case False{}: IO.die(Unit, 1, "DB.query did not persist refreshed snapshot revision")

def check_slot_rev(slot: Chan(DB.Session), min_rev: U32, got: Maybe<&1, DB.Session>) -> IO(Unit):
  match got:
    case None{}: IO.die(Unit, 1, "unexpected closed slot")
    case Some{+s}:
      DB.Session{_, rev, _, _} = s
      do IO<Unit>:
        _ : Result<&1, &1, DB.Session, Unit> <- Chan.send(DB.Session, slot, s)
        expect_rev(U32.is_ge(rev, min_rev))

def expect_slot_refreshed(db: DB.Connection, min_rev: U32) -> IO(Unit):
  DB.Connection{+slot} = db
  do IO<Unit>:
    v : Maybe<&1, DB.Session> <- Chan.recv(DB.Session, slot)
    check_slot_rev(slot, min_rev, v)

def check_file(+path: String) -> IO(Unit):
  do IO<Unit>:
    +a : DB.Connection <- IO.try(DB.Connection, DB.open(path))
    +b : DB.Connection <- IO.try(DB.Connection, DB.open(path))
    IO.try(Unit, DB.exec(a, "CREATE TABLE items(i INT); CREATE TEMP TABLE scoped AS SELECT 1"))
    IO.try(Unit, DB.exec(a, "BEGIN; INSERT INTO items VALUES (42)"))
    count(b, 0)
    IO.try(Unit, DB.exec(a, "COMMIT"))
    count(b, 1)
    expect_slot_refreshed(b, 2)
    hidden : Result<&1, &1, (U32 & String), T.Table> <- DB.query(b, "SELECT * FROM scoped")
    expect_failure(hidden, "temporary table visible in another session")
    transactions(a, b)
    check_catalog(a, b)
    row_edits(a, b)
    IO.try(Unit, DB.close(a))
    IO.try(Unit, DB.exec(b, "INSERT INTO items VALUES (43)"))
    IO.try(Unit, DB.exec(b, "BEGIN; INSERT INTO items VALUES (44)"))
    count(b, 4)
    IO.try(Unit, DB.close(b))
    +reopened : DB.Connection <- IO.try(DB.Connection, DB.open(path))
    stale : Result<&1, &1, (U32 & String), T.Table> <- DB.query(a, "SELECT count(*) FROM items")
    expect_failure(stale, "closed token selected a reopened database")
    count(reopened, 3)
    IO.try(Unit, DB.close(reopened))

def expect_eacces(r: Result<&1, &1, U32 & String, Unit>) -> IO(Unit):
  match r:
    case Fail{(13, _)}: IO.pure(Unit, Unit{})
    case _: IO.die(Unit, 1, "expected EACCES (13) writing to read-only database")

def expect_chmod_ok(r: Result<&1, &1, U32 & String, U32 & (String & String)>) -> IO(Unit):
  match r:
    case Done{Tuple{0, _}}: IO.pure(Unit, Unit{})
    case _: IO.die(Unit, 1, "chmod failed in read-only database test")

def check_readonly(+ro_path: String) -> IO(Unit):
  do IO<Unit>:
    +w : DB.Connection <- IO.try(DB.Connection, DB.open(ro_path))
    IO.try(Unit, DB.exec(w, "CREATE TABLE ro_items(v INT); INSERT INTO ro_items VALUES (7), (8)"))
    IO.try(Unit, DB.close(w))
    c1 : Result<&1, &1, U32 & String, U32 & (String & String)> <- Process.run("chmod", ["0444", ro_path], "", 4096, 5000)
    expect_chmod_ok(c1)
    +r : DB.Connection <- IO.try(DB.Connection, DB.open(ro_path))
    counted(r, "SELECT sum(v) FROM ro_items", 15)
    IO.try(Unit, DB.exec(r, "CREATE TEMP TABLE ro_tmp AS SELECT * FROM ro_items"))
    counted(r, "SELECT count(*) FROM ro_tmp", 2)
    denied : Result<&1, &1, U32 & String, Unit> <- DB.exec(r, "INSERT INTO ro_items VALUES (9)")
    expect_eacces(denied)
    vac_sql : Result<&1, &1, U32 & String, Unit> <- DB.exec(r, "VACUUM")
    expect_eacces(vac_sql)
    vac_api : Result<&1, &1, U32 & String, Unit> <- DB.vacuum(r)
    expect_eacces(vac_api)
    IO.try(Unit, DB.close(r))
    c2 : Result<&1, &1, U32 & String, U32 & (String & String)> <- Process.run("chmod", ["0644", ro_path], "", 4096, 5000)
    expect_chmod_ok(c2)

def sum_value(t: T.Table) -> U32:
  match t:
    case T.Table{_, (T.Signed{0, n} <> Nil{}) <> Nil{}}: n
    case _: 0

def fork_reader(db: DB.Connection) -> IO(U32):
  do IO<U32>:
    t : T.Table <- IO.try(T.Table, DB.query(db, "SELECT sum(v) FROM items"))
    return sum_value(t)

def fork_write_status(r: Result<&1, &1, U32 & String, Unit>) -> IO(U32):
  match r:
    case Done{_}: IO.pure(U32, 1)
    case Fail{(11, _)}: IO.pure(U32, 0)
    case Fail{(_, msg)}: IO.die(U32, 1, "unexpected concurrent write failure: " ++ msg)

def fork_writer(+path: String, sql: String) -> IO(U32):
  do IO<U32>:
    +c : DB.Connection <- IO.try(DB.Connection, DB.open(path))
    r : Result<&1, &1, U32 & String, Unit> <- DB.exec(c, sql)
    IO.try(Unit, DB.close(c))
    fork_write_status(r)

def check_concurrent(+conc_path: String) -> IO(Unit):
  do IO<Unit>:
    +setup : DB.Connection <- IO.try(DB.Connection, DB.open(conc_path))
    IO.try(Unit, DB.exec(setup, "CREATE TABLE items(v INT); INSERT INTO items VALUES (10), (20)"))
    # Concurrent queries sharing a single DB.Connection over IO.fork.
    r1 : Chan(U32) <- IO.fork(U32, fork_reader(setup))
    r2 : Chan(U32) <- IO.fork(U32, fork_reader(setup))
    s1 : U32 <- IO.join(U32, r1)
    s2 : U32 <- IO.join(U32, r2)
    expect_equal(U32.is_eq(s1, 30) && U32.is_eq(s2, 30))
    IO.try(Unit, DB.close(setup))
    # Concurrent connections writing via IO.fork: at least one succeeds; conflicts fail cleanly with 11.
    w1 : Chan(U32) <- IO.fork(U32, fork_writer(conc_path, "INSERT INTO items VALUES (3)"))
    w2 : Chan(U32) <- IO.fork(U32, fork_writer(conc_path, "INSERT INTO items VALUES (4)"))
    +ok1 : U32 <- IO.join(U32, w1)
    +ok2 : U32 <- IO.join(U32, w2)
    expect_equal(U32.is_ge((ok1 + ok2 : U32), 1))
    +verify : DB.Connection <- IO.try(DB.Connection, DB.open(conc_path))
    counted(verify, "SELECT count(*) FROM items", (2 + ok1 + ok2 : U32))
    IO.try(Unit, DB.close(verify))

def check_memory() -> IO(Unit):
  do IO<Unit>:
    +a : DB.Connection <- IO.try(DB.Connection, DB.memory())
    +b : DB.Connection <- IO.try(DB.Connection, DB.memory())
    IO.try(Unit, DB.exec(a, "CREATE TABLE private_table(i INT)"))
    hidden : Result<&1, &1, (U32 & String), T.Table> <- DB.query(b, "SELECT * FROM private_table")
    expect_failure(hidden, "in-memory table visible in another database")
    IO.try(Unit, DB.close(a))
    IO.try(Unit, DB.close(b))
    +m1 : DB.Connection <- IO.try(DB.Connection, DB.open(":memory:"))
    +m2 : DB.Connection <- IO.try(DB.Connection, DB.open(":memory:"))
    IO.try(Unit, DB.exec(m1, "CREATE TABLE mem_only(n INT); INSERT INTO mem_only VALUES (5), (6)"))
    IO.try(Unit, DB.exec(m1, "VACUUM"))
    IO.try(Unit, DB.vacuum(m1))
    counted(m1, "SELECT sum(n) FROM mem_only", 11)
    hidden2 : Result<&1, &1, (U32 & String), T.Table> <- DB.query(m2, "SELECT * FROM mem_only")
    expect_failure(hidden2, ":memory: table visible in another :memory: connection")
    IO.try(Unit, DB.close(m1))
    IO.try(Unit, DB.close(m2))

def read_file_size(pair: File & Result<&1, &1, U32 & String, U32>) -> IO(U32):
  (f, res) = pair
  do IO<U32>:
    File.close(f)
    IO.try(U32, IO.pure(Result<&1, &1, U32 & String, U32>, res))

def file_size(path: String) -> IO(U32):
  do IO<U32>:
    f : File <- IO.try(File, File.open(path, "r"))
    pair : File & Result<&1, &1, U32 & String, U32> <- File.size(f)
    read_file_size(pair)

def assert_ok(ok: Bool, msg: String) -> IO(Unit):
  match ok:
    case True{}: IO.pure(Unit, Unit{})
    case False{}: IO.die(Unit, 1, msg)

def bytes_eq(xs: List<&2, U32>, ys: List<&2, U32>) -> Bool:
  match xs ys:
    case Nil{} Nil{}: True{}
    case x <> xt y <> yt: U32.is_eq(x, y) && bytes_eq(xt, yt)
    case _ _: False{}

def cell_eq(a: T.Cell, b: T.Cell) -> Bool:
  match a b:
    case T.Null{} T.Null{}: True{}
    case T.Boolean{x} T.Boolean{y}: Bool.not(Bool.xor(x, y))
    case T.Signed{ah, al} T.Signed{bh, bl}: U32.is_eq(ah, bh) && U32.is_eq(al, bl)
    case T.Unsigned{ah, al} T.Unsigned{bh, bl}: U32.is_eq(ah, bh) && U32.is_eq(al, bl)
    case T.Float{x} T.Float{y}: U32.is_eq(F32.bits(x), F32.bits(y))
    case T.Double{ah, al} T.Double{bh, bl}: U32.is_eq(ah, bh) && U32.is_eq(al, bl)
    case T.Utf8{x} T.Utf8{y}: String.eq(x, y)
    case T.Bytes{x} T.Bytes{y}: bytes_eq(x, y)
    case _ _: False{}

def row_eq(xs: List<&2, T.Cell>, ys: List<&2, T.Cell>) -> Bool:
  match xs ys:
    case Nil{} Nil{}: True{}
    case x <> xt y <> yt: cell_eq(x, y) && row_eq(xt, yt)
    case _ _: False{}

def rows_eq(xs: T.Rows, ys: T.Rows) -> Bool:
  match xs ys:
    case Nil{} Nil{}: True{}
    case x <> xt y <> yt: row_eq(x, y) && rows_eq(xt, yt)
    case _ _: False{}

def cols_eq(xs: List<&2, T.Column>, ys: List<&2, T.Column>) -> Bool:
  match xs ys:
    case Nil{} Nil{}: True{}
    case T.Column{n1, t1} <> xt T.Column{n2, t2} <> yt:
      String.eq(n1, n2) && String.eq(t1, t2) && cols_eq(xt, yt)
    case _ _: False{}

def tables_eq(a: T.Table, b: T.Table) -> Bool:
  T.Table{ca, ra} = a
  T.Table{cb, rb} = b
  cols_eq(ca, cb) && rows_eq(ra, rb)

def col_types_match(cols: List<&2, T.Column>, want: List<&2, String>) -> Bool:
  match cols want:
    case Nil{} Nil{}: True{}
    case T.Column{_, t} <> cs w <> ws: String.eq(t, w) && col_types_match(cs, ws)
    case _ _: False{}

def table_types_match(t: T.Table, want: List<&2, String>) -> Bool:
  T.Table{cols, _} = t
  col_types_match(cols, want)

def insert_many(n: Nat, +db: DB.Connection) -> IO(Unit):
  match n:
    case 0n: IO.pure(Unit, Unit{})
    case 1n+k:
      do IO<Unit>:
        IO.try(Unit, DB.exec(db, "INSERT INTO log_t VALUES (1, 'payload-entry-for-compaction-test')"))
        insert_many(k, db)

def expect_ebadf(r: Result<&1, &1, U32 & String, Unit>) -> IO(Unit):
  match r:
    case Fail{(9, _)}: IO.pure(Unit, Unit{})
    case _: IO.die(Unit, 1, "expected EBADF (9) on closed connection VACUUM")

def check_vacuum_core(+vac_path: String) -> IO(Unit):
  do IO<Unit>:
    +a : DB.Connection <- IO.try(DB.Connection, DB.open(vac_path))
    +b : DB.Connection <- IO.try(DB.Connection, DB.open(vac_path))
    IO.try(Unit, DB.exec(a, "CREATE TABLE log_t(n INT, note VARCHAR); CREATE TEMP TABLE keep_tmp(k INT); INSERT INTO keep_tmp VALUES (7)"))
    insert_many(12n, a)
    before_sql : U32 <- file_size(vac_path)
    IO.try(Unit, DB.exec(a, "/* compact */ VACUUM;"))
    after_sql : U32 <- file_size(vac_path)
    assert_ok(U32.is_lt(after_sql, before_sql), "SQL VACUUM did not strictly shrink .benddb size")
    counted(a, "SELECT count(*) FROM keep_tmp", 1)
    counted(b, "SELECT sum(n) FROM log_t", 12)
    IO.try(Unit, DB.exec(b, "BEGIN; INSERT INTO log_t VALUES (99, 'stale')"))
    insert_many(6n, a)
    before_api : U32 <- file_size(vac_path)
    IO.try(Unit, DB.vacuum(a))
    after_api : U32 <- file_size(vac_path)
    assert_ok(U32.is_lt(after_api, before_api), "DB.vacuum did not strictly shrink .benddb size")
    conflict : Result<&1, &1, U32 & String, Unit> <- DB.exec(b, "COMMIT")
    expect_conflict(conflict)
    IO.try(Unit, DB.exec(b, "INSERT INTO log_t VALUES (2, 'after-vacuum')"))
    IO.try(Unit, DB.close(a))
    IO.try(Unit, DB.close(b))

def check_vacuum_errors(+vac_path: String) -> IO(Unit):
  do IO<Unit>:
    +c : DB.Connection <- IO.try(DB.Connection, DB.open(vac_path))
    counted(c, "SELECT sum(n) FROM log_t", 20)
    IO.try(Unit, DB.exec(c, "BEGIN; INSERT INTO log_t VALUES (5, 'in-tx')"))
    invalid_command(c, "VACUUM")
    vac_in_tx : Result<&1, &1, U32 & String, Unit> <- DB.vacuum(c)
    expect_command_error(vac_in_tx)
    IO.try(Unit, DB.exec(c, "ROLLBACK"))
    counted(c, "SELECT sum(n) FROM log_t", 20)
    IO.try(Unit, DB.close(c))
    closed_vac : Result<&1, &1, U32 & String, Unit> <- DB.vacuum(c)
    expect_ebadf(closed_vac)

def check_vacuum(+vac_path: String) -> IO(Unit):
  do IO<Unit>:
    check_vacuum_core(vac_path)
    check_vacuum_errors(vac_path)

def all_types_ddl() -> String:
  "CREATE TABLE all_t(c1 TINYINT, c2 SMALLINT, c3 INT, c4 INTEGER, c5 BIGINT, c6 UTINYINT, c7 USMALLINT, c8 UINTEGER, c9 UINT, c10 UBIGINT, c11 FLOAT, c12 REAL, c13 DOUBLE, c14 VARCHAR, c15 TEXT, c16 BOOLEAN, c17 BOOL, c18 BLOB, c19 BYTEA)"

def all_types_canonical() -> List<&2, String>:
  ["TINYINT", "SMALLINT", "INTEGER", "INTEGER", "BIGINT",
   "UTINYINT", "USMALLINT", "UINTEGER", "UINTEGER", "UBIGINT",
   "FLOAT", "FLOAT", "DOUBLE", "VARCHAR", "VARCHAR",
   "BOOLEAN", "BOOLEAN", "BLOB", "BLOB"]

def all_types_blob_row() -> T.Table:
  cols : List<&2, T.Column> = [
    T.Column{"c1", "TINYINT"}, T.Column{"c2", "SMALLINT"}, T.Column{"c3", "INTEGER"},
    T.Column{"c4", "INTEGER"}, T.Column{"c5", "BIGINT"}, T.Column{"c6", "UTINYINT"},
    T.Column{"c7", "USMALLINT"}, T.Column{"c8", "UINTEGER"}, T.Column{"c9", "UINTEGER"},
    T.Column{"c10", "UBIGINT"}, T.Column{"c11", "FLOAT"}, T.Column{"c12", "FLOAT"},
    T.Column{"c13", "DOUBLE"}, T.Column{"c14", "VARCHAR"}, T.Column{"c15", "VARCHAR"},
    T.Column{"c16", "BOOLEAN"}, T.Column{"c17", "BOOLEAN"}, T.Column{"c18", "BLOB"},
    T.Column{"c19", "BLOB"}]
  row : List<&2, T.Cell> = [
    T.int64_neg_u32(10), T.int64_from_u32(300), T.cell_i32(42),
    T.cell_i32(99), T.cell_i64(0, 1000), T.cell_u32(250),
    T.cell_u32(65000), T.cell_u32(400000), T.cell_u32(7),
    T.cell_u64(1, 2), T.cell_f32(1.5), T.cell_f32(0.25),
    T.double_from_u32(12345), T.cell_text("alpha"), T.cell_text("beta"),
    T.cell_bool(True{}), T.cell_bool(False{}), T.cell_blob([1, 2, 3]),
    T.cell_blob([254, 255])]
  T.Table{cols, [row]}

def check_all_types_populate(+db: DB.Connection) -> IO(Unit):
  do IO<Unit>:
    IO.try(Unit, DB.exec(db, all_types_ddl()))
    IO.try(Unit, DB.exec(db, "CREATE TEMP TABLE tmp_alias(u UINT, r REAL, t TEXT, b BOOL, x BYTEA); INSERT INTO tmp_alias VALUES (9, 1.5, 'ok', true, NULL)"))
    IO.try(Unit, DB.exec(db, "INSERT INTO all_t VALUES (-128, -32768, -100, +100, 9223372036854775807, 255, 65535, 4294967295, 7, 18446744073709551615, 1.5, 2.5e-1, 1.5e-3, 'hi', 'yo', true, false, NULL, NULL)"))
    IO.try(Unit, DB.exec(db, "INSERT INTO all_t VALUES (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, .5, 1., 1e5, 'del', 'me', false, true, NULL, NULL)"))
    IO.try(Unit, DB.register(db, "blob_seed", all_types_blob_row()))
    IO.try(Unit, DB.exec(db, "INSERT INTO all_t SELECT * FROM blob_seed"))
    IO.try(Unit, DB.exec(db, "UPDATE all_t SET c1 = 127, c6 = 200, c11 = 3.5, c13 = 1e5 WHERE c3 = -100"))
    IO.try(Unit, DB.exec(db, "DELETE FROM all_t WHERE c3 = 3"))
    invalid_command(db, "INSERT INTO all_t VALUES (128, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 'a', 'b', true, false, NULL, NULL)")
    invalid_command(db, "INSERT INTO all_t VALUES (0, 0, 0, 0, 0, -1, 0, 0, 0, 0, 0, 0, 0, 'a', 'b', true, false, NULL, NULL)")

def check_all_types(+base: String) -> IO(Unit):
  +db_path = base ++ ".alltypes.benddb"
  +ipc_path = base ++ ".alltypes.arrows"
  +pq_path = base ++ ".alltypes.parquet"
  do IO<Unit>:
    +db : DB.Connection <- IO.try(DB.Connection, DB.open(db_path))
    check_all_types_populate(db)
    +before : T.Table <- IO.try(T.Table, DB.query(db, "SELECT * FROM all_t ORDER BY c3 ASC"))
    assert_ok(table_types_match(before, all_types_canonical()), "CREATE TABLE canonical column types mismatch")
    IO.try(Unit, DB.vacuum(db))
    IO.try(Unit, DB.close(db))
    +reopened : DB.Connection <- IO.try(DB.Connection, DB.open(db_path))
    after_db : T.Table <- IO.try(T.Table, DB.query(reopened, "SELECT * FROM all_t ORDER BY c3 ASC"))
    IO.try(Unit, DB.close(reopened))
    assert_ok(tables_eq(before, after_db), "all-types table changed across .benddb + VACUUM reload")
    IO.try(Unit, Arrow.write_table(before, ipc_path))
    after_ipc : T.Table <- IO.try(T.Table, Arrow.read_table(ipc_path))
    assert_ok(tables_eq(before, after_ipc), "all-types table changed across Arrow IPC round-trip")
    IO.try(Unit, Parquet.write_table(before, pq_path))
    after_pq : T.Table <- IO.try(T.Table, Parquet.read_table(pq_path))
    assert_ok(tables_eq(before, after_pq), "all-types table changed across Parquet round-trip")

def check_constraints_enforced(+db: DB.Connection) -> IO(Unit):
  do IO<Unit>:
    # Duplicate PK, NULL PK, NULL NOT NULL, duplicate UNIQUE all rejected with EINVAL
    invalid_command(db, "INSERT INTO accounts(id, email) VALUES (1, 'dup@x')")
    invalid_command(db, "INSERT INTO accounts(id, email) VALUES (NULL, 'nullpk@x')")
    invalid_command(db, "INSERT INTO accounts(id, email) VALUES (99, NULL)")
    invalid_command(db, "INSERT INTO accounts(id, email) VALUES (99, 'alice@x')")
    invalid_command(db, "INSERT INTO accounts(id, email, code) VALUES (99, 'z@x', 100)")
    invalid_command(db, "UPDATE accounts SET email = 'bob@x' WHERE id = 1")
    invalid_command(db, "UPDATE accounts SET email = NULL WHERE id = 1")
    invalid_command(db, "UPDATE accounts SET id = 2 WHERE id = 1")
    # Composite PK & UNIQUE enforcement
    invalid_command(db, "INSERT INTO pairs VALUES (1, 1, 'dup-pk')")
    invalid_command(db, "INSERT INTO pairs VALUES (1, NULL, 'null-pk')")
    invalid_command(db, "INSERT INTO pairs VALUES (9, 9, 'p1')")

def check_constraints_and_defaults(+base: String) -> IO(Unit):
  +db_path = base ++ ".constraints.benddb"
  do IO<Unit>:
    +db : DB.Connection <- IO.try(DB.Connection, DB.open(db_path))
    # Reject malformed constraint definitions
    invalid_command(db, "CREATE TABLE bad_pk(a INT PRIMARY KEY, b INT PRIMARY KEY)")
    invalid_command(db, "CREATE TABLE bad_def(a INT DEFAULT 'oops')")
    invalid_command(db, "CREATE TABLE bad_ref(a INT, UNIQUE (missing))")
    # Valid table with PRIMARY KEY, NOT NULL, UNIQUE, DEFAULT
    IO.try(Unit, DB.exec(db, "CREATE TABLE accounts(id INT PRIMARY KEY, email VARCHAR NOT NULL UNIQUE, role VARCHAR NOT NULL DEFAULT 'member', code INT UNIQUE)"))
    # Column-list INSERT filling DEFAULT 'member' and NULL for code
    IO.try(Unit, DB.exec(db, "INSERT INTO accounts(id, email) VALUES (1, 'alice@x'), (2, 'bob@x')"))
    # Explicit DEFAULT keyword in VALUES and multiple NULLs allowed in UNIQUE column
    IO.try(Unit, DB.exec(db, "INSERT INTO accounts VALUES (3, 'carol@x', DEFAULT, 100)"))
    IO.try(Unit, DB.exec(db, "INSERT INTO accounts(id, email, code) SELECT 4, 'dave@x', 200"))
    # Composite table-level PRIMARY KEY and UNIQUE
    IO.try(Unit, DB.exec(db, "CREATE TABLE pairs(a INT, b INT, tag VARCHAR, PRIMARY KEY (a, b), UNIQUE (tag))"))
    IO.try(Unit, DB.exec(db, "INSERT INTO pairs VALUES (1, 1, 'p1'), (1, 2, NULL), (2, 1, NULL)"))
    counted(db, "SELECT count(*) FROM accounts WHERE role = 'member'", 4)
    check_constraints_enforced(db)
    # Statement-level swap on UNIQUE column + UPDATE SET col = DEFAULT
    IO.try(Unit, DB.exec(db, "UPDATE accounts SET code = CASE WHEN code = 100 THEN 200 WHEN code = 200 THEN 100 ELSE code END"))
    IO.try(Unit, DB.exec(db, "UPDATE accounts SET role = 'admin' WHERE id = 1"))
    counted(db, "SELECT count(*) FROM accounts WHERE role = 'admin'", 1)
    IO.try(Unit, DB.exec(db, "UPDATE accounts SET role = DEFAULT WHERE id = 1"))
    counted(db, "SELECT count(*) FROM accounts WHERE role = 'member'", 4)
    # Close & reopen: verify constraints + defaults persist through BDB4 WAL replay
    IO.try(Unit, DB.close(db))
    +re1 : DB.Connection <- IO.try(DB.Connection, DB.open(db_path))
    check_constraints_enforced(re1)
    IO.try(Unit, DB.exec(re1, "INSERT INTO accounts(id, email) VALUES (5, 'eve@x')"))
    counted(re1, "SELECT count(*) FROM accounts WHERE role = 'member'", 5)
    # VACUUM -> close & reopen: verify constraints + defaults persist through BDB5 compact checkpoint!
    IO.try(Unit, DB.vacuum(re1))
    IO.try(Unit, DB.close(re1))
    +re2 : DB.Connection <- IO.try(DB.Connection, DB.open(db_path))
    check_constraints_enforced(re2)
    IO.try(Unit, DB.exec(re2, "INSERT INTO accounts(id, email) VALUES (6, 'frank@x')"))
    counted(re2, "SELECT count(*) FROM accounts WHERE role = 'member'", 6)
    # WITH CTE + JOIN + HAVING via DB.query
    counted(re2, "WITH admins AS (SELECT id FROM accounts WHERE id <= 3) SELECT count(*) FROM accounts a JOIN admins x ON a.id = x.id", 3)
    IO.try(Unit, DB.close(re2))

def run(args: List<String>) -> IO(Unit):
  match args:
    case _ <> +path <> Nil{}:
      do IO<Unit>:
        check_file(path)
        check_readonly(path ++ ".ro")
        check_concurrent(path ++ ".conc")
        check_vacuum(path ++ ".vac")
        check_all_types(path)
        check_constraints_and_defaults(path)
        check_memory()
        IO.print("Database sessions and persistence passed")
    case _: IO.die(Unit, 2, "Usage: database NEW_DATABASE_PATH")

def main() -> IO(Unit):
  do IO<Unit>:
    args : List<String> <- IO.args()
    run(args)
