import Base
import ../src/store.bend as S
import ../src/store_codec.bend as SC
import ../src/catalog_meta.bend as CM
import ../src/sql.bend as SQL
import ../src/table.bend as T
import ../src/file_bytes.bend as F
import ../src/db.bend as DB
import ../src/catalog.bend as C

def initial() -> S.Cursor:
  SC.initial_cursor()

def inspect(bytes: F.Bytes, id: S.Id) -> F.Outcome(S.Scan):
  do Result<&1, &1, (U32 & String), S.Scan>:
    c : S.Cursor <- S.scan(bytes, initial(), id)
    S.latest(c)

def payload(r: F.Outcome(S.Scan), rev: U32, x: U32) -> Bool:
  match r:
    case Done{SC.Scan{r, SC.BaseIpc{h <> Nil{}}, Nil{}, True{}, _}}: U32.is_eq(r, rev) && U32.is_eq(h, x)
    case _: False{}

def failed(r: F.Outcome(S.Scan)) -> Bool:
  match r:
    case Fail{_}: True{}
    case _: False{}

def assert(ok: Bool, message: String) -> IO(Unit):
  match ok:
    case True{}: IO.pure(Unit, Unit{})
    case False{}: IO.die(Unit, 1, message)

def incomplete(bs: F.Bytes) -> F.Bytes:
  List.take(&2, U32, bs, 20n)

def bad_checksum(bs: F.Bytes) -> F.Bytes:
  match bs:
    case prefix <> a <> b <> c <> d <> e <> f <> g <> h <> i <> t:
      prefix <> a <> b <> c <> d <> e <> f <> g <> h <> U32.xor(i, 1) <> t
    case _: Nil{}

def empty_scan(r: F.Outcome(S.Scan)) -> Bool:
  match r:
    case Done{SC.Scan{0, SC.BaseEmpty{}, Nil{}, False{}, _}}: True{}
    case _: False{}

# Exercise every read boundary, including the middle of an escaped marker.
def split_scan(+prefix: F.Bytes, +suffix: F.Bytes, +wanted: S.Id) -> F.Outcome(S.Scan):
  do Result<&1, &1, U32 & String, S.Scan>:
    first : S.Cursor <- S.scan(prefix, initial(), wanted)
    second : S.Cursor <- S.scan(suffix, first, wanted)
    S.latest(second)

def check_boundary(prefix: F.Bytes, suffix: F.Bytes, wanted: S.Id) -> IO(Unit):
  assert(payload(split_scan(prefix, suffix, wanted), 2, 255), "read boundary changed the committed snapshot")

def check_boundaries(suffix: F.Bytes, +reversed: F.Bytes, +wanted: S.Id) -> IO(Unit):
  match suffix:
    case Nil{}: check_boundary(List.reverse(&2, U32, reversed), Nil{}, wanted)
    case +h <> +rest:
      do IO<Unit>:
        check_boundary(List.reverse(&2, U32, reversed), h <> rest, wanted)
        check_boundaries(rest, h <> reversed, wanted)

# Every proper prefix of the next append must leave the prior commit intact;
# a subsequent complete append must still be able to recover that revision.
def check_interruptions(suffix: F.Bytes, +reversed: F.Bytes, +first: F.Bytes, +next: F.Bytes, +a: S.Id, +b: S.Id) -> IO(Unit):
  match suffix:
    case Nil{}: IO.pure(Unit, Unit{})
    case h <> rest:
      +prefix = List.reverse(&2, U32, reversed)
      do IO<Unit>:
        assert(payload(inspect(List.append(&2, U32, first, prefix), a), 1, 253), "partial append changed the prior commit")
        assert(payload(inspect(List.concat(&2, U32, [first, prefix, next]), b), 2, 255), "partial append prevented the next commit")
        check_interruptions(rest, h <> reversed, first, next, a, b)

