import Base
import ./table.bend as T
import ./table_validate.bend as Validate
import ./sql.bend as SQL
import ./sql_lexer.bend as Lexer
import ./catalog.bend as C
import ./catalog_meta.bend as CM
import ./store.bend as Store
import ./store_codec.bend as SC
import ./file_bytes.bend as F
import ./parquet_read.bend as Parquet

# Connection API for in-memory and crash-safe WAL file-backed Bend databases.
# Each connection owns one channel slot holding its current catalog and
# optional transaction snapshot + accumulated incremental WAL deltas.
def Table() -> Data:
  T.Table

type Transaction is Data:
  Transaction{before: C.Catalog, dirty: Bool, deltas_rev: CM.Deltas}
  AwaitingCommit{before: C.Catalog, nonce: Store.Id, explicit: Bool, deltas: CM.Deltas}

type Session is Data:
  Session{path: Maybe<&2, String>, revision: U32, current: C.Catalog, tx: Maybe<&2, Transaction>}

type Connection is Data:
  Connection{slot: Chan(Session)}

type Step is Type:
  Step{session: Session, outcome: F.Outcome(Unit)}

def error(-A: Type, text: String) -> F.Outcome(A):
  Fail{(T.err_inval(), text)}

def closed(-A: Type) -> F.Outcome(A):
  Fail{(T.err_badf(), "database connection is closed")}

def prepend_deltas(ds: CM.Deltas, acc: CM.Deltas) -> CM.Deltas:
  match ds:
    case Nil{}: acc
    case d <> rest: prepend_deltas(rest, d <> acc)

def start(session: Session) -> IO(F.Outcome(Connection)):
  do IO<F.Outcome(Connection)>:
    +slot : Chan(Session) <- Chan.new(Session, 1)
    _ : Result<&1, &1, Session, Unit> <- Chan.send(Session, slot, session)
    return Done{Connection{slot}}

def memory() -> IO(F.Outcome(Connection)):
  start(Session{None{}, 0, C.empty(), None{}})

def open_loaded(path: String, r: F.Outcome(SC.Loaded)) -> IO(F.Outcome(Connection)):
  match r:
    case Fail{err}: IO.pure(F.Outcome(Connection), Fail{err})
    case Done{SC.Loaded{rev, SC.CatalogState{entries, metas}}}:
      start(Session{Some{path}, rev, C.Catalog{entries, Nil{}, metas, Nil{}}, None{}})

def open_readonly_result(+path: String, original: U32 & String, opened: F.Outcome(File)) -> IO(F.Outcome(Connection)):
  match opened:
    case Fail{_}: IO.pure(F.Outcome(Connection), Fail{original})
    case Done{f}:
      do IO<F.Outcome(Connection)>:
        File.close(f)
        r : F.Outcome(SC.Loaded) <- Store.load_state(path)
        open_loaded(path, r)

def open_fallback(readonly_err: Bool, +path: String, err: U32 & String) -> IO(F.Outcome(Connection)):
  match readonly_err:
    case False{}: IO.pure(F.Outcome(Connection), Fail{err})
    case True{}:
      do IO<F.Outcome(Connection)>:
        f : F.Outcome(File) <- File.open(path, "r")
        open_readonly_result(path, err, f)

def open_path(+path: String, opened: F.Outcome(File)) -> IO(F.Outcome(Connection)):
  match opened:
    case Fail{Tuple{+code, msg}}: open_fallback(U32.is_eq(code, T.err_acces()) || U32.is_eq(code, T.err_rofs()), path, (code, msg))
    case Done{f}:
      do IO<F.Outcome(Connection)>:
        File.close(f)
        r : F.Outcome(SC.Loaded) <- Store.load_state(path)
        open_loaded(path, r)

def open_kind(is_mem: Bool, +path: String) -> IO(F.Outcome(Connection)):
  match is_mem:
    case True{}: memory()
    case False{}:
      do IO<F.Outcome(Connection)>:
        f : F.Outcome(File) <- File.open(path, "a")
        open_path(path, f)

def open(+path: String) -> IO(F.Outcome(Connection)):
  open_kind(String.eq(path, ":memory:"), path)

def apply_loaded(path: String, local: C.Entries, tmeta: CM.MetaList, r: F.Outcome(SC.Loaded)) -> F.Outcome(Session):
  match r:
    case Fail{err}: Fail{err}
    case Done{SC.Loaded{rev, SC.CatalogState{entries, metas}}}:
      Done{Session{Some{path}, rev, C.Catalog{entries, local, metas, tmeta}, None{}}}

