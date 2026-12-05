import Base
import ../src/table.bend as T
import ../src/file_bytes.bend as F
import ../src/ipc_read.bend as IpcR
import ../src/ipc_write.bend as IpcW
import ../src/parquet_read.bend as PqR
import ../src/parquet_write.bend as PqW
import ../src/sql.bend as SQL
import ../src/db.bend as DB

# Lightweight benchmark suite measuring Parquet (Uncompressed/Snappy/GZIP/ZSTD),
# Arrow IPC (Stream/File), SQL (CTE + JOIN + CASE + GROUP BY + HAVING), and
# crash-safe incremental WAL commits (with POSIX fsync + flock) + VACUUM.

def pure_try(-A: Type, r: F.Outcome(A)) -> IO(A):
  match r:
    case Done{x}: IO.pure(A, x)
    case Fail{Tuple{code, msg}}: IO.die(A, 1, "benchmark error (" ++ U32.show(code) ++ "): " ++ msg)

def dept_for(+i: U32) -> String:
  +m = (i % 4 : U32)
  Bool.pick(String, U32.is_zero(m), "engineering",
    Bool.pick(String, U32.is_eq(m, 1), "research",
      Bool.pick(String, U32.is_eq(m, 2), "operations", "product")))

def tag_for(+i: U32) -> String:
  "item-" ++ U32.show((i % 16 : U32)) ++ "-payload"

def make_rows_go(left: Nat, +i: U32, acc: T.Rows) -> T.Rows:
  match left:
    case 0n: List.reverse(&2, List<&2, T.Cell>, acc)
    case Succ{k}:
      row : List<&2, T.Cell> = [
        T.Signed{0, i},
        T.Utf8{dept_for(i)},
        T.Signed{0, ((i * 7 : U32) % 100 : U32)},
        T.Boolean{U32.is_zero((i .&. 1 : U32))},
        T.Utf8{tag_for(i)}
      ]
      make_rows_go(k, U32.inc(i), row <> acc)

def bench_table(n: Nat) -> T.Table:
  cols : List<&2, T.Column> = [
    T.Column{"id", "INTEGER"},
    T.Column{"dept", "VARCHAR"},
    T.Column{"score", "INTEGER"},
    T.Column{"active", "BOOLEAN"},
    T.Column{"tag", "VARCHAR"}
  ]
  T.Table{cols, make_rows_go(n, 1, Nil{})}

def dept_table() -> T.Table:
  cols : List<&2, T.Column> = [T.Column{"dept", "VARCHAR"}, T.Column{"region", "VARCHAR"}]
  rows : T.Rows = [
    [T.Utf8{"engineering"}, T.Utf8{"west"}],
    [T.Utf8{"research"}, T.Utf8{"west"}],
    [T.Utf8{"operations"}, T.Utf8{"east"}],
    [T.Utf8{"product"}, T.Utf8{"east"}]
  ]
  T.Table{cols, rows}

def elapsed_ms(t0: Nat, t1: Nat) -> U32:
  ((U32.from_nat(t1) - U32.from_nat(t0) : U32) : U32)

def ops_per_sec(+ops: U32, +ms: U32) -> U32:
  safe_ms : U32 = Bool.pick(U32, U32.is_zero(ms), 1, ms)
  (((ops * 1000 : U32) / safe_ms : U32) : U32)

def report(label: String, +iters: U32, +ms: U32, +bytes: U32) -> IO(Unit):
  rate : U32 = ops_per_sec(iters, ms)
  IO.print(label ++ ": " ++ U32.show(iters) ++ " ops in " ++ U32.show(ms) ++ " ms (" ++ U32.show(rate) ++ " ops/s, " ++ U32.show(bytes) ++ " B)")

def loop_pq(n: Nat, +t: T.Table, +codec: PqW.Codec, last_sz: U32) -> IO(U32):
  match n:
    case 0n: IO.pure(U32, last_sz)
    case Succ{k}:
      do IO<U32>:
        +bs : F.Bytes <- pure_try(F.Bytes, PqW.encode_with(t, codec))
        _ : T.Table <- pure_try(T.Table, PqR.decode(bs))
        loop_pq(k, t, codec, U32.from_nat(List.length(&2, U32, bs)))

def bench_parquet(label: String, +iters: Nat, t: T.Table, codec: PqW.Codec) -> IO(Unit):
  do IO<Unit>:
    t0 : Nat <- IO.now()
    sz : U32 <- loop_pq(iters, t, codec, 0)
    t1 : Nat <- IO.now()
    report(label, U32.from_nat(iters), elapsed_ms(t0, t1), sz)

def loop_ipc_stream(n: Nat, +t: T.Table, last_sz: U32) -> IO(U32):
  match n:
    case 0n: IO.pure(U32, last_sz)
    case Succ{k}:
      do IO<U32>:
        +bs : F.Bytes <- pure_try(F.Bytes, IpcW.encode(t))
        _ : T.Table <- pure_try(T.Table, IpcR.decode(bs))
        loop_ipc_stream(k, t, U32.from_nat(List.length(&2, U32, bs)))

