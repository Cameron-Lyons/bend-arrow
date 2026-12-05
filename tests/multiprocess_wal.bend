import Base
import ../src/db.bend as DB
import ../src/table.bend as T
import ../src/file_bytes.bend as F

def assert(ok: Bool, msg: String) -> IO(Unit):
  match ok:
    case True{}: IO.pure(Unit, Unit{})
    case False{}: IO.die(Unit, 1, msg)

def parse_u32_go(s: String, acc: U32) -> U32:
  match s:
    case SNil{}: acc
    case SCon{Chr{+c}, rest}:
      parse_u32_go(rest, ((acc * 10 : U32) + (c - 48 : U32) : U32))

def parse_u32(s: String) -> U32:
  parse_u32_go(s, 0)

def check_retry_err(is_again: Bool, code: U32, msg: String, retry: Unit -> IO(Unit)) -> IO(Unit):
  match is_again:
    case True{}:
      do IO<Unit>:
        IO.sleep(1)
        retry(Unit{})
    case False{}: IO.die(Unit, 1, "worker DB.exec error (" ++ U32.show(code) ++ "): " ++ msg)

def handle_exec(r: F.Outcome(Unit), retry: Unit -> IO(Unit)) -> IO(Unit):
  match r:
    case Done{_}: IO.pure(Unit, Unit{})
    case Fail{Tuple{+code, msg}}:
      check_retry_err(U32.is_eq(code, T.err_again()), code, msg, retry)

def exec_with_retry(fuel: Nat, +db: DB.Connection, +sql: String) -> IO(Unit):
  match fuel:
    case 0n: IO.die(Unit, 1, "worker exceeded retry limit on EAGAIN conflicts")
    case Succ{f}:
      do IO<Unit>:
        r : F.Outcome(Unit) <- DB.exec(db, sql)
        handle_exec(r, _ => exec_with_retry(f, db, sql))

def worker_loop(left: Nat, +i: U32, +wid: U32, +db: DB.Connection) -> IO(Unit):
  match left:
    case 0n: IO.pure(Unit, Unit{})
    case Succ{k}:
      row_id : U32 = (((wid * 1000 : U32) + i : U32) : U32)
      sql : String = "INSERT INTO mp_log(id, worker) VALUES (" ++ U32.show(row_id) ++ ", " ++ U32.show(wid) ++ ")"
      do IO<Unit>:
        exec_with_retry(500n, db, sql)
        worker_loop(k, U32.inc(i), wid, db)

def run_worker(path: String, wid_str: String, count_str: String) -> IO(Unit):
  +wid : U32 = parse_u32(wid_str)
  count : U32 = parse_u32(count_str)
  do IO<Unit>:
    +db : DB.Connection <- IO.try(DB.Connection, DB.open(path))
    worker_loop(U32.to_nat(count), 1, wid, db)
    IO.try(Unit, DB.close(db))

def check_exit_zero(ok: Bool, status: U32, out: String, err: String) -> IO(U32):
  match ok:
    case True{}: IO.pure(U32, 0)
    case False{}: IO.die(U32, 1, "child worker exited " ++ U32.show(status) ++ ": " ++ out ++ err)

def proc_exit_code(r: Result<&1, &1, U32 & String, U32 & (String & String)>) -> IO(U32):
  match r:
    case Fail{Tuple{code, msg}}: IO.die(U32, 1, "Process.run failed (" ++ U32.show(code) ++ "): " ++ msg)
    case Done{Tuple{+status, Tuple{out, err}}}: check_exit_zero(U32.is_zero(status), status, out, err)

def spawn_worker(self: String, path: String, wid: String, count: String) -> IO(U32):
  do IO<U32>:
    r : Result<&1, &1, U32 & String, U32 & (String & String)> <- Process.run(self, ["worker", path, wid, count], "", 16384, 60000)
    proc_exit_code(r)

def check_worker_done(v: Maybe<&1, U32>) -> IO(Unit):
  match v:
    case Some{n}: assert(U32.is_zero(n), "worker task returned non-zero")
    case None{}: IO.die(Unit, 1, "worker channel closed unexpectedly")

def wait_worker(ch: Chan(U32)) -> IO(Unit):
  do IO<Unit>:
    v : Maybe<&1, U32> <- Chan.recv(U32, ch)
    check_worker_done(v)