def refresh(s: Session) -> IO(F.Outcome(Session)):
  match s:
    case Session{Some{+path}, _, C.Catalog{_, local, _, tmeta}, None{}}:
      do IO<F.Outcome(Session)>:
        loaded : F.Outcome(SC.Loaded) <- Store.load_state(path)
        return apply_loaded(path, local, tmeta, loaded)
    case state: IO.pure(F.Outcome(Session), Done{state})

def file_table(bytes: F.Outcome(F.Bytes)) -> F.Outcome(T.Table):
  match bytes:
    case Fail{err}: Fail{err}
    case Done{bs}: Parquet.decode(bs)

def load_one_parquet(decoded: F.Outcome(T.Table), path: String, acc: C.Entries,
    more: C.Entries -> IO(F.Outcome(C.Entries))) -> IO(F.Outcome(C.Entries)):
  match decoded:
    case Fail{err}: IO.pure(F.Outcome(C.Entries), Fail{err})
    case Done{t}: more(SQL.Entry{path, t} <> acc)

def load_parquet_files(paths: List<&2, String>, acc: C.Entries) -> IO(F.Outcome(C.Entries)):
  match paths:
    case Nil{}: IO.pure(F.Outcome(C.Entries), Done{acc})
    case +path <> rest:
      do IO<F.Outcome(C.Entries)>:
        r : F.Outcome(F.Bytes) <- F.read(path)
        load_one_parquet(file_table(r), path, acc, a => load_parquet_files(rest, a))

def query_with_files(loaded: F.Outcome(C.Entries), tokens: Lexer.Tokens, tables: C.Entries) -> F.Outcome(T.Table):
  match loaded:
    case Fail{err}: Fail{err}
    case Done{ext}: SQL.query_tokens(tokens, List.append(&2, SQL.Entry, ext, tables))

def from_sources(paths: List<&2, String>, tokens: Lexer.Tokens, tables: C.Entries) -> IO(F.Outcome(T.Table)):
  match paths:
    case Nil{}: IO.pure(F.Outcome(T.Table), SQL.query_tokens(tokens, tables))
    case ps:
      do IO<F.Outcome(T.Table)>:
        ext : F.Outcome(C.Entries) <- load_parquet_files(ps, Nil{})
        return query_with_files(ext, tokens, tables)

def awaiting(-A: Type) -> F.Outcome(A):
  Fail{(T.err_inprogress(), "commit outcome is unknown; retry COMMIT on this connection")}

def query_ready(tokens: F.Outcome(Lexer.Tokens), r: F.Outcome(Session)) -> IO(F.Outcome(T.Table)):
  match tokens r:
    case Fail{err} _: IO.pure(F.Outcome(T.Table), Fail{err})
    case _ Fail{err}: IO.pure(F.Outcome(T.Table), Fail{err})
    case _ Done{Session{_, _, _, Some{AwaitingCommit{_, _, _, _}}}}: IO.pure(F.Outcome(T.Table), awaiting(T.Table))
    case Done{+ts} Done{Session{_, _, catalog, _}}:
      from_sources(SQL.select_paths(ts), ts, C.visible(catalog))

def query_refreshed(slot: Chan(Session), sql: String, fallback: Session, result: F.Outcome(Session)) -> IO(F.Outcome(T.Table)):
  match result:
    case Fail{err}:
      do IO<F.Outcome(T.Table)>:
        _ : Result<&1, &1, Session, Unit> <- Chan.send(Session, slot, fallback)
        query_ready(Lexer.tokenize(sql), Fail{err})
    case Done{+updated}:
      do IO<F.Outcome(T.Table)>:
        _ : Result<&1, &1, Session, Unit> <- Chan.send(Session, slot, updated)
        query_ready(Lexer.tokenize(sql), Done{updated})

def query_slot(slot: Chan(Session), sql: String, received: Maybe<&1, Session>) -> IO(F.Outcome(T.Table)):
  match received:
    case None{}: IO.pure(F.Outcome(T.Table), closed(T.Table))
    case Some{+s}:
      do IO<F.Outcome(T.Table)>:
        result : F.Outcome(Session) <- refresh(s)
        query_refreshed(slot, sql, s, result)

def query(db: Connection, sql: String) -> IO(F.Outcome(T.Table)):
  Connection{+slot} = db
  do IO<F.Outcome(T.Table)>:
    value : Maybe<&1, Session> <- Chan.recv(Session, slot)
    query_slot(slot, sql, value)

