import Base
import ./sql_lexer.bend as L
import ./sql_parse.bend as P
import ./sql_values.bend as V
import ./sql_eval.bend as E
import ./sql_where.bend as W
import ./table.bend as T
import ./sql_order.bend as O
import ./sql_group.bend as G

type Entry is Data:
  Entry{name: String, table: T.Table}

def Row() -> Data:
  List<&2, T.Cell>

def hit(ok: Bool, table: T.Table, more: Unit -> L.Checked(T.Table)) -> L.Checked(T.Table):
  match ok:
    case True{}: Done{table}
    case False{}: more(Unit{})

def lookup(tables: List<&2, Entry>, +name: String, +exact: Bool) -> L.Checked(T.Table):
  match tables:
    case Nil{}: L.error(T.Table, "unknown table or file " ++ name)
    case Entry{+key, table} <> rest:
      equal = Bool.pick(Bool, exact, String.eq(key, name), String.eq(String.to_upper(key), String.to_upper(name)))
      hit(equal, table, _ => lookup(rest, name, exact))

def make_null_row_go(n: Nat, acc: Row) -> Row:
  match n:
    case 0n: acc
    case Succ{k}: make_null_row_go(k, T.Null{} <> acc)

def make_null_row(n: Nat) -> Row:
  make_null_row_go(n, Nil{})

def result_types(table: T.Table) -> T.Table:
  T.Table{cols, rows} = table
  T.Table{V.finish(cols), rows}

# --- Table Sources, Aliases, and JOIN Parsing ---

type JoinKind is Data:
  InnerJoin{}
  LeftJoin{}

type JoinPart is Data:
  JoinPart{kind: JoinKind, source: L.Tokens, on_tokens: L.Tokens}

type FromPlan is Data:
  FromPlan{base: L.Tokens, joins: List<&2, JoinPart>}

def fp_base(fp: FromPlan) -> L.Tokens:
  FromPlan{b, _} = fp
  b

def fp_joins(fp: FromPlan) -> List<&2, JoinPart>:
  FromPlan{_, js} = fp
  js

type JoinMatch is Data:
  NoJoin{}
  GotJoin{kind: JoinKind, rest: L.Tokens}

def match_left_outer(is_outer: Bool, rest: L.Tokens) -> JoinMatch:
  match is_outer rest:
    case True{} L.Keyword{k3} <> t3:
      Bool.pick(JoinMatch, String.eq(k3, "JOIN"), GotJoin{LeftJoin{}, t3}, NoJoin{})
    case _ _: NoJoin{}

def match_left_next(+k2: String, +t2: L.Tokens) -> JoinMatch:
  Bool.pick(JoinMatch, String.eq(k2, "JOIN"), GotJoin{LeftJoin{}, t2}, match_left_outer(String.eq(k2, "OUTER"), t2))

def match_left(is_left: Bool, tail: L.Tokens) -> JoinMatch:
  match is_left tail:
    case True{} L.Keyword{k2} <> t2: match_left_next(k2, t2)
    case _ _: NoJoin{}

def match_inner(is_inner: Bool, tail: L.Tokens) -> JoinMatch:
  match is_inner tail:
    case True{} L.Keyword{k2} <> t2:
      Bool.pick(JoinMatch, String.eq(k2, "JOIN"), GotJoin{InnerJoin{}, t2}, NoJoin{})
    case _ _: NoJoin{}

def match_join_kw(+kw: String, +tail: L.Tokens) -> JoinMatch:
  Bool.pick(JoinMatch, String.eq(kw, "JOIN"), GotJoin{InnerJoin{}, tail},
    Bool.pick(JoinMatch, String.eq(kw, "INNER"), match_inner(True{}, tail),
      match_left(String.eq(kw, "LEFT"), tail)))

def check_join_head(top: Bool, tokens: L.Tokens) -> JoinMatch:
  match top tokens:
    case True{} L.Keyword{kw} <> tail: match_join_kw(kw, tail)
    case _ _: NoJoin{}

type JoinChunk is Data:
  JoinChunk{kind: JoinKind, tokens: L.Tokens}

type FromAcc is Data:
  FromAcc{base: Maybe<&2, L.Tokens>, cur_kind: Maybe<&2, JoinKind>, cur: L.Tokens, chunks: List<&2, JoinChunk>}

def split_join_on(s: P.Split, kind: JoinKind) -> L.Checked(JoinPart):
  P.BeforeAfter{+src, found, +on_ts} = s
  ok = found && Bool.not(List.is_empty(&2, L.Token, src)) && Bool.not(List.is_empty(&2, L.Token, on_ts))
  P.expect(JoinPart, ok, JoinPart{kind, src, on_ts}, "JOIN requires a table source and ON predicate")

def build_join_parts(chunks: List<&2, JoinChunk>) -> L.Checked(List<&2, JoinPart>):
  match chunks:
    case Nil{}: Done{Nil{}}
    case JoinChunk{jk, ts} <> rest:
      do L.Checked<List<&2, JoinPart>>:
        part : JoinPart <- split_join_on(P.split(ts, L.Keyword{"ON"}), jk)
        tail : List<&2, JoinPart> <- build_join_parts(rest)
        return part <> tail

def finish_from_chunk_go(base_opt: Maybe<&2, L.Tokens>, cur_kind: Maybe<&2, JoinKind>, +seg: L.Tokens, chunks: List<&2, JoinChunk>) -> L.Checked(FromPlan):
  match base_opt cur_kind:
    case None{} _:
      P.expect(FromPlan, Bool.not(List.is_empty(&2, L.Token, seg)), FromPlan{seg, Nil{}}, "expected table source after FROM")
    case Some{b} Some{jk}:
      do L.Checked<FromPlan>:
        parts : List<&2, JoinPart> <- build_join_parts(List.reverse(&2, JoinChunk, JoinChunk{jk, seg} <> chunks))
        return FromPlan{b, parts}
    case _ _: L.error(FromPlan, "invalid FROM clause")

def finish_from_chunk(acc: FromAcc) -> L.Checked(FromPlan):
  FromAcc{base_opt, cur_kind, cur, chunks} = acc
  finish_from_chunk_go(base_opt, cur_kind, List.reverse(&2, L.Token, cur), chunks)

def push_join_boundary_go(base_opt: Maybe<&2, L.Tokens>, cur_kind: Maybe<&2, JoinKind>, +seg: L.Tokens, chunks: List<&2, JoinChunk>, next_kind: JoinKind) -> L.Checked(FromAcc):
  match base_opt cur_kind:
    case None{} _:
      P.expect(FromAcc, Bool.not(List.is_empty(&2, L.Token, seg)), FromAcc{Some{seg}, Some{next_kind}, Nil{}, chunks}, "expected table source before JOIN")
    case Some{b} Some{jk}:
      P.expect(FromAcc, Bool.not(List.is_empty(&2, L.Token, seg)), FromAcc{Some{b}, Some{next_kind}, Nil{}, JoinChunk{jk, seg} <> chunks}, "expected table source and ON clause before next JOIN")
    case _ _: L.error(FromAcc, "invalid JOIN sequence")

def push_join_boundary(acc: FromAcc, next_kind: JoinKind) -> L.Checked(FromAcc):
  FromAcc{base_opt, cur_kind, cur, chunks} = acc
  push_join_boundary_go(base_opt, cur_kind, List.reverse(&2, L.Token, cur), chunks, next_kind)

type FromStep is Data:
  FromStep{tokens: L.Tokens, acc: FromAcc, pd: U32, cd: U32}

def fs_tokens(s: FromStep) -> L.Tokens:
  FromStep{ts, _, _, _} = s
  ts

def fs_acc(s: FromStep) -> FromAcc:
  FromStep{_, a, _, _} = s
  a

def fs_pd(s: FromStep) -> U32:
  FromStep{_, _, pd, _} = s
  pd

def fs_cd(s: FromStep) -> U32:
  FromStep{_, _, _, cd} = s
  cd

def advance_from_step(jm: JoinMatch, +tok: L.Token, tail: L.Tokens, acc: FromAcc, pd: U32, cd: U32) -> L.Checked(FromStep):
  match jm:
    case GotJoin{jk, after_join}:
      do L.Checked<FromStep>:
        next_acc : FromAcc <- push_join_boundary(acc, jk)
        return FromStep{after_join, next_acc, 0, 0}
    case NoJoin{}:
      FromAcc{b, ck, cur, ch} = acc
      Done{FromStep{tail, FromAcc{b, ck, tok <> cur, ch}, P.next_pdepth(tok, pd), P.next_cdepth(tok, cd)}}

def split_from_go(fuel: Nat, tokens: L.Tokens, acc: FromAcc, +pd: U32, +cd: U32) -> L.Checked(FromPlan):
  match fuel tokens:
    case _ Nil{}: finish_from_chunk(acc)
    case 0n _: L.error(FromPlan, "FROM clause too large")
    case Succ{f} +tok <> +tail:
      top = U32.is_zero(pd) && U32.is_zero(cd)
      do L.Checked<FromPlan>:
        +st : FromStep <- advance_from_step(check_join_head(top, tok <> tail), tok, tail, acc, pd, cd)
        split_from_go(f, fs_tokens(st), fs_acc(st), fs_pd(st), fs_cd(st))

def parse_from(+tokens: L.Tokens) -> L.Checked(FromPlan):
  split_from_go(Succ{List.length(&2, L.Token, tokens)}, tokens, FromAcc{None{}, None{}, Nil{}, Nil{}}, 0, 0)

# --- Optional Table Alias & Source Shape Parsing ---

type SourceShape is Data:
  SrcTable{name: String, alias: Maybe<&2, String>}
  SrcParquet{path: String, alias: Maybe<&2, String>}
  SrcRange{count_raw: String, alias: Maybe<&2, String>, col_name: String}
  SrcValues{inner: L.Tokens, alias: String, col_names: List<&2, String>}
  SrcDerived{inner: L.Tokens, alias: Maybe<&2, String>}

def parse_opt_table_alias(rest: L.Tokens) -> L.Checked(Maybe<&2, String>):
  match rest:
    case Nil{}: Done{None{}}
    case L.Name{a} <> Nil{}: Done{Some{a}}
    case L.Keyword{kw} <> L.Name{a} <> Nil{}:
      P.expect(Maybe<&2, String>, String.eq(kw, "AS"), Some{a}, "expected table alias")
    case _: L.error(Maybe<&2, String>, "unexpected trailing tokens in table source")