def check_checkpoint_scan() -> IO(Unit):
  +a : S.Id = SC.Id{11, 22}
  +b : S.Id = SC.Id{33, 44}
  +cp = S.checkpoint(5, a, [255])
  +next = S.record(5, b, [254])
  +stale = S.record(1, b, [10])
  +stray_cp = S.checkpoint(99, b, [20])
  do IO<Unit>:
    assert(payload(inspect(cp, a), 5, 255), "BDB3 checkpoint failed to set target revision")
    assert(payload(inspect(List.append(&2, U32, cp, next), b), 6, 254), "BDB2 append after BDB3 checkpoint failed")
    assert(payload(inspect(List.concat(&2, U32, [cp, stale, stray_cp, next]), b), 6, 254), "stale BDB2 or stray BDB3 corrupted checkpoint scan")
    assert(empty_scan(inspect(bad_checksum(cp), a)), "bad BDB3 checksum was accepted")

def nat_eq_go(a: Nat, b: Nat) -> Bool:
  match a b:
    case 0n 0n: True{}
    case Succ{x} Succ{y}: nat_eq_go(x, y)
    case _ _: False{}

def sum_first_col(rows: T.Rows, acc: U32) -> U32:
  match rows:
    case Nil{}: acc
    case (T.Signed{0, v} <> _) <> rest: sum_first_col(rest, (acc + v : U32))
    case _ <> rest: sum_first_col(rest, acc)

def loaded_row_count(r: F.Outcome(SC.Loaded), want_rev: U32, want_rows: Nat, want_sum: U32) -> Bool:
  match r:
    case Done{SC.Loaded{rev, SC.CatalogState{SQL.Entry{_, T.Table{_, +rows}} <> Nil{}, _}}}:
      U32.is_eq(rev, want_rev)
        && nat_eq_go(List.length(&2, List<&2, T.Cell>, rows), want_rows)
        && U32.is_eq(sum_first_col(rows, 0), want_sum)
    case _: False{}

def check_rich_list(xs: List<&2, T.Cell>) -> Bool:
  match xs:
    case T.Signed{a0, b0} <> T.Null{} <> T.Signed{a2, b2} <> Nil{}:
      U32.is_eq(a0, 0) && U32.is_eq(b0, 1) && U32.is_eq(a2, 0) && U32.is_eq(b2, 3)
    case _: False{}

def check_rich_struct(fs: List<&2, T.Cell>) -> Bool:
  match fs:
    case T.Signed{a0, b0} <> T.Utf8{s1} <> Nil{}:
      U32.is_eq(a0, 0) && U32.is_eq(b0, 7) && String.eq(s1, "ok")
    case _: False{}

def check_rich_map(es: List<&2, T.MapEntry>) -> Bool:
  match es:
    case Tuple{T.Utf8{k}, T.Signed{a, b}} <> Nil{}:
      String.eq(k, "k") && U32.is_eq(a, 0) && U32.is_eq(b, 9)
    case _: False{}

def check_rich_row(row: List<&2, T.Cell>) -> Bool:
  match row:
    case T.Date32{d} <> T.Timestamp{th, tl} <> T.Decimal128{a, b, c, e} <> T.ListVal{xs} <> T.StructVal{fs} <> T.MapVal{es} <> Nil{}:
      U32.is_eq(d, 19000) && U32.is_eq(th, 0) && U32.is_eq(tl, 1234567)
        && U32.is_eq(a, 0) && U32.is_eq(b, 0) && U32.is_eq(c, 0) && U32.is_eq(e, 4299)
        && check_rich_list(xs) && check_rich_struct(fs) && check_rich_map(es)
    case _: False{}

def check_rich_nn(nn: List<&2, Bool>) -> Bool:
  match nn:
    case True{} <> _: True{}
    case _: False{}

def check_rich_def(defs: List<&2, Maybe<&2, T.Cell>>) -> Bool:
  match defs:
    case Some{T.Date32{d}} <> _: U32.is_eq(d, 1)
    case _: False{}

def check_rich_uniqs(uniqs: List<&2, List<&2, Nat>>) -> Bool:
  match uniqs:
    case (0n <> Nil{}) <> Nil{}: True{}
    case _: False{}

def check_rich_pk(pk: Maybe<&2, List<&2, Nat>>) -> Bool:
  match pk:
    case Some{0n <> Nil{}}: True{}
    case _: False{}