def success(s: Session) -> Step:
  Step{s, Done{Unit{}}}

def done(s: Session) -> IO(Step):
  IO.pure(Step, success(s))

def failed(s: Session, msg: String) -> IO(Step):
  IO.pure(Step, Step{s, error(Unit, msg)})

def unwritten_session(explicit: Bool, path: String, rev: U32, next: C.Catalog, before: C.Catalog, deltas: CM.Deltas) -> Session:
  match explicit:
    case True{}: Session{Some{path}, rev, next, Some{Transaction{before, True{}, List.reverse(&2, CM.DeltaOp, deltas)}}}
    case False{}: Session{Some{path}, rev, before, None{}}

def committed(status: Store.Commit, path: String, rev: U32, next: C.Catalog, before: C.Catalog, explicit: Bool, deltas: CM.Deltas) -> Step:
  match status:
    case Store.Saved{}: success(Session{Some{path}, U32.inc(rev), next, None{}})
    case Store.Conflict{}: Step{Session{Some{path}, rev, before, None{}}, Fail{(T.err_again(), "transaction conflict: the database changed")}}
    case Store.Unwritten{err}: Step{unwritten_session(explicit, path, rev, next, before, deltas), Fail{err}}
    case Store.Uncertain{id, why}:
      state : Session = Session{Some{path}, rev, next, Some{AwaitingCommit{before, id, explicit, deltas}}}
      Step{state, Fail{(T.err_inprogress(), "commit outcome is unknown; retry COMMIT on this connection: " ++ why)}}

def persist(path: Maybe<&2, String>, +rev: U32, next: C.Catalog, before: C.Catalog, explicit: Bool, dirty: Bool, +deltas: CM.Deltas) -> IO(Step):
  match path dirty:
    case Some{+p} True{}:
      do IO<Step>:
        r : Store.Commit <- Store.commit_deltas(p, rev, deltas)
        return committed(r, p, rev, next, before, explicit, deltas)
    case p _: done(Session{p, rev, next, None{}})

def begin(+s: Session) -> IO(Step):
  match s:
    case Session{p, r, +c, None{}}: done(Session{p, r, c, Some{Transaction{c, False{}, Nil{}}}})
    case state: failed(state, "transaction already active")

def finish_awaiting(save: Bool, p: Maybe<&2, String>, +rev: U32, +current: C.Catalog, +before: C.Catalog, +id: Store.Id, +explicit: Bool, +deltas: CM.Deltas) -> IO(Step):
  match save:
    case False{}: IO.pure(Step, Step{Session{p, rev, current, Some{AwaitingCommit{before, id, explicit, deltas}}}, awaiting(Unit)})
    case True{}:
      match p:
        case None{}: IO.pure(Step, Step{Session{None{}, rev, current, Some{AwaitingCommit{before, id, explicit, deltas}}}, awaiting(Unit)})
        case Some{+path}:
          do IO<Step>:
            r : Store.Commit <- Store.resume_deltas(id, path, rev, deltas)
            return committed(r, path, rev, current, before, explicit, deltas)

def finish_tx(tx: Maybe<&2, Transaction>, p: Maybe<&2, String>, rev: U32, current: C.Catalog, save: Bool) -> IO(Step):
  match tx:
    case None{}: failed(Session{p, rev, current, None{}}, "no active transaction")
    case Some{Transaction{before, dirty, deltas_rev}}:
      match save:
        case False{}: done(Session{p, rev, before, None{}})
        case True{}: persist(p, rev, current, before, True{}, dirty, List.reverse(&2, CM.DeltaOp, deltas_rev))
    case Some{AwaitingCommit{before, id, explicit, deltas}}:
      finish_awaiting(save, p, rev, current, before, id, explicit, deltas)

def finish(s: Session, save: Bool) -> IO(Step):
  Session{p, rev, current, tx} = s
  finish_tx(tx, p, rev, current, save)

def edited_result(e: F.Outcome(C.Edit), +s: Session) -> IO(Step):
  match e:
    case Fail{err}: IO.pure(Step, Step{s, Fail{err}})
    case Done{C.Edit{next, dirty, deltas}}:
      match s:
        case Session{p, r, _, Some{Transaction{before, prior, prior_deltas}}}:
          done(Session{p, r, next, Some{Transaction{before, prior || dirty, prepend_deltas(deltas, prior_deltas)}}})
        case Session{p, r, c, None{}}: persist(p, r, next, c, False{}, dirty, deltas)
        case state: IO.pure(Step, Step{state, awaiting(Unit)})

