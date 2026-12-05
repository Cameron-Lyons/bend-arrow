import Base
import ../src/db.bend as DB
import ../src/table.bend as T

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
    counted(m1, "SELECT sum(n) FROM mem_only", 11)
    hidden2 : Result<&1, &1, (U32 & String), T.Table> <- DB.query(m2, "SELECT * FROM mem_only")
    expect_failure(hidden2, ":memory: table visible in another :memory: connection")
    IO.try(Unit, DB.close(m1))
    IO.try(Unit, DB.close(m2))

def run(args: List<String>) -> IO(Unit):
  match args:
    case _ <> +path <> Nil{}:
      do IO<Unit>:
        check_file(path)
        check_readonly(path ++ ".ro")
        check_concurrent(path ++ ".conc")
        check_memory()
        IO.print("Database sessions and persistence passed")
    case _: IO.die(Unit, 2, "Usage: database NEW_DATABASE_PATH")

def main() -> IO(Unit):
  do IO<Unit>:
    args : List<String> <- IO.args()
    run(args)