def check_rich_meta(ms: CM.MetaList) -> Bool:
  match ms:
    case CM.TableMeta{name, CM.TableConstraints{nn, defs, uniqs, pk}} <> Nil{}:
      String.eq(name, "rich") && check_rich_nn(nn) && check_rich_def(defs) && check_rich_uniqs(uniqs) && check_rich_pk(pk)
    case _: False{}

def check_rich_entries(entries: S.Entries) -> Bool:
  match entries:
    case SQL.Entry{name, T.Table{_, row <> Nil{}}} <> Nil{}:
      String.eq(name, "rich") && check_rich_row(row)
    case _: False{}

def check_rich_loaded(ld: SC.Loaded) -> Bool:
  match ld:
    case SC.Loaded{rev, SC.CatalogState{entries, metas}}:
      U32.is_eq(rev, 4) && check_rich_entries(entries) && check_rich_meta(metas)

def check_bdb4_trunc_prefixes(suffix: F.Bytes, +rev_pref: F.Bytes, +f1: F.Bytes, +f2: F.Bytes) -> IO(Unit):
  match suffix:
    case Nil{}: IO.pure(Unit, Unit{})
    case h <> rest:
      +pref = List.reverse(&2, U32, rev_pref)
      do IO<Unit>:
        assert(loaded_row_count(SC.decode_file(List.append(&2, U32, f1, pref)), 1, 2n, 30), "truncated BDB4 tail corrupted prior rev")
        assert(loaded_row_count(SC.decode_file(List.concat(&2, U32, [f1, pref, f2])), 2, 3n, 60), "truncated BDB4 tail blocked subsequent commit")
        check_bdb4_trunc_prefixes(rest, h <> rev_pref, f1, f2)

def pure_try(-A: Type, r: F.Outcome(A)) -> IO(A):
  match r:
    case Done{x}: IO.pure(A, x)
    case Fail{Tuple{code, msg}}: IO.die(A, 1, "store test error (" ++ U32.show(code) ++ "): " ++ msg)

def check_bdb4_and_compact() -> IO(Unit):
  cols : List<&2, T.Column> = [T.Column{"id", "INTEGER"}, T.Column{"v", "VARCHAR"}]
  con : CM.TableConstraints = CM.TableConstraints{[True{}, False{}], [None{}, Some{T.Utf8{"def"}}], [[1n]], Some{[0n]}}
  ops1 : CM.Deltas = [CM.DeltaCreate{"items", cols, con, [[T.Signed{0, 10}, T.Utf8{"a"}], [T.Signed{0, 20}, T.Utf8{"b"}]]}]
  ops2 : CM.Deltas = [CM.DeltaInsert{"items", [[T.Signed{0, 30}, T.Utf8{"c"}]]}]
  all_cols : List<&2, T.Column> = [
    T.Column{"d", "DATE"},
    T.Column{"ts", "TIMESTAMP(us)"},
    T.Column{"dec", "DECIMAL(10,2)"},
    T.Column{"xs", "LIST<INTEGER>"},
    T.Column{"st", "STRUCT<a:INTEGER,b:VARCHAR>"},
    T.Column{"mp", "MAP<VARCHAR,INTEGER>"}
  ]
  all_row : List<&2, T.Cell> = [
    T.Date32{19000},
    T.Timestamp{0, 1234567},
    T.Decimal128{0, 0, 0, 4299},
    T.ListVal{[T.Signed{0, 1}, T.Null{}, T.Signed{0, 3}]},
    T.StructVal{[T.Signed{0, 7}, T.Utf8{"ok"}]},
    T.MapVal{[(T.Utf8{"k"}, T.Signed{0, 9})]}
  ]
  entries : S.Entries = [SQL.Entry{"rich", T.Table{all_cols, [all_row]}}]
  metas : CM.MetaList = [CM.TableMeta{"rich", CM.TableConstraints{[True{}, False{}, False{}, False{}, False{}, False{}], [Some{T.Date32{1}}, None{}, None{}, None{}, None{}, None{}], [[0n]], Some{[0n]}}}]
  do IO<Unit>:
    p1 : F.Bytes <- pure_try(F.Bytes, SC.encode_deltas(ops1))
    p2 : F.Bytes <- pure_try(F.Bytes, SC.encode_deltas(ops2))
    +f1 : F.Bytes = S.delta_frame(0, SC.Id{101, 202}, p1)
    +f2 : F.Bytes = S.delta_frame(1, SC.Id{303, 404}, p2)
    check_bdb4_trunc_prefixes(f2, Nil{}, f1, f2)
    cp_bytes : F.Bytes <- pure_try(F.Bytes, SC.encode_catalog_compact(entries, metas))
    cp_frame : F.Bytes = S.compact_checkpoint(4, SC.Id{9, 10}, cp_bytes)
    ld : SC.Loaded <- pure_try(SC.Loaded, SC.decode_file(cp_frame))
    assert(check_rich_loaded(ld), "BDB5 compact checkpoint all-types/constraints round-trip failed")