def catalog(s: Session) -> C.Catalog:
  Session{_, _, c, _} = s
  c

def files_command(r: F.Outcome(C.Entries), tokens: Lexer.Tokens, +s: Session) -> IO(Step):
  match r:
    case Fail{err}: IO.pure(Step, Step{s, Fail{err}})
    case Done{ext}: edited_result(C.execute(tokens, catalog(s), ext), s)

def execute_sources(paths: List<&2, String>, tokens: Lexer.Tokens, +s: Session) -> IO(Step):
  match paths:
    case Nil{}: edited_result(C.execute(tokens, catalog(s), Nil{}), s)
    case ps:
      do IO<Step>:
        ext : F.Outcome(C.Entries) <- load_parquet_files(ps, Nil{})
        files_command(ext, tokens, s)

def vacuum_result(r: F.Outcome(SC.Loaded), path: String, local: C.Entries, tmeta: CM.MetaList, fallback: Session) -> Step:
  match r:
    case Fail{err}: Step{fallback, Fail{err}}
    case Done{SC.Loaded{next_rev, SC.CatalogState{entries, metas}}}:
      success(Session{Some{path}, next_rev, C.Catalog{entries, local, metas, tmeta}, None{}})

def vacuum_session(+s: Session) -> IO(Step):
  match s:
    case Session{_, _, _, Some{AwaitingCommit{_, _, _, _}}}: IO.pure(Step, Step{s, awaiting(Unit)})
    case Session{_, _, _, Some{Transaction{_, _, _}}}: failed(s, "VACUUM cannot run inside a transaction")
    case Session{None{}, _, _, None{}}: done(s)
    case Session{Some{+path}, +rev, C.Catalog{+entries, +local, +smeta, +tmeta}, None{}}:
      do IO<Step>:
        r : F.Outcome(SC.Loaded) <- Store.compact_latest(path)
        return vacuum_result(r, path, local, tmeta, Session{Some{path}, rev, C.Catalog{entries, local, smeta, tmeta}, None{}})

def single_keyword(ts: Lexer.Tokens) -> Maybe<&2, String>:
  match ts:
    case Lexer.Keyword{kw} <> Nil{}: Some{kw}
    case _: None{}

def run_vacuum(is_vac: Bool, +tokens: Lexer.Tokens, s: Session) -> IO(Step):
  match is_vac:
    case True{}: vacuum_session(s)
    case False{}: execute_sources(SQL.file_paths(tokens), tokens, s)

def run_rollback(is_rb: Bool, kw: String, +tokens: Lexer.Tokens, s: Session) -> IO(Step):
  match is_rb:
    case True{}: finish(s, False{})
    case False{}: run_vacuum(String.eq(kw, "VACUUM"), tokens, s)

def run_begin(is_begin: Bool, +kw: String, tokens: Lexer.Tokens, s: Session) -> IO(Step):
  match is_begin:
    case True{}: begin(s)
    case False{}: run_rollback(String.eq(kw, "ROLLBACK"), kw, tokens, s)

def run_command(kw: Maybe<&2, String>, +tokens: Lexer.Tokens, s: Session) -> IO(Step):
  match kw:
    case Some{+k}: run_begin(String.eq(k, "BEGIN"), k, tokens, s)
    case None{}: execute_sources(SQL.file_paths(tokens), tokens, s)

def command_non_commit(kw: Maybe<&2, String>, tokens: Lexer.Tokens, +s: Session) -> IO(Step):
  match s:
    case Session{_, _, _, Some{AwaitingCommit{_, _, _, _}}}: IO.pure(Step, Step{s, awaiting(Unit)})
    case state: run_command(kw, tokens, state)

def command_check(is_commit: Bool, kw: Maybe<&2, String>, tokens: Lexer.Tokens, s: Session) -> IO(Step):
  match is_commit:
    case True{}: finish(s, True{})
    case False{}: command_non_commit(kw, tokens, s)

def is_commit_kw(kw: Maybe<&2, String>) -> Bool:
  match kw:
    case Some{k}: String.eq(k, "COMMIT")
    case None{}: False{}

def command(+ts: Lexer.Tokens, s: Session) -> IO(Step):
  +kw = single_keyword(ts)
  command_check(is_commit_kw(kw), kw, ts, s)

def on_refresh(r: F.Outcome(Session), original: Session, action: Session -> IO(Step)) -> IO(Step):
  match r:
    case Fail{err}: IO.pure(Step, Step{original, Fail{err}})
    case Done{s}: action(s)