def parse_ident_list(tokens: L.Tokens) -> L.Checked(List<&2, String>):
  match tokens:
    case L.Name{n} <> Nil{}: Done{n <> Nil{}}
    case L.Name{n} <> L.Symbol{44} <> tail:
      do L.Checked<List<&2, String>>:
        rest : List<&2, String> <- parse_ident_list(tail)
        return n <> rest
    case _: L.error(List<&2, String>, "expected column name list")

def parse_values_alias(rest: L.Tokens) -> L.Checked(SourceShape):
  match rest:
    case L.Keyword{kw} <> L.Name{a} <> L.Symbol{40} <> tail:
      do L.Checked<SourceShape>:
        _ : Unit <- P.expect(Unit, String.eq(kw, "AS"), Unit{}, "VALUES source requires AS name(column, ...)")
        +tp : P.TokPair <- P.take_parens(tail)
        _ : Unit <- P.expect(Unit, List.is_empty(&2, L.Token, P.tp_rest(tp)), Unit{}, "unexpected tokens after VALUES alias")
        cnames : List<&2, String> <- parse_ident_list(P.tp_inner(tp))
        return SrcValues{Nil{}, a, cnames}
    case L.Name{a} <> L.Symbol{40} <> tail:
      do L.Checked<SourceShape>:
        +tp : P.TokPair <- P.take_parens(tail)
        _ : Unit <- P.expect(Unit, List.is_empty(&2, L.Token, P.tp_rest(tp)), Unit{}, "unexpected tokens after VALUES alias")
        cnames : List<&2, String> <- parse_ident_list(P.tp_inner(tp))
        return SrcValues{Nil{}, a, cnames}
    case _: L.error(SourceShape, "VALUES source requires AS name(column, ...)")

def attach_values_inner(sh: SourceShape, inner: L.Tokens) -> SourceShape:
  match sh:
    case SrcValues{_, a, cs}: SrcValues{inner, a, cs}
    case other: other

def parse_paren_kw(is_vals: Bool, +kw: String, tail: L.Tokens, after: L.Tokens) -> L.Checked(SourceShape):
  match is_vals:
    case True{}:
      do L.Checked<SourceShape>:
        sh : SourceShape <- parse_values_alias(after)
        return attach_values_inner(sh, tail)
    case False{}:
      do L.Checked<SourceShape>:
        ok : Bool = String.eq(kw, "SELECT") || String.eq(kw, "WITH")
        _ : Unit <- P.expect(Unit, ok, Unit{}, "expected VALUES or SELECT/WITH subquery in FROM")
        a : Maybe<&2, String> <- parse_opt_table_alias(after)
        return SrcDerived{L.Keyword{kw} <> tail, a}

def parse_paren_source(inner: L.Tokens, after: L.Tokens) -> L.Checked(SourceShape):
  match inner:
    case L.Keyword{+kw} <> tail: parse_paren_kw(String.eq(kw, "VALUES"), kw, tail, after)
    case _: L.error(SourceShape, "expected VALUES or subquery in parenthesized source")

def parse_range_alias_after_name(count_raw: String, a: String, rest: L.Tokens) -> L.Checked(SourceShape):
  match rest:
    case Nil{}: Done{SrcRange{count_raw, Some{a}, "range"}}
    case L.Symbol{c1} <> L.Name{col} <> L.Symbol{c2} <> Nil{}:
      P.expect(SourceShape, U32.is_eq(c1, 40) && U32.is_eq(c2, 41), SrcRange{count_raw, Some{a}, col}, "expected range(n) or range(n) AS t(column)")
    case _: L.error(SourceShape, "expected range(n) or range(n) AS t(column)")

def parse_range_alias_as(ok: Bool, count_raw: String, rest: L.Tokens) -> L.Checked(SourceShape):
  match ok rest:
    case True{} L.Name{a} <> tail: parse_range_alias_after_name(count_raw, a, tail)
    case _ _: L.error(SourceShape, "expected range(n) or range(n) AS t(column)")

def parse_range_alias(count_raw: String, rest: L.Tokens) -> L.Checked(SourceShape):
  match rest:
    case Nil{}: Done{SrcRange{count_raw, None{}, "range"}}
    case L.Name{a} <> tail: parse_range_alias_after_name(count_raw, a, tail)
    case L.Keyword{kw} <> tail: parse_range_alias_as(String.eq(kw, "AS"), count_raw, tail)
    case _: L.error(SourceShape, "expected range(n) or range(n) AS t(column)")

def parse_func_source(func: String, inner: L.Tokens, after: L.Tokens) -> L.Checked(SourceShape):
  match inner:
    case L.StringLiteral{path} <> Nil{}:
      do L.Checked<SourceShape>:
        _ : Unit <- P.expect(Unit, String.eq(String.to_upper(func), "READ_PARQUET"), Unit{}, "unknown table function")
        a : Maybe<&2, String> <- parse_opt_table_alias(after)
        return SrcParquet{path, a}
    case L.Number{n} <> Nil{}:
      do L.Checked<SourceShape>:
        _ : Unit <- P.expect(Unit, String.eq(String.to_upper(func), "RANGE"), Unit{}, "unknown table function")
        parse_range_alias(n, after)
    case _: L.error(SourceShape, "expected read_parquet('path') or range(n)")

def parse_source_shape(tokens: L.Tokens) -> L.Checked(SourceShape):
  match tokens:
    case L.Symbol{40} <> rest:
      do L.Checked<SourceShape>:
        +tp : P.TokPair <- P.take_parens(rest)
        parse_paren_source(P.tp_inner(tp), P.tp_rest(tp))
    case L.Name{f} <> L.Symbol{40} <> rest:
      do L.Checked<SourceShape>:
        +tp : P.TokPair <- P.take_parens(rest)
        parse_func_source(f, P.tp_inner(tp), P.tp_rest(tp))
    case L.Name{name} <> rest:
      do L.Checked<SourceShape>:
        a : Maybe<&2, String> <- parse_opt_table_alias(rest)
        return SrcTable{name, a}
    case _: L.error(SourceShape, "expected a table, range, read_parquet, VALUES, or subquery source")

def range_rows(left: Nat, +value: U32, acc: T.Rows) -> T.Rows:
  match left:
    case 0n: List.reverse(&2, Row, acc)
    case 1n+k: range_rows(k, U32.inc(value), (T.Signed{0, value} <> Nil{}) <> acc)

def range_table(n: P.Literal, name: String) -> L.Checked(T.Table):
  match n:
    case P.Lit{T.Signed{0, +count}, _, _}:
      do L.Checked<T.Table>:
        _ : Unit <- P.expect(Unit, U32.is_le(count, 1048576), Unit{}, "range exceeds maximum row limit (1048576)")
        return T.Table{T.Column{name, "BIGINT"} <> Nil{}, range_rows(U32.to_nat(count), 0, Nil{})}
    case _: L.error(T.Table, "range expects a nonnegative 32-bit bound")

def null_cols_from_names(names: List<&2, String>) -> List<&2, T.Column>:
  match names:
    case Nil{}: Nil{}
    case n <> t: T.Column{n, "NULL"} <> null_cols_from_names(t)

def eval_values_table(inner: L.Tokens, cnames: List<&2, String>) -> L.Checked(T.Table):
  do L.Checked<T.Table>:
    +rows : V.Rows <- V.parse_rows(inner)
    schema : List<&2, T.Column> <- V.infer(rows, null_cols_from_names(cnames))
    return T.Table{schema, V.table_rows(rows)}

def scope_table(table: T.Table, qual: Maybe<&2, String>) -> G.ScopedTable:
  T.Table{cols, rows} = table
  G.ScopedTable{E.scope_from_cols(cols, qual), rows}

def table_qual(name: String, alias: Maybe<&2, String>) -> Maybe<&2, String>:
  match alias:
    case Some{a}: Some{a}
    case None{}: Some{name}

# --- CTE (WITH) Parsing ---

type CteDef is Data:
  CteDef{name: String, col_names: Maybe<&2, List<&2, String>>, query: L.Tokens}

type CteParsed is Data:
  CteParsed{cdef: CteDef, rest: L.Tokens}

type WithPlan is Data:
  WithPlan{ctes: List<&2, CteDef>, body: L.Tokens}

type WithStep is Data:
  WithMore{tokens: L.Tokens, acc: List<&2, CteDef>}
  WithDone{plan: WithPlan}

def parse_cte_as(name: String, cnames: Maybe<&2, List<&2, String>>, after: L.Tokens) -> L.Checked(CteParsed):
  match after:
    case L.Keyword{kw} <> L.Symbol{40} <> tail:
      do L.Checked<CteParsed>:
        _ : Unit <- P.expect(Unit, String.eq(kw, "AS"), Unit{}, "expected AS (SELECT ...) in WITH CTE")
        +tp : P.TokPair <- P.take_parens(tail)
        return CteParsed{CteDef{name, cnames, P.tp_inner(tp)}, P.tp_rest(tp)}
    case _: L.error(CteParsed, "expected AS (SELECT ...) in WITH CTE")

def parse_one_cte(tokens: L.Tokens) -> L.Checked(CteParsed):
  match tokens:
    case L.Name{name} <> L.Symbol{40} <> tail:
      do L.Checked<CteParsed>:
        +tp : P.TokPair <- P.take_parens(tail)
        cnames : List<&2, String> <- parse_ident_list(P.tp_inner(tp))
        parse_cte_as(name, Some{cnames}, P.tp_rest(tp))
    case L.Name{name} <> tail:
      parse_cte_as(name, None{}, tail)
    case _: L.error(CteParsed, "expected CTE name after WITH")

def classify_with_after(parsed: CteParsed, acc: List<&2, CteDef>) -> L.Checked(WithStep):
  CteParsed{cdef, rest} = parsed
  match rest:
    case L.Symbol{44} <> more: Done{WithMore{more, cdef <> acc}}
    case L.Keyword{kw} <> body:
      P.expect(WithStep, String.eq(kw, "SELECT"), WithDone{WithPlan{List.reverse(&2, CteDef, cdef <> acc), L.Keyword{"SELECT"} <> body}}, "expected SELECT after WITH CTEs")
    case _: L.error(WithStep, "expected ',' or SELECT after WITH CTE")

def continue_with(step: WithStep, next: L.Tokens -> List<&2, CteDef> -> L.Checked(WithPlan)) -> L.Checked(WithPlan):
  match step:
    case WithDone{plan}: Done{plan}
    case WithMore{more, acc}: next(more, acc)