def check_scan() -> IO(Unit):
  +a : S.Id = SC.Id{10, 20}
  +b : S.Id = SC.Id{30, 40}
  +first = S.record(0, a, [253])
  +second = S.record(1, b, [255])
  # The competing writer's remaining bytes can follow a completed record.
  # Separately, a mixed frame with a valid-looking header has a bad checksum.
  together = List.concat(&2, U32, [first, incomplete(S.record(1, a, [254])), second, [1, 253, 1, 254]])
  mixed = List.concat(&2, U32, [first, bad_checksum(second), S.record(1, b, [254])])
  do IO<Unit>:
    check_boundaries(List.append(&2, U32, first, second), Nil{}, b)
    check_interruptions(second, Nil{}, first, second, a, b)
    assert(payload(inspect(together, b), 2, 255), "orphaned suffix hid the second commit")
    assert(payload(inspect(mixed, b), 2, 254), "damaged frame consumed a revision")
    assert(payload(inspect(List.append(&2, U32, first, incomplete(second)), a), 1, 253), "incomplete record replaced committed data")
    assert(payload(inspect(List.append(&2, U32, second, first), a), 1, 253), "stale base changed selected revision")
    assert(empty_scan(inspect(List.concat(&2, U32, [incomplete(first), [255, 2, 254, 3, 254]]), a)), "two interrupted first appends prevented recovery")
    assert(failed(inspect([255, 216, 255, 224, 32], a)), "accepted a foreign binary file")
    assert(failed(inspect([68, 117, 99, 107], a)), "accepted an unrelated file")
    check_checkpoint_scan()
    check_bdb4_and_compact()

def saved(c: S.Commit) -> Bool:
  match c:
    case S.Saved{}: True{}
    case _: False{}

def stayed(r: F.Outcome(S.Snapshot)) -> Bool:
  match r:
    case Done{SC.Snapshot{1, Nil{}}}: True{}
    case _: False{}

def kept_transaction(step: DB.Step) -> Bool:
  match step:
    case DB.Step{DB.Session{_, _, _, Some{DB.Transaction{_, True{}, _}}}, Fail{_}}: True{}
    case _: False{}

def confirmed(step: DB.Step) -> Bool:
  match step:
    case DB.Step{DB.Session{_, 1, _, None{}}, Done{_}}: True{}
    case _: False{}

def blocked_retry(step: DB.Step) -> Bool:
  match step:
    case DB.Step{DB.Session{_, _, _, Some{DB.AwaitingCommit{_, _, _, _}}}, Fail{(115, _)}}: True{}
    case _: False{}

def check_session(+path: String, nonce: S.Id) -> IO(Unit):
  +empty : C.Catalog = C.empty()
  # The database path is a regular file. An append beneath it always fails
  # before writing, leaving an explicit transaction available for retry.
  tx : DB.Session = DB.Session{Some{path ++ "/child"}, 0, empty, Some{DB.Transaction{empty, True{}, Nil{}}}}
  +pending : DB.Session = DB.Session{Some{path}, 0, empty, Some{DB.AwaitingCommit{empty, nonce, False{}, Nil{}}}}
  do IO<Unit>:
    step : DB.Step <- DB.finish(tx, True{})
    assert(kept_transaction(step), "pre-write error discarded explicit transaction")
    step : DB.Step <- DB.execute("INSERT INTO t VALUES (1)", pending)
    assert(blocked_retry(step), "uncertain commit allowed an INSERT retry")
    step : DB.Step <- DB.execute("COMMIT", pending)
    assert(confirmed(step), "session failed to confirm already-written autocommit")