# An autocommit statement following COMMIT or ROLLBACK starts a new snapshot,
# including when both statements arrive in one exec call.
def fresh_action(+s: Session, action: Session -> IO(Step)) -> IO(Step):
  do IO<Step>:
    r : F.Outcome(Session) <- refresh(s)
    on_refresh(r, s, action)

def statements_go(tokens: Lexer.Tokens, acc: Lexer.Tokens, groups: List<&2, Lexer.Tokens>) -> List<&2, Lexer.Tokens>:
  match tokens:
    case Nil{}: List.reverse(&2, Lexer.Tokens, List.reverse(&2, Lexer.Token, acc) <> groups)
    case Lexer.Symbol{59} <> t: statements_go(t, Nil{}, List.reverse(&2, Lexer.Token, acc) <> groups)
    case h <> t: statements_go(t, h <> acc, groups)

def statements(tokens: Lexer.Tokens, acc: Lexer.Tokens) -> List<&2, Lexer.Tokens>:
  statements_go(tokens, acc, Nil{})

def commands(ts: List<&2, Lexer.Tokens>, state: Step) -> IO(Step):
  match ts state:
    case _ Step{s, Fail{err}}: IO.pure(Step, Step{s, Fail{err}})
    case Nil{} Step{s, Done{_}}: done(s)
    case Con{Nil{}, tail} Step{s, Done{_}}: commands(tail, success(s))
    case Con{head, tail} Step{s, Done{_}}:
      do IO<Step>:
        result : Step <- fresh_action(s, state => command(head, state))
        commands(tail, result)

def execute_parsed(r: F.Outcome(Lexer.Tokens), s: Session) -> IO(Step):
  match r:
    case Fail{err}: IO.pure(Step, Step{s, Fail{err}})
    case Done{ts}: commands(statements(ts, Nil{}), success(s))

def execute(sql: String, +s: Session) -> IO(Step):
  execute_parsed(Lexer.tokenize(sql), s)

def imported_table(name: String, +table: T.Table, c: C.Catalog) -> F.Outcome(C.Catalog):
  do Result<&1, &1, U32 & String, C.Catalog>:
    next : C.Catalog <- C.add(c, name, table, True{})
    _ : Unit <- Validate.check(table)
    return next

def imported(name: String, table: T.Table, +s: Session) -> IO(Step):
  edited_result(C.modified(imported_table(name, table, catalog(s)), False{}), s)

def put_back(slot: Chan(Session), step: Step) -> IO(F.Outcome(Unit)):
  Step{s, r} = step
  do IO<F.Outcome(Unit)>:
    _ : Result<&1, &1, Session, Unit> <- Chan.send(Session, slot, s)
    return r

def mutate_slot(slot: Chan(Session), action: Session -> IO(Step), value: Maybe<&1, Session>) -> IO(F.Outcome(Unit)):
  match value:
    case None{}: IO.pure(F.Outcome(Unit), closed(Unit))
    case Some{s}:
      do IO<F.Outcome(Unit)>:
        step : Step <- action(s)
        put_back(slot, step)

def mutate(db: Connection, action: Session -> IO(Step)) -> IO(F.Outcome(Unit)):
  Connection{+slot} = db
  do IO<F.Outcome(Unit)>:
    v : Maybe<&1, Session> <- Chan.recv(Session, slot)
    mutate_slot(slot, action, v)

def exec(db: Connection, sql: String) -> IO(F.Outcome(Unit)):
  mutate(db, s => execute(sql, s))

def vacuum(db: Connection) -> IO(F.Outcome(Unit)):
  mutate(db, s => fresh_action(s, state => vacuum_session(state)))

def register(db: Connection, name: String, t: T.Table) -> IO(F.Outcome(Unit)):
  mutate(db, s => fresh_action(s, state => imported(name, t, state)))

def close_slot(slot: Chan(Session), value: Maybe<&1, Session>) -> IO(F.Outcome(Unit)):
  match value:
    case None{}: IO.pure(F.Outcome(Unit), closed(Unit))
    case Some{_}:
      do IO<F.Outcome(Unit)>:
        Chan.close(Session, slot)
        return Done{Unit{}}

def close(db: Connection) -> IO(F.Outcome(Unit)):
  Connection{+slot} = db
  do IO<F.Outcome(Unit)>:
    v : Maybe<&1, Session> <- Chan.recv(Session, slot)
    close_slot(slot, v)