def parse_with_go(fuel: Nat, tokens: L.Tokens, acc: List<&2, CteDef>) -> L.Checked(WithPlan):
  match fuel:
    case 0n: L.error(WithPlan, "too many CTEs in WITH clause")
    case Succ{f}:
      do L.Checked<WithPlan>:
        one : CteParsed <- parse_one_cte(tokens)
        step : WithStep <- classify_with_after(one, acc)
        continue_with(step, m => a => parse_with_go(f, m, a))

def parse_with(tokens: L.Tokens) -> L.Checked(WithPlan):
  parse_with_go(64n, tokens, Nil{})

def names_unique_upper(names: List<&2, String>, +seen: List<&2, String>) -> Bool:
  match names:
    case Nil{}: True{}
    case n <> rest:
      +u = String.to_upper(n)
      Bool.not(List.contains(~String, ~String.eq, seen, u)) && names_unique_upper(rest, u <> seen)

def rename_cols(cols: List<&2, T.Column>, names: List<&2, String>) -> L.Checked(List<&2, T.Column>):
  match cols names:
    case Nil{} Nil{}: Done{Nil{}}
    case T.Column{_, k} <> ct n <> nt:
      do L.Checked<List<&2, T.Column>>:
        rest : List<&2, T.Column> <- rename_cols(ct, nt)
        return T.Column{n, k} <> rest
    case _ _: L.error(List<&2, T.Column>, "CTE column list length differs from query output")

def apply_cte_cols(table: T.Table, col_names: Maybe<&2, List<&2, String>>) -> L.Checked(T.Table):
  match table col_names:
    case t None{}: Done{t}
    case T.Table{cols, rows} Some{+ns}:
      do L.Checked<T.Table>:
        _ : Unit <- P.expect(Unit, names_unique_upper(ns, Nil{}), Unit{}, "duplicate column name in CTE column list")
        renamed : List<&2, T.Column> <- rename_cols(cols, ns)
        return T.Table{renamed, rows}

# --- Subquery Task Collection & Patching (Pure Fuel-Bounded AST Walkers) ---

type SubTask is Data:
  TaskScalar{tokens: L.Tokens}
  TaskIn{tokens: L.Tokens}
  TaskExists{tokens: L.Tokens}

type SubVal is Data:
  ValScalar{cell: T.Cell, kind: String}
  ValIn{vals: List<&2, T.Cell>, kind: String}
  ValExists{non_empty: Bool}

def subtask_tokens(task: SubTask) -> L.Tokens:
  match task:
    case TaskScalar{ts}: ts
    case TaskIn{ts}: ts
    case TaskExists{ts}: ts

def collect_opt_expr(opt: Maybe<&2, P.Expr>, acc: List<&2, SubTask>, run: P.Expr -> List<&2, SubTask> -> List<&2, SubTask>) -> List<&2, SubTask>:
  match opt:
    case None{}: acc
    case Some{e}: run(e, acc)

type WalkMode is Data:
  WMExpr{}
  WMPred{}
  WMBranches{}
  WMExprs{}

def collect_node(fuel: Nat, mode: WalkMode, expr: P.Expr, pred: P.Pred, brs: List<&2, P.CaseBranch>, es: List<&2, P.Expr>,
    acc: List<&2, SubTask>) -> List<&2, SubTask>:
  match fuel:
    case 0n: acc
    case Succ{+f}:
      match mode:
        case WMExpr{}:
          match expr:
            case P.CastExpr{inner, _}: collect_node(f, WMExpr{}, inner, P.Always{True{}}, Nil{}, Nil{}, acc)
            case P.CaseSearched{cbs, fb}:
              a1 = collect_node(f, WMBranches{}, P.dummy_expr(), P.Always{True{}}, cbs, Nil{}, acc)
              collect_opt_expr(fb, a1, fe => a => collect_node(f, WMExpr{}, fe, P.Always{True{}}, Nil{}, Nil{}, a))
            case P.CaseSimple{subj, cbs, fb}:
              a1 = collect_node(f, WMExpr{}, subj, P.Always{True{}}, Nil{}, Nil{}, acc)
              a2 = collect_node(f, WMBranches{}, P.dummy_expr(), P.Always{True{}}, cbs, Nil{}, a1)
              collect_opt_expr(fb, a2, fe => a => collect_node(f, WMExpr{}, fe, P.Always{True{}}, Nil{}, Nil{}, a))
            case P.PredExpr{p}: collect_node(f, WMPred{}, P.dummy_expr(), p, Nil{}, Nil{}, acc)
            case P.SubqueryScalar{ts}: TaskScalar{ts} <> acc
            case _: acc
        case WMPred{}:
          match pred:
            case P.NotPred{p}: collect_node(f, WMPred{}, P.dummy_expr(), p, Nil{}, Nil{}, acc)
            case P.Both{l, r}:
              a1 = collect_node(f, WMPred{}, P.dummy_expr(), l, Nil{}, Nil{}, acc)
              collect_node(f, WMPred{}, P.dummy_expr(), r, Nil{}, Nil{}, a1)
            case P.EitherTrue{l, r}:
              a1 = collect_node(f, WMPred{}, P.dummy_expr(), l, Nil{}, Nil{}, acc)
              collect_node(f, WMPred{}, P.dummy_expr(), r, Nil{}, Nil{}, a1)
            case P.IsNull{e, _}: collect_node(f, WMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, acc)
            case P.CmpExpr{l, _, r}:
              a1 = collect_node(f, WMExpr{}, l, P.Always{True{}}, Nil{}, Nil{}, acc)
              collect_node(f, WMExpr{}, r, P.Always{True{}}, Nil{}, Nil{}, a1)
            case P.LikePred{e, pat, esc, _, _}:
              a1 = collect_node(f, WMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, acc)
              a2 = collect_node(f, WMExpr{}, pat, P.Always{True{}}, Nil{}, Nil{}, a1)
              collect_opt_expr(esc, a2, ee => a => collect_node(f, WMExpr{}, ee, P.Always{True{}}, Nil{}, Nil{}, a))
            case P.InList{e, items, _}:
              a1 = collect_node(f, WMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, acc)
              collect_node(f, WMExprs{}, P.dummy_expr(), P.Always{True{}}, Nil{}, items, a1)
            case P.InSubquery{e, ts, _}:
              a1 = collect_node(f, WMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, acc)
              TaskIn{ts} <> a1
            case P.InValues{e, _, _, _}: collect_node(f, WMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, acc)
            case P.BetweenPred{e, lo, hi, _}:
              a1 = collect_node(f, WMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, acc)
              a2 = collect_node(f, WMExpr{}, lo, P.Always{True{}}, Nil{}, Nil{}, a1)
              collect_node(f, WMExpr{}, hi, P.Always{True{}}, Nil{}, Nil{}, a2)
            case P.ExistsSubquery{ts, _}: TaskExists{ts} <> acc
            case _: acc
        case WMBranches{}:
          match brs:
            case Nil{}: acc
            case P.WhenPred{c, r} <> rest:
              a1 = collect_node(f, WMPred{}, P.dummy_expr(), c, Nil{}, Nil{}, acc)
              a2 = collect_node(f, WMExpr{}, r, P.Always{True{}}, Nil{}, Nil{}, a1)
              collect_node(f, WMBranches{}, P.dummy_expr(), P.Always{True{}}, rest, Nil{}, a2)
            case P.WhenVal{v, r} <> rest:
              a1 = collect_node(f, WMExpr{}, v, P.Always{True{}}, Nil{}, Nil{}, acc)
              a2 = collect_node(f, WMExpr{}, r, P.Always{True{}}, Nil{}, Nil{}, a1)
              collect_node(f, WMBranches{}, P.dummy_expr(), P.Always{True{}}, rest, Nil{}, a2)
        case WMExprs{}:
          match es:
            case Nil{}: acc
            case h <> t:
              a1 = collect_node(f, WMExpr{}, h, P.Always{True{}}, Nil{}, Nil{}, acc)
              collect_node(f, WMExprs{}, P.dummy_expr(), P.Always{True{}}, Nil{}, t, a1)

def collect_pred_tasks(p: P.Pred) -> List<&2, SubTask>:
  List.reverse(&2, SubTask, collect_node(512n, WMPred{}, P.dummy_expr(), p, Nil{}, Nil{}, Nil{}))

def collect_items_tasks_go(sitems: List<&2, P.SelectItem>, acc: List<&2, SubTask>) -> List<&2, SubTask>:
  match sitems:
    case Nil{}: List.reverse(&2, SubTask, acc)
    case P.SelectProj{P.Item{e, _, _}} <> rest:
      collect_items_tasks_go(rest, collect_node(512n, WMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, acc))
    case _ <> rest: collect_items_tasks_go(rest, acc)

def collect_items_tasks(sitems: List<&2, P.SelectItem>) -> List<&2, SubTask>:
  collect_items_tasks_go(sitems, Nil{})

type PatchOut is Data:
  POExpr{expr: P.Expr, rest: List<&2, SubVal>}
  POPred{pred: P.Pred, rest: List<&2, SubVal>}
  POBranches{brs: List<&2, P.CaseBranch>, rest: List<&2, SubVal>}
  POExprs{es: List<&2, P.Expr>, rest: List<&2, SubVal>}

type OptPatch is Data:
  OptPatch{val: Maybe<&2, P.Expr>, rest: List<&2, SubVal>}

def op_val(p: OptPatch) -> Maybe<&2, P.Expr>:
  OptPatch{v, _} = p
  v

def op_rest(p: OptPatch) -> List<&2, SubVal>:
  OptPatch{_, r} = p
  r

def po_expr(o: PatchOut) -> L.Checked(P.Expr):
  match o:
    case POExpr{e, _}: Done{e}
    case _: L.error(P.Expr, "internal subquery patch error")

def po_pred(o: PatchOut) -> L.Checked(P.Pred):
  match o:
    case POPred{p, _}: Done{p}
    case _: L.error(P.Pred, "internal subquery patch error")

def po_brs(o: PatchOut) -> L.Checked(List<&2, P.CaseBranch>):
  match o:
    case POBranches{bs, _}: Done{bs}
    case _: L.error(List<&2, P.CaseBranch>, "internal subquery patch error")

def po_es(o: PatchOut) -> L.Checked(List<&2, P.Expr>):
  match o:
    case POExprs{es, _}: Done{es}
    case _: L.error(List<&2, P.Expr>, "internal subquery patch error")

def po_rest(o: PatchOut) -> List<&2, SubVal>:
  match o:
    case POExpr{_, r}: r
    case POPred{_, r}: r
    case POBranches{_, r}: r
    case POExprs{_, r}: r