def compacted_ok(r: F.Outcome(S.Snapshot)) -> Bool:
  match r:
    case Done{SC.Snapshot{rev, Nil{}}}: U32.is_ge(rev, 2)
    case _: False{}

def file_len(path: String) -> IO(U32):
  do IO<U32>:
    bs : F.Bytes <- IO.try(F.Bytes, F.read(path))
    return U32.from_nat(List.length(&2, U32, bs))

def scalar_u32(t: T.Table, want: U32) -> Bool:
  match t:
    case T.Table{_, (T.Signed{0, v} <> Nil{}) <> Nil{}}: U32.is_eq(v, want)
    case _: False{}

def insert_big_rows(n: Nat, +i: U32, +db: DB.Connection) -> IO(Unit):
  match n:
    case 0n: IO.pure(Unit, Unit{})
    case Succ{k}:
      payload : String = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefghijklmnopqrstuvwxyzAB"
      sql : String = "INSERT INTO big VALUES (" ++ U32.show(i) ++ ", '" ++ payload ++ "')"
      do IO<Unit>:
        IO.try(Unit, DB.exec(db, sql))
        insert_big_rows(k, U32.inc(i), db)

def close_written(pair: File & F.Outcome(Unit)) -> IO(Unit):
  (f2, wr) = pair
  do IO<Unit>:
    File.close(f2)
    IO.try(Unit, IO.pure(F.Outcome(Unit), wr))

def append_raw_bytes(path: String, bs: F.Bytes) -> IO(Unit):
  do IO<Unit>:
    f : File <- IO.try(File, File.open(path, "a"))
    pair : File & F.Outcome(Unit) <- File.write_bytes(f, bs)
    close_written(pair)

def check_incremental_crash(+path: String) -> IO(Unit):
  do IO<Unit>:
    # Simulate crash-truncated BDB4 WAL tail on disk, verify recovery & subsequent commits.
    append_raw_bytes(path, [255, 66, 68, 66, 52, 20, 0, 0, 0, 1, 2, 3, 4, 5, 6])
    +re : DB.Connection <- IO.try(DB.Connection, DB.open(path))
    c0 : T.Table <- IO.try(T.Table, DB.query(re, "SELECT count(*) FROM big"))
    assert(scalar_u32(c0, 40), "crash-truncated WAL tail lost committed rows")
    IO.try(Unit, DB.exec(re, "INSERT INTO big VALUES (1001, 'after-crash')"))
    IO.try(Unit, DB.close(re))
    +re2 : DB.Connection <- IO.try(DB.Connection, DB.open(path))
    c1 : T.Table <- IO.try(T.Table, DB.query(re2, "SELECT count(*) FROM big"))
    assert(scalar_u32(c1, 41), "commit after truncated WAL tail did not persist")
    IO.try(Unit, DB.close(re2))

def check_incremental_wal(+path: String) -> IO(Unit):
  do IO<Unit>:
    +db : DB.Connection <- IO.try(DB.Connection, DB.open(path))
    IO.try(Unit, DB.exec(db, "CREATE TABLE big(id INT PRIMARY KEY, body VARCHAR NOT NULL)"))
    IO.try(Unit, DB.exec(db, "BEGIN"))
    insert_big_rows(40n, 1, db)
    IO.try(Unit, DB.exec(db, "COMMIT"))
    +s0 : U32 <- file_len(path)
    assert(U32.is_ge(s0, 4000), "baseline table should exceed 4 KB")
    # Small INSERT/UPDATE/DELETE commits must append O(delta) bytes, NOT full snapshot.
    IO.try(Unit, DB.exec(db, "INSERT INTO big VALUES (999, 'tiny')"))
    +s1 : U32 <- file_len(path)
    assert(U32.is_gt(s1, s0) && U32.is_lt((s1 - s0 : U32), 200), "incremental INSERT WAL frame was not O(delta)")
    IO.try(Unit, DB.exec(db, "UPDATE big SET body = 'mod' WHERE id = 999"))
    +s2 : U32 <- file_len(path)
    assert(U32.is_gt(s2, s1) && U32.is_lt((s2 - s1 : U32), 200), "incremental UPDATE WAL frame was not O(delta)")
    IO.try(Unit, DB.exec(db, "DELETE FROM big WHERE id = 999"))
    +s3 : U32 <- file_len(path)
    assert(U32.is_gt(s3, s2) && U32.is_lt((s3 - s2 : U32), 160), "incremental DELETE WAL frame was not O(delta)")
    IO.try(Unit, DB.close(db))
    check_incremental_crash(path)