def loop_ipc_file(n: Nat, +t: T.Table, last_sz: U32) -> IO(U32):
  match n:
    case 0n: IO.pure(U32, last_sz)
    case Succ{k}:
      do IO<U32>:
        +bs : F.Bytes <- pure_try(F.Bytes, IpcW.encode_file(t))
        _ : T.Table <- pure_try(T.Table, IpcR.decode_file(bs))
        loop_ipc_file(k, t, U32.from_nat(List.length(&2, U32, bs)))

def bench_ipc(+t: T.Table) -> IO(Unit):
  do IO<Unit>:
    t0 : Nat <- IO.now()
    s1 : U32 <- loop_ipc_stream(20n, t, 0)
    t1 : Nat <- IO.now()
    report("Arrow IPC stream R/W (200 rows)", 20, elapsed_ms(t0, t1), s1)
    t2 : Nat <- IO.now()
    s2 : U32 <- loop_ipc_file(20n, t, 0)
    t3 : Nat <- IO.now()
    report("Arrow IPC file   R/W (200 rows)", 20, elapsed_ms(t2, t3), s2)

def loop_sql(n: Nat, +q: String, +env: List<&2, SQL.Entry>) -> IO(Unit):
  match n:
    case 0n: IO.pure(Unit, Unit{})
    case Succ{k}:
      do IO<Unit>:
        _ : T.Table <- pure_try(T.Table, SQL.query(q, env))
        loop_sql(k, q, env)

def bench_sql(t: T.Table) -> IO(Unit):
  +env : List<&2, SQL.Entry> = [SQL.Entry{"items", t}, SQL.Entry{"depts", dept_table()}]
  +q : String = "WITH active_items AS (SELECT id, dept, score FROM items WHERE active = true AND score BETWEEN 10 AND 90) SELECT d.region, count(*) AS cnt, sum(a.score) AS total FROM active_items a INNER JOIN depts d ON a.dept = d.dept GROUP BY d.region HAVING count(*) > 5 ORDER BY total DESC"
  do IO<Unit>:
    t0 : Nat <- IO.now()
    loop_sql(25n, q, env)
    t1 : Nat <- IO.now()
    report("SQL CTE+JOIN+GROUP+HAVING (200 rows)", 25, elapsed_ms(t0, t1), 0)

def wal_insert_loop(n: Nat, +i: U32, +db: DB.Connection) -> IO(Unit):
  match n:
    case 0n: IO.pure(Unit, Unit{})
    case Succ{k}:
      sql : String = "INSERT INTO bench(id, name) VALUES (" ++ U32.show(i) ++ ", 'row-" ++ U32.show(i) ++ "')"
      do IO<Unit>:
        IO.try(Unit, DB.exec(db, sql))
        wal_insert_loop(k, U32.inc(i), db)

def bench_wal(+path: String) -> IO(Unit):
  do IO<Unit>:
    +db : DB.Connection <- IO.try(DB.Connection, DB.open(path))
    IO.try(Unit, DB.exec(db, "CREATE TABLE bench(id INT PRIMARY KEY, name VARCHAR NOT NULL)"))
    t0 : Nat <- IO.now()
    wal_insert_loop(30n, 1, db)
    t1 : Nat <- IO.now()
    raw_bs : F.Bytes <- IO.try(F.Bytes, F.read(path))
    report("WAL BDB4 fsync commits", 30, elapsed_ms(t0, t1), U32.from_nat(List.length(&2, U32, raw_bs)))
    t2 : Nat <- IO.now()
    IO.try(Unit, DB.vacuum(db))
    t3 : Nat <- IO.now()
    vac_bs : F.Bytes <- IO.try(F.Bytes, F.read(path))
    report("WAL VACUUM BDB5 compact", 1, elapsed_ms(t2, t3), U32.from_nat(List.length(&2, U32, vac_bs)))
    IO.try(Unit, DB.close(db))

def run_wal_opt(args: List<String>) -> IO(Unit):
  match args:
    case _ <> path <> Nil{}: bench_wal(path)
    case _: IO.print("(Pass a fresh .benddb path as argv[1] to also benchmark WAL commits + VACUUM)")

def main() -> IO(Unit):
  +t : T.Table = bench_table(200n)
  do IO<Unit>:
    IO.print("=== bend-arrow 1.0.0 benchmarks ===")
    bench_parquet("Parquet Uncompressed R/W (200 rows)", 10n, t, PqW.Uncompressed{})
    bench_parquet("Parquet Snappy       R/W (200 rows)", 10n, t, PqW.Snappy{})
    bench_parquet("Parquet GZIP         R/W (200 rows)", 5n, t, PqW.Gzip{})
    bench_parquet("Parquet ZSTD         R/W (200 rows)", 5n, t, PqW.Zstd{})
    bench_ipc(t)
    bench_sql(t)
    args : List<String> <- IO.args()
    run_wal_opt(args)
    IO.print("Benchmarks complete")