def patch_opt_expr(opt: Maybe<&2, P.Expr>, vals: List<&2, SubVal>, run: P.Expr -> List<&2, SubVal> -> L.Checked(PatchOut)) -> L.Checked(OptPatch):
  match opt:
    case None{}: Done{OptPatch{None{}, vals}}
    case Some{e}:
      do L.Checked<OptPatch>:
        +o : PatchOut <- run(e, vals)
        e2 : P.Expr <- po_expr(o)
        return OptPatch{Some{e2}, po_rest(o)}

def patch_in_subval(e: P.Expr, inv: Bool, vals: List<&2, SubVal>) -> L.Checked(PatchOut):
  match vals:
    case ValIn{cs, k} <> vt: Done{POPred{P.InValues{e, cs, k, inv}, vt}}
    case _: L.error(PatchOut, "internal IN subquery mismatch")

def patch_node(fuel: Nat, mode: WalkMode, expr: P.Expr, pred: P.Pred, brs: List<&2, P.CaseBranch>, es: List<&2, P.Expr>,
    vals: List<&2, SubVal>, b_acc: List<&2, P.CaseBranch>, e_acc: List<&2, P.Expr>) -> L.Checked(PatchOut):
  match fuel:
    case 0n: L.error(PatchOut, "expression too deeply nested")
    case Succ{+f}:
      match mode:
        case WMExpr{}:
          match expr:
            case P.CastExpr{inner, target}:
              do L.Checked<PatchOut>:
                +o : PatchOut <- patch_node(f, WMExpr{}, inner, P.Always{True{}}, Nil{}, Nil{}, vals, Nil{}, Nil{})
                e2 : P.Expr <- po_expr(o)
                return POExpr{P.CastExpr{e2, target}, po_rest(o)}
            case P.CaseSearched{cbs, fb}:
              do L.Checked<PatchOut>:
                +o1 : PatchOut <- patch_node(f, WMBranches{}, P.dummy_expr(), P.Always{True{}}, cbs, Nil{}, vals, Nil{}, Nil{})
                bs2 : List<&2, P.CaseBranch> <- po_brs(o1)
                +fb_p : OptPatch <- patch_opt_expr(fb, po_rest(o1),
                  fe => vs => patch_node(f, WMExpr{}, fe, P.Always{True{}}, Nil{}, Nil{}, vs, Nil{}, Nil{}))
                return POExpr{P.CaseSearched{bs2, op_val(fb_p)}, op_rest(fb_p)}
            case P.CaseSimple{subj, cbs, fb}:
              do L.Checked<PatchOut>:
                +o0 : PatchOut <- patch_node(f, WMExpr{}, subj, P.Always{True{}}, Nil{}, Nil{}, vals, Nil{}, Nil{})
                s2 : P.Expr <- po_expr(o0)
                +o1 : PatchOut <- patch_node(f, WMBranches{}, P.dummy_expr(), P.Always{True{}}, cbs, Nil{}, po_rest(o0), Nil{}, Nil{})
                bs2 : List<&2, P.CaseBranch> <- po_brs(o1)
                +fb_p : OptPatch <- patch_opt_expr(fb, po_rest(o1),
                  fe => vs => patch_node(f, WMExpr{}, fe, P.Always{True{}}, Nil{}, Nil{}, vs, Nil{}, Nil{}))
                return POExpr{P.CaseSimple{s2, bs2, op_val(fb_p)}, op_rest(fb_p)}
            case P.PredExpr{p}:
              do L.Checked<PatchOut>:
                +o : PatchOut <- patch_node(f, WMPred{}, P.dummy_expr(), p, Nil{}, Nil{}, vals, Nil{}, Nil{})
                p2 : P.Pred <- po_pred(o)
                return POExpr{P.PredExpr{p2}, po_rest(o)}
            case P.SubqueryScalar{_}:
              match vals:
                case ValScalar{cell, kind} <> vt: Done{POExpr{P.SubqueryCell{cell, kind}, vt}}
                case _: L.error(PatchOut, "internal scalar subquery mismatch")
            case other: Done{POExpr{other, vals}}
        case WMPred{}:
          match pred:
            case P.NotPred{p}:
              do L.Checked<PatchOut>:
                +o : PatchOut <- patch_node(f, WMPred{}, P.dummy_expr(), p, Nil{}, Nil{}, vals, Nil{}, Nil{})
                p2 : P.Pred <- po_pred(o)
                return POPred{P.NotPred{p2}, po_rest(o)}
            case P.Both{l, r}:
              do L.Checked<PatchOut>:
                +o1 : PatchOut <- patch_node(f, WMPred{}, P.dummy_expr(), l, Nil{}, Nil{}, vals, Nil{}, Nil{})
                l2 : P.Pred <- po_pred(o1)
                +o2 : PatchOut <- patch_node(f, WMPred{}, P.dummy_expr(), r, Nil{}, Nil{}, po_rest(o1), Nil{}, Nil{})
                r2 : P.Pred <- po_pred(o2)
                return POPred{P.Both{l2, r2}, po_rest(o2)}
            case P.EitherTrue{l, r}:
              do L.Checked<PatchOut>:
                +o1 : PatchOut <- patch_node(f, WMPred{}, P.dummy_expr(), l, Nil{}, Nil{}, vals, Nil{}, Nil{})
                l2 : P.Pred <- po_pred(o1)
                +o2 : PatchOut <- patch_node(f, WMPred{}, P.dummy_expr(), r, Nil{}, Nil{}, po_rest(o1), Nil{}, Nil{})
                r2 : P.Pred <- po_pred(o2)
                return POPred{P.EitherTrue{l2, r2}, po_rest(o2)}
            case P.IsNull{e, inv}:
              do L.Checked<PatchOut>:
                +o : PatchOut <- patch_node(f, WMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, vals, Nil{}, Nil{})
                e2 : P.Expr <- po_expr(o)
                return POPred{P.IsNull{e2, inv}, po_rest(o)}
            case P.CmpExpr{l, op, r}:
              do L.Checked<PatchOut>:
                +o1 : PatchOut <- patch_node(f, WMExpr{}, l, P.Always{True{}}, Nil{}, Nil{}, vals, Nil{}, Nil{})
                l2 : P.Expr <- po_expr(o1)
                +o2 : PatchOut <- patch_node(f, WMExpr{}, r, P.Always{True{}}, Nil{}, Nil{}, po_rest(o1), Nil{}, Nil{})
                r2 : P.Expr <- po_expr(o2)
                return POPred{P.CmpExpr{l2, op, r2}, po_rest(o2)}
            case P.LikePred{e, pat, esc, ci, inv}:
              do L.Checked<PatchOut>:
                +o1 : PatchOut <- patch_node(f, WMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, vals, Nil{}, Nil{})
                e2 : P.Expr <- po_expr(o1)
                +o2 : PatchOut <- patch_node(f, WMExpr{}, pat, P.Always{True{}}, Nil{}, Nil{}, po_rest(o1), Nil{}, Nil{})
                p2 : P.Expr <- po_expr(o2)
                +ep : OptPatch <- patch_opt_expr(esc, po_rest(o2),
                  ee => vs => patch_node(f, WMExpr{}, ee, P.Always{True{}}, Nil{}, Nil{}, vs, Nil{}, Nil{}))
                return POPred{P.LikePred{e2, p2, op_val(ep), ci, inv}, op_rest(ep)}
            case P.InList{e, items, inv}:
              do L.Checked<PatchOut>:
                +o1 : PatchOut <- patch_node(f, WMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, vals, Nil{}, Nil{})
                e2 : P.Expr <- po_expr(o1)
                +o2 : PatchOut <- patch_node(f, WMExprs{}, P.dummy_expr(), P.Always{True{}}, Nil{}, items, po_rest(o1), Nil{}, Nil{})
                is2 : List<&2, P.Expr> <- po_es(o2)
                return POPred{P.InList{e2, is2, inv}, po_rest(o2)}
            case P.InSubquery{e, _, inv}:
              do L.Checked<PatchOut>:
                +o1 : PatchOut <- patch_node(f, WMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, vals, Nil{}, Nil{})
                e2 : P.Expr <- po_expr(o1)
                patch_in_subval(e2, inv, po_rest(o1))
            case P.InValues{e, vs, ek, inv}:
              do L.Checked<PatchOut>:
                +o1 : PatchOut <- patch_node(f, WMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, vals, Nil{}, Nil{})
                e2 : P.Expr <- po_expr(o1)
                return POPred{P.InValues{e2, vs, ek, inv}, po_rest(o1)}
            case P.BetweenPred{e, lo, hi, inv}:
              do L.Checked<PatchOut>:
                +o1 : PatchOut <- patch_node(f, WMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, vals, Nil{}, Nil{})
                e2 : P.Expr <- po_expr(o1)
                +o2 : PatchOut <- patch_node(f, WMExpr{}, lo, P.Always{True{}}, Nil{}, Nil{}, po_rest(o1), Nil{}, Nil{})
                lo2 : P.Expr <- po_expr(o2)
                +o3 : PatchOut <- patch_node(f, WMExpr{}, hi, P.Always{True{}}, Nil{}, Nil{}, po_rest(o2), Nil{}, Nil{})
                hi2 : P.Expr <- po_expr(o3)
                return POPred{P.BetweenPred{e2, lo2, hi2, inv}, po_rest(o3)}
            case P.ExistsSubquery{_, inv}:
              match vals:
                case ValExists{ne} <> vt: Done{POPred{P.Always{Bool.xor(ne, inv)}, vt}}
                case _: L.error(PatchOut, "internal EXISTS subquery mismatch")
            case other: Done{POPred{other, vals}}
        case WMBranches{}:
          match brs:
            case Nil{}: Done{POBranches{List.reverse(&2, P.CaseBranch, b_acc), vals}}
            case P.WhenPred{c, r} <> rest:
              do L.Checked<PatchOut>:
                +o1 : PatchOut <- patch_node(f, WMPred{}, P.dummy_expr(), c, Nil{}, Nil{}, vals, Nil{}, Nil{})
                c2 : P.Pred <- po_pred(o1)
                +o2 : PatchOut <- patch_node(f, WMExpr{}, r, P.Always{True{}}, Nil{}, Nil{}, po_rest(o1), Nil{}, Nil{})
                r2 : P.Expr <- po_expr(o2)
                patch_node(f, WMBranches{}, P.dummy_expr(), P.Always{True{}}, rest, Nil{}, po_rest(o2), P.WhenPred{c2, r2} <> b_acc, Nil{})
            case P.WhenVal{v, r} <> rest:
              do L.Checked<PatchOut>:
                +o1 : PatchOut <- patch_node(f, WMExpr{}, v, P.Always{True{}}, Nil{}, Nil{}, vals, Nil{}, Nil{})
                v2 : P.Expr <- po_expr(o1)
                +o2 : PatchOut <- patch_node(f, WMExpr{}, r, P.Always{True{}}, Nil{}, Nil{}, po_rest(o1), Nil{}, Nil{})
                r2 : P.Expr <- po_expr(o2)
                patch_node(f, WMBranches{}, P.dummy_expr(), P.Always{True{}}, rest, Nil{}, po_rest(o2), P.WhenVal{v2, r2} <> b_acc, Nil{})
        case WMExprs{}:
          match es:
            case Nil{}: Done{POExprs{List.reverse(&2, P.Expr, e_acc), vals}}
            case h <> t:
              do L.Checked<PatchOut>:
                +o : PatchOut <- patch_node(f, WMExpr{}, h, P.Always{True{}}, Nil{}, Nil{}, vals, Nil{}, Nil{})
                h2 : P.Expr <- po_expr(o)
                patch_node(f, WMExprs{}, P.dummy_expr(), P.Always{True{}}, Nil{}, t, po_rest(o), Nil{}, h2 <> e_acc)