def check_legacy_bdb3_reopen(+path: String) -> IO(Unit):
  do IO<Unit>:
    +re : DB.Connection <- IO.try(DB.Connection, DB.open(path))
    t1 : T.Table <- IO.try(T.Table, DB.query(re, "SELECT sum(v) FROM legacy"))
    assert(scalar_u32(t1, 45), "BDB4 deltas on top of legacy BDB3 failed to replay")
    IO.try(Unit, DB.vacuum(re))
    IO.try(Unit, DB.close(re))
    +re2 : DB.Connection <- IO.try(DB.Connection, DB.open(path))
    t2 : T.Table <- IO.try(T.Table, DB.query(re2, "SELECT sum(v) FROM legacy"))
    assert(scalar_u32(t2, 45), "VACUUM after legacy BDB3 + BDB4 deltas lost data")
    IO.try(Unit, DB.close(re2))

def check_legacy_bdb3(+path: String) -> IO(Unit):
  legacy_tbl : T.Table = T.Table{[T.Column{"id", "INTEGER"}, T.Column{"v", "INTEGER"}],
    [[T.Signed{0, 1}, T.Signed{0, 10}], [T.Signed{0, 2}, T.Signed{0, 20}]]}
  do IO<Unit>:
    ipc : F.Bytes <- pure_try(F.Bytes, S.serialize([SQL.Entry{"legacy", legacy_tbl}]))
    frame : F.Bytes = S.checkpoint(5, SC.Id{77, 88}, ipc)
    IO.try(Unit, F.create(path, Done{frame}))
    +db : DB.Connection <- IO.try(DB.Connection, DB.open(path))
    t0 : T.Table <- IO.try(T.Table, DB.query(db, "SELECT sum(v) FROM legacy"))
    assert(scalar_u32(t0, 30), "failed to load legacy BDB3 checkpoint")
    IO.try(Unit, DB.exec(db, "INSERT INTO legacy VALUES (3, 30); UPDATE legacy SET v = 15 WHERE id = 1; DELETE FROM legacy WHERE id = 2"))
    IO.try(Unit, DB.close(db))
    check_legacy_bdb3_reopen(path)

def retry(+path: String) -> IO(Unit):
  +nonce : S.Id = SC.Id{42, 2026}
  do IO<Unit>:
    initial : S.Commit <- S.append_prepared(S.serialize(Nil{}), Done{nonce}, path, 0)
    assert(saved(initial), "first commit failed")
    resolved : S.Commit <- S.resume(nonce, path, 0, Nil{})
    assert(saved(resolved), "retry failed to recognize its committed nonce")
    r : F.Outcome(S.Snapshot) <- S.load(path)
    assert(stayed(r), "retry appended a second revision")
    check_session(path, nonce)
    comp : F.Outcome(S.Snapshot) <- S.compact(path, Nil{})
    assert(compacted_ok(comp), "Store.compact did not advance revision")
    reloaded : F.Outcome(S.Snapshot) <- S.load(path)
    assert(compacted_ok(reloaded), "Store.load failed after Store.compact")
    check_incremental_wal(path ++ ".inc")
    check_legacy_bdb3(path ++ ".bdb3")

def run(xs: List<String>) -> IO(Unit):
  match xs:
    case _ <> path <> Nil{}: retry(path)
    case _ <> Nil{}: IO.pure(Unit, Unit{})
    case _: IO.die(Unit, 1, "expected at most one fresh database path")

def main() -> IO(Unit):
  do IO<Unit>:
    check_scan()
    xs : List<String> <- IO.args()
    run(xs)
    IO.print("Database log recovery passed")