def scalar_eq(t: T.Table, want: U32) -> Bool:
  match t:
    case T.Table{_, (T.Signed{0, v} <> Nil{}) <> Nil{}}: U32.is_eq(v, want)
    case _: False{}

def signed_eq(c: T.Cell, want: U32) -> Bool:
  match c:
    case T.Signed{0, v}: U32.is_eq(v, want)
    case _: False{}

def three_groups_eq(t: T.Table) -> Bool:
  match t:
    case T.Table{_, (w1 <> c1 <> Nil{}) <> (w2 <> c2 <> Nil{}) <> (w3 <> c3 <> Nil{}) <> Nil{}}:
      signed_eq(w1, 1) && signed_eq(c1, 15)
        && signed_eq(w2, 2) && signed_eq(c2, 15)
        && signed_eq(w3, 3) && signed_eq(c3, 15)
    case _: False{}

def expect_inval(r: F.Outcome(Unit), msg: String) -> IO(Unit):
  match r:
    case Fail{Tuple{code, _}}: assert(U32.is_eq(code, T.err_inval()), msg)
    case Done{_}: IO.die(Unit, 1, msg)

def run_coordinator(+self: String, +path: String) -> IO(Unit):
  do IO<Unit>:
    +init : DB.Connection <- IO.try(DB.Connection, DB.open(path))
    IO.try(Unit, DB.exec(init, "CREATE TABLE mp_log(id INT PRIMARY KEY, worker INT NOT NULL, tag VARCHAR NOT NULL DEFAULT 'mp')"))
    IO.try(Unit, DB.close(init))
    # Spawn 3 separate OS processes writing concurrently to the same .benddb file.
    c1 : Chan(U32) <- IO.fork(U32, spawn_worker(self, path, "1", "15"))
    c2 : Chan(U32) <- IO.fork(U32, spawn_worker(self, path, "2", "15"))
    c3 : Chan(U32) <- IO.fork(U32, spawn_worker(self, path, "3", "15"))
    wait_worker(c1)
    wait_worker(c2)
    wait_worker(c3)
    # Open fresh and verify zero corruption, zero lost commits, and full integrity.
    +vdb : DB.Connection <- IO.try(DB.Connection, DB.open(path))
    cnt : T.Table <- IO.try(T.Table, DB.query(vdb, "SELECT count(*) FROM mp_log"))
    assert(scalar_eq(cnt, 45), "expected exactly 45 rows across 3 concurrent OS writers")
    tot : T.Table <- IO.try(T.Table, DB.query(vdb, "SELECT sum(worker) FROM mp_log"))
    assert(scalar_eq(tot, 90), "expected worker sum = 90 across 3 concurrent OS writers")
    grp : T.Table <- IO.try(T.Table, DB.query(vdb, "SELECT worker, count(*) AS cnt FROM mp_log GROUP BY worker HAVING count(*) = 15 ORDER BY worker ASC"))
    assert(three_groups_eq(grp), "per-worker committed counts mismatch")
    tags : T.Table <- IO.try(T.Table, DB.query(vdb, "SELECT count(*) FROM mp_log WHERE tag = 'mp'"))
    assert(scalar_eq(tags, 45), "DEFAULT tag missing after concurrent OS commits")
    IO.try(Unit, DB.vacuum(vdb))
    IO.try(Unit, DB.close(vdb))
    # Reopen post-VACUUM and verify rows + PRIMARY KEY persistence.
    +post : DB.Connection <- IO.try(DB.Connection, DB.open(path))
    cnt2 : T.Table <- IO.try(T.Table, DB.query(post, "SELECT count(*) FROM mp_log"))
    assert(scalar_eq(cnt2, 45), "row count changed after VACUUM")
    dup : F.Outcome(Unit) <- DB.exec(post, "INSERT INTO mp_log(id, worker) VALUES (1001, 1)")
    expect_inval(dup, "PRIMARY KEY constraint lost after multi-process VACUUM")
    IO.try(Unit, DB.close(post))
    IO.print("Multi-process concurrent WAL test passed")

def dispatch(args: List<String>) -> IO(Unit):
  match args:
    case _ <> "worker" <> path <> wid <> cnt <> Nil{}: run_worker(path, wid, cnt)
    case self <> path <> Nil{}: run_coordinator(self, path)
    case _: IO.die(Unit, 2, "Usage: mp-wal DB_PATH")

def main() -> IO(Unit):
  do IO<Unit>:
    args : List<String> <- IO.args()
    dispatch(args)