def patch_pred(p: P.Pred, vals: List<&2, SubVal>) -> L.Checked(P.Pred):
  do L.Checked<P.Pred>:
    o : PatchOut <- patch_node(512n, WMPred{}, P.dummy_expr(), p, Nil{}, Nil{}, vals, Nil{}, Nil{})
    po_pred(o)

def patch_items_go(sitems: List<&2, P.SelectItem>, vals: List<&2, SubVal>, acc: List<&2, P.SelectItem>) -> L.Checked(List<&2, P.SelectItem>):
  match sitems:
    case Nil{}: Done{List.reverse(&2, P.SelectItem, acc)}
    case P.SelectProj{P.Item{e, a, c}} <> rest:
      do L.Checked<List<&2, P.SelectItem>>:
        +o : PatchOut <- patch_node(512n, WMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, vals, Nil{}, Nil{})
        e2 : P.Expr <- po_expr(o)
        patch_items_go(rest, po_rest(o), P.SelectProj{P.Item{e2, a, c}} <> acc)
    case item <> rest: patch_items_go(rest, vals, item <> acc)

def patch_items(sitems: List<&2, P.SelectItem>, vals: List<&2, SubVal>) -> L.Checked(List<&2, P.SelectItem>):
  patch_items_go(sitems, vals, Nil{})

def extract_single_col_cells_go(rows: T.Rows, acc: List<&2, T.Cell>) -> L.Checked(List<&2, T.Cell>):
  match rows:
    case Nil{}: Done{List.reverse(&2, T.Cell, acc)}
    case (c <> Nil{}) <> rest: extract_single_col_cells_go(rest, c <> acc)
    case _ <> _: L.error(List<&2, T.Cell>, "subquery row width mismatch")

def scalar_from_rows(rows: T.Rows, kind: String) -> L.Checked(SubVal):
  match rows:
    case Nil{}: Done{ValScalar{T.Null{}, kind}}
    case (c <> Nil{}) <> Nil{}: Done{ValScalar{c, kind}}
    case _ <> Nil{}: L.error(SubVal, "scalar subquery must return exactly one column")
    case _ <> _ <> _: L.error(SubVal, "scalar subquery returned more than one row")

def table_to_subval(task: SubTask, table: T.Table) -> L.Checked(SubVal):
  match task table:
    case TaskExists{_} T.Table{_, rows}: Done{ValExists{Bool.not(List.is_empty(&2, Row, rows))}}
    case TaskScalar{_} T.Table{cols, rows}:
      match cols:
        case T.Column{_, kind} <> Nil{}: scalar_from_rows(rows, kind)
        case _: L.error(SubVal, "scalar subquery must return exactly one column")
    case TaskIn{_} T.Table{cols, rows}:
      match cols:
        case T.Column{_, kind} <> Nil{}:
          do L.Checked<SubVal>:
            cells : List<&2, T.Cell> <- extract_single_col_cells_go(rows, Nil{})
            return ValIn{cells, kind}
        case _: L.error(SubVal, "IN subquery must return exactly one column")

# --- JOIN Execution Loop ---

def join_keep_matched(keep: Bool, matched: Bool) -> Bool:
  match keep:
    case True{}: True{}
    case False{}: matched

def join_keep_acc(keep: Bool, combined: Row, acc: T.Rows) -> T.Rows:
  match keep:
    case True{}: combined <> acc
    case False{}: acc

def join_one_left(rrows: T.Rows, +lrow: Row, +pred: E.BPred, +outer_row: Row, +kind: JoinKind, +null_right: Row,
    +matched: Bool, +acc: T.Rows) -> L.Checked(T.Rows):
  match rrows:
    case Nil{}:
      match kind matched:
        case LeftJoin{} False{}: Done{List.append(&2, T.Cell, lrow, null_right) <> acc}
        case _ _: Done{acc}
    case rrow <> rest:
      +combined = List.append(&2, T.Cell, lrow, rrow)
      do L.Checked<T.Rows>:
        +keep : Bool <- E.eval_bpred(pred, combined, outer_row, Nil{})
        join_one_left(rest, lrow, pred, outer_row, kind, null_right, join_keep_matched(keep, matched), join_keep_acc(keep, combined, acc))

def join_rows_go(lrows: T.Rows, +rrows: T.Rows, +null_right: Row, +pred: E.BPred, +outer_row: Row, +kind: JoinKind,
    acc: T.Rows) -> L.Checked(T.Rows):
  match lrows:
    case Nil{}: Done{List.reverse(&2, Row, acc)}
    case lrow <> rest:
      do L.Checked<T.Rows>:
        next : T.Rows <- join_one_left(rrows, lrow, pred, outer_row, kind, null_right, False{}, acc)
        join_rows_go(rest, rrows, null_right, pred, outer_row, kind, next)

# --- Query Clause Decomposition ---

type SelectClauses is Data:
  SelectClauses{
    sitems: List<&2, P.SelectItem>,
    has_from: Bool,
    from_tokens: L.Tokens,
    has_where: Bool,
    where_tokens: L.Tokens,
    has_group: Bool,
    group_tokens: L.Tokens,
    has_having: Bool,
    having_tokens: L.Tokens,
    has_order: Bool,
    order_tokens: L.Tokens
  }

def cl_sitems(c: SelectClauses) -> List<&2, P.SelectItem>:
  SelectClauses{x, _, _, _, _, _, _, _, _, _, _} = c
  x

def cl_has_from(c: SelectClauses) -> Bool:
  SelectClauses{_, x, _, _, _, _, _, _, _, _, _} = c
  x

def cl_from_tokens(c: SelectClauses) -> L.Tokens:
  SelectClauses{_, _, x, _, _, _, _, _, _, _, _} = c
  x

def cl_has_where(c: SelectClauses) -> Bool:
  SelectClauses{_, _, _, x, _, _, _, _, _, _, _} = c
  x

def cl_where_tokens(c: SelectClauses) -> L.Tokens:
  SelectClauses{_, _, _, _, x, _, _, _, _, _, _} = c
  x

def cl_has_group(c: SelectClauses) -> Bool:
  SelectClauses{_, _, _, _, _, x, _, _, _, _, _} = c
  x

def cl_group_tokens(c: SelectClauses) -> L.Tokens:
  SelectClauses{_, _, _, _, _, _, x, _, _, _, _} = c
  x

def cl_has_having(c: SelectClauses) -> Bool:
  SelectClauses{_, _, _, _, _, _, _, x, _, _, _} = c
  x

def cl_having_tokens(c: SelectClauses) -> L.Tokens:
  SelectClauses{_, _, _, _, _, _, _, _, x, _, _} = c
  x

def cl_has_order(c: SelectClauses) -> Bool:
  SelectClauses{_, _, _, _, _, _, _, _, _, x, _} = c
  x

def cl_order_tokens(c: SelectClauses) -> L.Tokens:
  SelectClauses{_, _, _, _, _, _, _, _, _, _, x} = c
  x

def has_star_item(sitems: List<&2, P.SelectItem>) -> Bool:
  match sitems:
    case Nil{}: False{}
    case P.SelectStar{} <> _: True{}
    case P.SelectTableStar{_} <> _: True{}
    case _ <> rest: has_star_item(rest)

def split_from_clause(s: P.Split, has_where: Bool, where_ts: L.Tokens, has_group: Bool, group_ts: L.Tokens, has_having: Bool, having_ts: L.Tokens, has_order: Bool, order_ts: L.Tokens) -> L.Checked(SelectClauses):
  P.BeforeAfter{items_ts, +has_from, from_ts} = s
  do L.Checked<SelectClauses>:
    +sitems : List<&2, P.SelectItem> <- P.select_items(P.segments(items_ts, Nil{}, Nil{}))
    _ : Unit <- P.expect(Unit, has_from || Bool.not(has_star_item(sitems)), Unit{}, "SELECT * requires a FROM clause")
    return SelectClauses{sitems, has_from, from_ts, has_where, where_ts, has_group, group_ts, has_having, having_ts, has_order, order_ts}

def split_where_clause(s: P.Split, has_group: Bool, group_ts: L.Tokens, has_having: Bool, having_ts: L.Tokens, has_order: Bool, order_ts: L.Tokens) -> L.Checked(SelectClauses):
  P.BeforeAfter{body, has_where, where_ts} = s
  split_from_clause(P.split(body, L.Keyword{"FROM"}), has_where, where_ts, has_group, group_ts, has_having, having_ts, has_order, order_ts)

def split_group_clause(s: P.Split, has_having: Bool, having_ts: L.Tokens, has_order: Bool, order_ts: L.Tokens) -> L.Checked(SelectClauses):
  P.BeforeAfter{body, has_group, group_ts} = s
  split_where_clause(P.split(body, L.Keyword{"WHERE"}), has_group, group_ts, has_having, having_ts, has_order, order_ts)

def split_having_clause(s: P.Split, has_order: Bool, order_ts: L.Tokens) -> L.Checked(SelectClauses):
  P.BeforeAfter{body, has_having, having_ts} = s
  split_group_clause(P.split(body, L.Keyword{"GROUP"}), has_having, having_ts, has_order, order_ts)

def split_order_clause(s: P.Split) -> L.Checked(SelectClauses):
  P.BeforeAfter{body, has_order, order_ts} = s
  split_having_clause(P.split(body, L.Keyword{"HAVING"}), has_order, order_ts)

def split_clauses(rest: L.Tokens) -> L.Checked(SelectClauses):
  split_order_clause(P.split(rest, L.Keyword{"ORDER"}))

def parse_opt_pred(found: Bool, ts: L.Tokens) -> L.Checked(Maybe<&2, P.Pred>):
  match found:
    case False{}: Done{None{}}
    case True{}:
      do L.Checked<Maybe<&2, P.Pred>>:
        p : P.Pred <- P.parse_pred_full(ts)
        return Some{p}

# --- Unified Lexicographically-Terminating Query Engine ---

type ExecMode is Data:
  MQuery{}
  MCtes{}
  MJoins{}
  MTasks{}
  MCorrWhere{}
  MCorrSelect{}

type ExecOut is Data:
  OutTable{table: T.Table}
  OutScoped{scoped: G.ScopedTable}
  OutVals{vals: List<&2, SubVal>}
  OutRows{rows: T.Rows}

def out_table(o: ExecOut) -> L.Checked(T.Table):
  match o:
    case OutTable{t}: Done{t}
    case _: L.error(T.Table, "internal query engine error")

def out_scoped(o: ExecOut) -> L.Checked(G.ScopedTable):
  match o:
    case OutScoped{s}: Done{s}
    case _: L.error(G.ScopedTable, "internal query engine error")

def out_vals(o: ExecOut) -> L.Checked(List<&2, SubVal>):
  match o:
    case OutVals{vs}: Done{vs}
    case _: L.error(List<&2, SubVal>, "internal query engine error")

def out_rows(o: ExecOut) -> L.Checked(T.Rows):
  match o:
    case OutRows{rs}: Done{rs}
    case _: L.error(T.Rows, "internal query engine error")

def st_scope(st: G.ScopedTable) -> E.Scope:
  G.ScopedTable{sc, _} = st
  sc

def st_rows(st: G.ScopedTable) -> T.Rows:
  G.ScopedTable{_, rs} = st
  rs

def wp_ctes(wp: WithPlan) -> List<&2, CteDef>:
  WithPlan{cs, _} = wp
  cs

def wp_body(wp: WithPlan) -> L.Tokens:
  WithPlan{_, b} = wp
  b

def plan_outputs(plan: E.SelectPlan) -> List<&2, E.Output>:
  E.SelectPlan{outs, _} = plan
  outs

def plan_specs(plan: E.SelectPlan) -> List<&2, E.AggSpec>:
  E.SelectPlan{_, sp} = plan
  sp

def finish_order(has_order: Bool, order_ts: L.Tokens, st: G.ScopedTable) -> L.Checked(T.Table):
  match has_order st:
    case False{} G.ScopedTable{sc, rs}: Done{T.Table{E.scope_columns(sc), rs}}
    case True{} G.ScopedTable{sc, rs}: O.apply_scoped(order_ts, sc, rs)

def eval_non_derived_source(sh: SourceShape, tables: List<&2, Entry>) -> L.Checked(G.ScopedTable):
  match sh:
    case SrcTable{+name, alias}:
      do L.Checked<G.ScopedTable>:
        t : T.Table <- lookup(tables, name, False{})
        return scope_table(t, table_qual(name, alias))
    case SrcParquet{path, alias}:
      do L.Checked<G.ScopedTable>:
        t : T.Table <- lookup(tables, path, True{})
        return scope_table(t, alias)
    case SrcRange{raw, alias, cname}:
      do L.Checked<G.ScopedTable>:
        lit : P.Literal <- P.integer(raw, False{})
        t : T.Table <- range_table(lit, cname)
        return scope_table(t, alias)
    case SrcValues{inner, alias, cnames}:
      do L.Checked<G.ScopedTable>:
        t : T.Table <- eval_values_table(inner, cnames)
        return scope_table(t, Some{alias})
    case SrcDerived{_, _}: L.error(G.ScopedTable, "internal derived source error")

def run_source_with(sh: SourceShape, tables: List<&2, Entry>, run_sub: L.Tokens -> L.Checked(T.Table)) -> L.Checked(G.ScopedTable):
  match sh:
    case SrcDerived{inner, alias}:
      do L.Checked<G.ScopedTable>:
        t : T.Table <- run_sub(inner)
        return scope_table(t, alias)
    case other: eval_non_derived_source(other, tables)

def eval_from_opt(has_from: Bool, from_ts: L.Tokens, run_from: L.Tokens -> L.Checked(G.ScopedTable)) -> L.Checked(G.ScopedTable):
  match has_from:
    case False{}: Done{G.ScopedTable{Nil{}, Nil{} <> Nil{}}}
    case True{}: run_from(from_ts)

def join_step_apply(jk: JoinKind, left: G.ScopedTable, right: G.ScopedTable, on_pred: P.Pred, outer: Maybe<&2, E.Scope>, outer_row: Row) -> L.Checked(G.ScopedTable):
  G.ScopedTable{lscope, lrows} = left
  G.ScopedTable{+rscope, rrows} = right
  +combined_scope : E.Scope = List.append(&2, E.ScopeCol, lscope, rscope)
  do L.Checked<G.ScopedTable>:
    bp : E.BPred <- W.bind_where_pred(on_pred, combined_scope, outer)
    +null_right : Row = make_null_row(List.length(&2, E.ScopeCol, rscope))
    rows : T.Rows <- join_rows_go(lrows, rrows, null_right, bp, outer_row, jk, Nil{})
    return G.ScopedTable{combined_scope, rows}

def resolve_on_pred(tasks: List<&2, SubTask>, on_raw: P.Pred, run_tasks: List<&2, SubTask> -> L.Checked(List<&2, SubVal>)) -> L.Checked(P.Pred):
  match tasks:
    case Nil{}: Done{on_raw}
    case ts:
      do L.Checked<P.Pred>:
        vs : List<&2, SubVal> <- run_tasks(ts)
        patch_pred(on_raw, vs)

def filter_where_empty_scope(empty: Bool, err: U32 & String, pred: P.Pred, tasks: List<&2, SubTask>,
    run_corr: P.Pred -> List<&2, SubTask> -> L.Checked(T.Rows)) -> L.Checked(T.Rows):
  match empty:
    case True{}: Fail{err}
    case False{}: run_corr(pred, tasks)

def filter_where_sub(res: L.Checked(List<&2, SubVal>), pred: P.Pred, tasks: List<&2, SubTask>, +scope: E.Scope, rows: T.Rows,
    outer: Maybe<&2, E.Scope>, outer_row: Row, run_corr: P.Pred -> List<&2, SubTask> -> L.Checked(T.Rows)) -> L.Checked(T.Rows):
  match res:
    case Done{vals}:
      do L.Checked<T.Rows>:
        patched : P.Pred <- patch_pred(pred, vals)
        W.apply_pred(rows, patched, scope, outer, outer_row)
    case Fail{err}: filter_where_empty_scope(List.is_empty(&2, E.ScopeCol, scope), err, pred, tasks, run_corr)

def filter_where_tasks(tasks: List<&2, SubTask>, pred: P.Pred, +scope: E.Scope, rows: T.Rows, outer: Maybe<&2, E.Scope>, outer_row: Row,
    run_uncorr: List<&2, SubTask> -> L.Checked(List<&2, SubVal>),
    run_corr: P.Pred -> List<&2, SubTask> -> L.Checked(T.Rows)) -> L.Checked(T.Rows):
  match tasks:
    case Nil{}: W.apply_pred(rows, pred, scope, outer, outer_row)
    case +ts: filter_where_sub(run_uncorr(ts), pred, ts, scope, rows, outer, outer_row, run_corr)

def filter_by_where(has_where: Bool, where_ts: L.Tokens, scope: E.Scope, rows: T.Rows, outer: Maybe<&2, E.Scope>, outer_row: Row,
    run_uncorr: List<&2, SubTask> -> L.Checked(List<&2, SubVal>),
    run_corr: P.Pred -> List<&2, SubTask> -> L.Checked(T.Rows)) -> L.Checked(T.Rows):
  match has_where:
    case False{}: Done{rows}
    case True{}:
      do L.Checked<T.Rows>:
        +pred : P.Pred <- P.parse_pred_full(where_ts)
        filter_where_tasks(collect_pred_tasks(pred), pred, scope, rows, outer, outer_row, run_uncorr, run_corr)

def resolve_having_tasks(tasks: List<&2, SubTask>, hp: P.Pred, run_uncorr: List<&2, SubTask> -> L.Checked(List<&2, SubVal>)) -> L.Checked(Maybe<&2, P.Pred>):
  match tasks:
    case Nil{}: Done{Some{hp}}
    case ts:
      do L.Checked<Maybe<&2, P.Pred>>:
        vals : List<&2, SubVal> <- run_uncorr(ts)
        patched : P.Pred <- patch_pred(hp, vals)
        return Some{patched}

def resolve_opt_having(hopt: Maybe<&2, P.Pred>, run_uncorr: List<&2, SubTask> -> L.Checked(List<&2, SubVal>)) -> L.Checked(Maybe<&2, P.Pred>):
  match hopt:
    case None{}: Done{None{}}
    case Some{+hp}: resolve_having_tasks(collect_pred_tasks(hp), hp, run_uncorr)

def can_corr_select(grouped: Bool, having_opt: Maybe<&2, P.Pred>, scope: E.Scope) -> Bool:
  Bool.not(grouped) && Maybe.is_none(&2, P.Pred, having_opt) && Bool.not(List.is_empty(&2, E.ScopeCol, scope))

def project_corr_branch(ok: Bool, err: U32 & String, sitems: List<&2, P.SelectItem>, tasks: List<&2, SubTask>,
    run_corr: List<&2, P.SelectItem> -> List<&2, SubTask> -> L.Checked(G.ScopedTable)) -> L.Checked(G.ScopedTable):
  match ok:
    case False{}: Fail{err}
    case True{}: run_corr(sitems, tasks)

def project_sub_res(res: L.Checked(List<&2, SubVal>), +grouped: Bool, group_ts: L.Tokens, sitems: List<&2, P.SelectItem>,
    tasks: List<&2, SubTask>, +having_opt: Maybe<&2, P.Pred>, +scope: E.Scope, outer: Maybe<&2, E.Scope>, rows: T.Rows, outer_row: Row,
    run_corr: List<&2, P.SelectItem> -> List<&2, SubTask> -> L.Checked(G.ScopedTable)) -> L.Checked(G.ScopedTable):
  match res:
    case Done{vals}:
      do L.Checked<G.ScopedTable>:
        patched : List<&2, P.SelectItem> <- patch_items(sitems, vals)
        G.project_scoped(grouped, group_ts, patched, having_opt, scope, outer, rows, outer_row)
    case Fail{err}: project_corr_branch(can_corr_select(grouped, having_opt, scope), err, sitems, tasks, run_corr)

def project_tasks(tasks: List<&2, SubTask>, grouped: Bool, group_ts: L.Tokens, sitems: List<&2, P.SelectItem>, having_opt: Maybe<&2, P.Pred>,
    scope: E.Scope, outer: Maybe<&2, E.Scope>, rows: T.Rows, outer_row: Row,
    run_uncorr: List<&2, SubTask> -> L.Checked(List<&2, SubVal>),
    run_corr: List<&2, P.SelectItem> -> List<&2, SubTask> -> L.Checked(G.ScopedTable)) -> L.Checked(G.ScopedTable):
  match tasks:
    case Nil{}: G.project_scoped(grouped, group_ts, sitems, having_opt, scope, outer, rows, outer_row)
    case +ts: project_sub_res(run_uncorr(ts), grouped, group_ts, sitems, ts, having_opt, scope, outer, rows, outer_row, run_corr)

def project_with_subs(grouped: Bool, group_ts: L.Tokens, +sitems: List<&2, P.SelectItem>, having_opt: Maybe<&2, P.Pred>,
    scope: E.Scope, outer: Maybe<&2, E.Scope>, rows: T.Rows, outer_row: Row,
    run_uncorr: List<&2, SubTask> -> L.Checked(List<&2, SubVal>),
    run_corr: List<&2, P.SelectItem> -> List<&2, SubTask> -> L.Checked(G.ScopedTable)) -> L.Checked(G.ScopedTable):
  project_tasks(collect_items_tasks(sitems), grouped, group_ts, sitems, having_opt, scope, outer, rows, outer_row, run_uncorr, run_corr)

def check_non_empty_rows_corr(is_empty: Bool, run_empty: Unit -> L.Checked(T.Rows), run_loop: Unit -> L.Checked(T.Rows)) -> L.Checked(T.Rows):
  match is_empty:
    case True{}: run_empty(Unit{})
    case False{}: run_loop(Unit{})

def check_non_empty_sel_corr(is_empty: Bool, run_empty: Unit -> L.Checked(G.ScopedTable), run_loop: Unit -> L.Checked(G.ScopedTable)) -> L.Checked(G.ScopedTable):
  match is_empty:
    case True{}: run_empty(Unit{})
    case False{}: run_loop(Unit{})

def corr_where_keep(keep: Bool, row: Row, acc: T.Rows) -> T.Rows:
  match keep:
    case True{}: row <> acc
    case False{}: acc

def trim_end(reversed: L.Tokens) -> L.Tokens:
  match reversed:
    case L.Symbol{59} <> t: List.reverse(&2, L.Token, t)
    case ts: List.reverse(&2, L.Token, ts)

def query_kind_select(is_sel: Bool, tail: L.Tokens, on_select: L.Tokens -> L.Checked(ExecOut)) -> L.Checked(ExecOut):
  match is_sel:
    case True{}: on_select(tail)
    case False{}: L.error(ExecOut, "expected SELECT")

def query_kind_with(is_with: Bool, kw: String, tail: L.Tokens,
    on_with: L.Tokens -> L.Checked(ExecOut), on_select: L.Tokens -> L.Checked(ExecOut)) -> L.Checked(ExecOut):
  match is_with:
    case True{}: on_with(tail)
    case False{}: query_kind_select(String.eq(kw, "SELECT"), tail, on_select)

def dispatch_query_tokens(trimmed: L.Tokens, on_with: L.Tokens -> L.Checked(ExecOut), on_select: L.Tokens -> L.Checked(ExecOut)) -> L.Checked(ExecOut):
  match trimmed:
    case L.Keyword{+kw} <> tail: query_kind_with(String.eq(kw, "WITH"), kw, tail, on_with, on_select)
    case _: L.error(ExecOut, "expected SELECT")

def pick_out_scope(existing: Maybe<&2, E.Scope>, candidate: E.Scope) -> Maybe<&2, E.Scope>:
  match existing:
    case Some{sc}: Some{sc}
    case None{}: Some{candidate}

def unwrap_out_scope(opt: Maybe<&2, E.Scope>) -> E.Scope:
  match opt:
    case Some{sc}: sc
    case None{}: Nil{}

def exec_sql(fuel: Nat, mode: ExecMode,
    ctes: List<&2, CteDef>, joins: List<&2, JoinPart>, tasks: List<&2, SubTask>, rows: T.Rows,
    tokens: L.Tokens, +tables: List<&2, Entry>, +outer: Maybe<&2, E.Scope>, +outer_row: Row,
    +seen: List<&2, String>, join_acc: G.ScopedTable, vals_rev: List<&2, SubVal>,
    +corr_pred: P.Pred, +corr_items: List<&2, P.SelectItem>, +corr_tasks: List<&2, SubTask>,
    +corr_scope: E.Scope, rows_rev: T.Rows, sel_scope: Maybe<&2, E.Scope>) -> L.Checked(ExecOut):
  match fuel:
    case 0n: L.error(ExecOut, "query nesting depth limit exceeded")
    case Succ{+f}:
      match mode:
        case MQuery{}:
          dispatch_query_tokens(trim_end(List.reverse(&2, L.Token, tokens)),
            wt => do L.Checked<ExecOut>:
              +wp : WithPlan <- parse_with(wt)
              exec_sql(f, MCtes{}, wp_ctes(wp), Nil{}, Nil{}, Nil{},
                wp_body(wp), tables, outer, outer_row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{}),
            st => do L.Checked<ExecOut>:
              +cl : SelectClauses <- split_clauses(st)
              +from_st : G.ScopedTable <- eval_from_opt(cl_has_from(cl), cl_from_tokens(cl),
                fts => do L.Checked<G.ScopedTable>:
                  +fp : FromPlan <- parse_from(fts)
                  base_sh : SourceShape <- parse_source_shape(fp_base(fp))
                  base_st : G.ScopedTable <- run_source_with(base_sh, tables,
                    sub => do L.Checked<T.Table>:
                      o : ExecOut <- exec_sql(f, MQuery{}, Nil{}, Nil{}, Nil{}, Nil{},
                        sub, tables, outer, outer_row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                        P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
                      out_table(o))
                  jo : ExecOut <- exec_sql(f, MJoins{}, Nil{}, fp_joins(fp), Nil{}, Nil{},
                    Nil{}, tables, outer, outer_row, Nil{}, base_st, Nil{},
                    P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
                  out_scoped(jo))
              +fscope : E.Scope = st_scope(from_st)
              +frows : T.Rows = st_rows(from_st)
              +wrows : T.Rows <- filter_by_where(cl_has_where(cl), cl_where_tokens(cl), fscope, frows, outer, outer_row,
                ts => do L.Checked<List<&2, SubVal>>:
                  o : ExecOut <- exec_sql(f, MTasks{}, Nil{}, Nil{}, ts, Nil{},
                    Nil{}, tables, outer, outer_row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                    P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
                  out_vals(o),
                +cp => +ct => check_non_empty_rows_corr(List.is_empty(&2, Row, frows),
                  _ => do L.Checked<T.Rows>:
                    nr : Row = make_null_row(List.length(&2, E.ScopeCol, fscope))
                    o : ExecOut <- exec_sql(f, MTasks{}, Nil{}, Nil{}, ct, Nil{},
                      Nil{}, tables, Some{fscope}, nr, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                      P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
                    vs : List<&2, SubVal> <- out_vals(o)
                    pp : P.Pred <- patch_pred(cp, vs)
                    _ : E.BPred <- W.bind_where_pred(pp, fscope, outer)
                    return Nil{},
                  _ => do L.Checked<T.Rows>:
                    o : ExecOut <- exec_sql(f, MCorrWhere{}, Nil{}, Nil{}, Nil{}, frows,
                      Nil{}, tables, outer, outer_row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                      cp, Nil{}, ct, fscope, Nil{}, None{})
                    out_rows(o)))
              hopt_raw : Maybe<&2, P.Pred> <- parse_opt_pred(cl_has_having(cl), cl_having_tokens(cl))
              hopt : Maybe<&2, P.Pred> <- resolve_opt_having(hopt_raw,
                ts => do L.Checked<List<&2, SubVal>>:
                  o : ExecOut <- exec_sql(f, MTasks{}, Nil{}, Nil{}, ts, Nil{},
                    Nil{}, tables, outer, outer_row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                    P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
                  out_vals(o))
              projected : G.ScopedTable <- project_with_subs(cl_has_group(cl), cl_group_tokens(cl), cl_sitems(cl), hopt, fscope, outer, wrows, outer_row,
                ts => do L.Checked<List<&2, SubVal>>:
                  o : ExecOut <- exec_sql(f, MTasks{}, Nil{}, Nil{}, ts, Nil{},
                    Nil{}, tables, outer, outer_row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                    P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
                  out_vals(o),
                +si => +ct => check_non_empty_sel_corr(List.is_empty(&2, Row, wrows),
                  _ => do L.Checked<G.ScopedTable>:
                    nr : Row = make_null_row(List.length(&2, E.ScopeCol, fscope))
                    o : ExecOut <- exec_sql(f, MTasks{}, Nil{}, Nil{}, ct, Nil{},
                      Nil{}, tables, Some{fscope}, nr, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                      P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
                    vs : List<&2, SubVal> <- out_vals(o)
                    psi : List<&2, P.SelectItem> <- patch_items(si, vs)
                    +pl : E.SelectPlan <- E.bind_select_items(psi, fscope, outer)
                    _ : Unit <- P.expect(Unit, Bool.not(E.has_agg_specs(plan_specs(pl))), Unit{}, "aggregates not supported alongside correlated SELECT subqueries")
                    return G.ScopedTable{E.output_scope(plan_outputs(pl)), Nil{}},
                  _ => do L.Checked<G.ScopedTable>:
                    o : ExecOut <- exec_sql(f, MCorrSelect{}, Nil{}, Nil{}, Nil{}, wrows,
                      Nil{}, tables, outer, outer_row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                      P.Always{True{}}, si, ct, fscope, Nil{}, None{})
                    out_scoped(o)))
              final_tbl : T.Table <- finish_order(cl_has_order(cl), cl_order_tokens(cl), projected)
              return OutTable{final_tbl})
        case MCtes{}:
          match ctes:
            case Nil{}:
              exec_sql(f, MQuery{}, Nil{}, Nil{}, Nil{}, Nil{},
                tokens, tables, outer, outer_row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
            case CteDef{+cname, ccols, cquery} <> rest_ctes:
              +upper = String.to_upper(cname)
              do L.Checked<ExecOut>:
                _ : Unit <- P.expect(Unit, Bool.not(List.contains(~String, ~String.eq, seen, upper)), Unit{}, "duplicate CTE name in WITH clause")
                o : ExecOut <- exec_sql(f, MQuery{}, Nil{}, Nil{}, Nil{}, Nil{},
                  cquery, tables, outer, outer_row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                  P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
                t_raw : T.Table <- out_table(o)
                t_named : T.Table <- apply_cte_cols(result_types(t_raw), ccols)
                exec_sql(Succ{f}, MCtes{}, rest_ctes, Nil{}, Nil{}, Nil{},
                  tokens, Entry{cname, t_named} <> tables, outer, outer_row, upper <> seen, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                  P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
        case MJoins{}:
          match joins:
            case Nil{}: Done{OutScoped{join_acc}}
            case JoinPart{jk, src_ts, on_ts} <> rest_joins:
              do L.Checked<ExecOut>:
                sh : SourceShape <- parse_source_shape(src_ts)
                right_st : G.ScopedTable <- run_source_with(sh, tables,
                  sub => do L.Checked<T.Table>:
                    o : ExecOut <- exec_sql(f, MQuery{}, Nil{}, Nil{}, Nil{}, Nil{},
                      sub, tables, outer, outer_row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                      P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
                    out_table(o))
                +on_raw : P.Pred <- P.parse_pred_full(on_ts)
                on_pred : P.Pred <- resolve_on_pred(collect_pred_tasks(on_raw), on_raw,
                  ts => do L.Checked<List<&2, SubVal>>:
                    vo : ExecOut <- exec_sql(f, MTasks{}, Nil{}, Nil{}, ts, Nil{},
                      Nil{}, tables, outer, outer_row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                      P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
                    out_vals(vo))
                next_st : G.ScopedTable <- join_step_apply(jk, join_acc, right_st, on_pred, outer, outer_row)
                exec_sql(Succ{f}, MJoins{}, ctes, rest_joins, tasks, rows,
                  Nil{}, tables, outer, outer_row, Nil{}, next_st, Nil{},
                  P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
        case MTasks{}:
          match tasks:
            case Nil{}: Done{OutVals{List.reverse(&2, SubVal, vals_rev)}}
            case +task <> rest_tasks:
              do L.Checked<ExecOut>:
                o : ExecOut <- exec_sql(f, MQuery{}, Nil{}, Nil{}, Nil{}, Nil{},
                  subtask_tokens(task), tables, outer, outer_row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                  P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
                t : T.Table <- out_table(o)
                sv : SubVal <- table_to_subval(task, t)
                exec_sql(Succ{f}, MTasks{}, ctes, joins, rest_tasks, rows,
                  Nil{}, tables, outer, outer_row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, sv <> vals_rev,
                  P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
        case MCorrWhere{}:
          match rows:
            case Nil{}: Done{OutRows{List.reverse(&2, Row, rows_rev)}}
            case +row <> rest_rows:
              do L.Checked<ExecOut>:
                vo : ExecOut <- exec_sql(f, MTasks{}, Nil{}, Nil{}, corr_tasks, Nil{},
                  Nil{}, tables, Some{corr_scope}, row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                  P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
                vs : List<&2, SubVal> <- out_vals(vo)
                pp : P.Pred <- patch_pred(corr_pred, vs)
                bp : E.BPred <- W.bind_where_pred(pp, corr_scope, outer)
                keep : Bool <- E.eval_bpred(bp, row, outer_row, Nil{})
                exec_sql(Succ{f}, MCorrWhere{}, ctes, joins, tasks, rest_rows,
                  Nil{}, tables, outer, outer_row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                  corr_pred, Nil{}, corr_tasks, corr_scope, corr_where_keep(keep, row, rows_rev), None{})
        case MCorrSelect{}:
          match rows:
            case Nil{}: Done{OutScoped{G.ScopedTable{unwrap_out_scope(sel_scope), List.reverse(&2, Row, rows_rev)}}}
            case +row <> rest_rows:
              do L.Checked<ExecOut>:
                vo : ExecOut <- exec_sql(f, MTasks{}, Nil{}, Nil{}, corr_tasks, Nil{},
                  Nil{}, tables, Some{corr_scope}, row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                  P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
                vs : List<&2, SubVal> <- out_vals(vo)
                psi : List<&2, P.SelectItem> <- patch_items(corr_items, vs)
                +pl : E.SelectPlan <- E.bind_select_items(psi, corr_scope, outer)
                _ : Unit <- P.expect(Unit, Bool.not(E.has_agg_specs(plan_specs(pl))), Unit{}, "aggregates not supported alongside correlated SELECT subqueries")
                +outs : List<&2, E.Output> = plan_outputs(pl)
                orow : Row <- E.eval_outputs_row(outs, row, outer_row, Nil{})
                exec_sql(Succ{f}, MCorrSelect{}, ctes, joins, tasks, rest_rows,
                  Nil{}, tables, outer, outer_row, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
                  P.Always{True{}}, corr_items, corr_tasks, corr_scope, orow <> rows_rev, pick_out_scope(sel_scope, E.output_scope(outs)))

# --- Public Query Entry Points ---

def raw_query_tokens(tokens: L.Tokens, tables: List<&2, Entry>) -> L.Checked(T.Table):
  do L.Checked<T.Table>:
    o : ExecOut <- exec_sql(128n, MQuery{}, Nil{}, Nil{}, Nil{}, Nil{},
      tokens, tables, None{}, Nil{}, Nil{}, G.ScopedTable{Nil{}, Nil{}}, Nil{},
      P.Always{True{}}, Nil{}, Nil{}, Nil{}, Nil{}, None{})
    out_table(o)

def query_tokens(tokens: L.Tokens, tables: List<&2, Entry>) -> L.Checked(T.Table):
  do L.Checked<T.Table>:
    table : T.Table <- raw_query_tokens(tokens, tables)
    return result_types(table)

def query(sql: String, tables: List<&2, Entry>) -> L.Checked(T.Table):
  do L.Checked<T.Table>:
    ts : L.Tokens <- L.tokenize(sql)
    query_tokens(ts, tables)

# --- External read_parquet('path') Discovery ---

def add_unique_path(+path: String, +acc: List<&2, String>) -> List<&2, String>:
  Bool.pick(List<&2, String>, List.contains(~String, ~String.eq, acc, path), acc, path <> acc)

def scan_parquet_paths(tokens: L.Tokens, +acc: List<&2, String>) -> List<&2, String>:
  match tokens:
    case Nil{}: List.reverse(&2, String, acc)
    case L.Symbol{code} <> rest:
      Bool.pick(List<&2, String>, U32.is_eq(code, 59), List.reverse(&2, String, acc), scan_parquet_paths(rest, acc))
    case L.Name{func} <> L.Symbol{c1} <> L.StringLiteral{path} <> L.Symbol{c2} <> rest:
      hit = U32.is_eq(c1, 40) && U32.is_eq(c2, 41) && String.eq(String.to_upper(func), "READ_PARQUET")
      next = Bool.pick(List<&2, String>, hit, add_unique_path(path, acc), acc)
      scan_parquet_paths(rest, next)
    case _ <> rest: scan_parquet_paths(rest, acc)

def select_paths(tokens: L.Tokens) -> List<&2, String>:
  match tokens:
    case L.Keyword{+kw} <> tail:
      Bool.pick(List<&2, String>, String.eq(kw, "SELECT") || String.eq(kw, "WITH"), scan_parquet_paths(tail, Nil{}), Nil{})
    case _: Nil{}

def create_as_paths(tokens: L.Tokens) -> List<&2, String>:
  match tokens:
    case L.Keyword{k1} <> L.Name{_} <> L.Keyword{k2} <> tail:
      Bool.pick(List<&2, String>, String.eq(k1, "TABLE") && String.eq(k2, "AS"), select_paths(tail), Nil{})
    case _: Nil{}

def after_parens_paths(r: L.Checked(P.TokPair)) -> List<&2, String>:
  match r:
    case Done{P.TokPair{_, after}}: select_paths(after)
    case Fail{_}: Nil{}

def insert_after_target_paths(tokens: L.Tokens) -> List<&2, String>:
  match tokens:
    case L.Symbol{40} <> rest: after_parens_paths(P.take_parens(rest))
    case ts: select_paths(ts)

def file_paths_create(tail: L.Tokens) -> List<&2, String>:
  match tail:
    case L.Keyword{+k} <> +rest:
      Bool.pick(List<&2, String>, String.eq(k, "TEMP") || String.eq(k, "TEMPORARY"), create_as_paths(rest), create_as_paths(L.Keyword{k} <> rest))
    case _: Nil{}

def file_paths_insert(tail: L.Tokens) -> List<&2, String>:
  match tail:
    case L.Keyword{k} <> L.Name{_} <> rest:
      Bool.pick(List<&2, String>, String.eq(k, "INTO"), insert_after_target_paths(rest), Nil{})
    case _: Nil{}

def file_paths_kw(+kw: String, +tail: L.Tokens) -> List<&2, String>:
  Bool.pick(List<&2, String>, String.eq(kw, "CREATE"), file_paths_create(tail),
    Bool.pick(List<&2, String>, String.eq(kw, "INSERT"), file_paths_insert(tail),
      select_paths(L.Keyword{kw} <> tail)))

def file_paths(tokens: L.Tokens) -> List<&2, String>:
  match tokens:
    case L.Keyword{k1} <> tail: file_paths_kw(k1, tail)
    case _: Nil{}

def head_maybe(xs: List<&2, String>) -> Maybe<&2, String>:
  match xs:
    case Nil{}: None{}
    case h <> _: Some{h}

def select_path(tokens: L.Tokens) -> Maybe<&2, String>:
  head_maybe(select_paths(tokens))

def file_path(tokens: L.Tokens) -> Maybe<&2, String>:
  head_maybe(file_paths(tokens))
