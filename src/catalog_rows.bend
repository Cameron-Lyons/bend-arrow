import Base
import ./sql_lexer.bend as L
import ./sql_parse.bend as P
import ./sql_eval.bend as E
import ./sql_where.bend as W
import ./table.bend as T
import ./catalog_meta.bend as CM

def compatible_type(+target: String, +source: String) -> Bool:
  String.eq(source, "NULL") || String.eq(target, source) || P.signed_widens(source, target) || P.unsigned_widens(source, target)

type Operation is Data:
  Delete{}
  Update{assignments: List<&2, L.Tokens>}

def Assignments() -> Data:
  List<&2, Maybe<&2, E.BExpr>>

def assign(index: Nat, value: E.BExpr, plan: Assignments) -> L.Checked(Assignments):
  match index plan:
    case 0n Some{_} <> _: L.error(Assignments, "duplicate column in SET")
    case 0n None{} <> rest: Done{Some{value} <> rest}
    case 0n Nil{}: Done{[Some{value}]}
    case 1n+n Nil{}:
      do L.Checked<Assignments>:
        tail : Assignments <- assign(n, value, Nil{})
        return None{} <> tail
    case 1n+n head <> rest:
      do L.Checked<Assignments>:
        tail : Assignments <- assign(n, value, rest)
        return head <> tail

def bind_value(item: P.Item, cols: List<&2, T.Column>) -> L.Checked(E.Output):
  match item:
    case P.Item{e, None{}, cast}: E.bind_item_scalar(P.Item{e, None{}, cast}, cols)
    case _: L.error(E.Output, "unexpected alias in SET")

def add_assignment(ref: E.ColumnRef, output: E.Output, plan: Assignments) -> L.Checked(Assignments):
  E.Ref{i, _, target} = ref
  E.Out{bexpr, E.ScopeCol{_, T.Column{_, source}}} = output
  do L.Checked<Assignments>:
    _ : Unit <- P.expect(Unit, compatible_type(target, source), Unit{}, "SET value disagrees with column type")
    assign(i, bexpr, plan)

def lit_output(lit: P.Literal) -> E.Output:
  P.Lit{cell, kind, label} = lit
  E.Out{E.BFixed{cell}, E.ScopeCol{None{}, T.Column{label, kind}}}

def default_at(defaults: List<&2, Maybe<&2, T.Cell>>, idx: Nat) -> T.Cell:
  match defaults idx:
    case Some{c} <> _ 0n: c
    case None{} <> _ 0n: T.Null{}
    case _ <> rest 1n+k: default_at(rest, k)
    case Nil{} _: T.Null{}

def is_default_kw(tokens: L.Tokens) -> Bool:
  match tokens:
    case L.Keyword{kw} <> Nil{}: String.eq(kw, "DEFAULT")
    case _: False{}

def bind_assignment_expr(use_target: Bool, target: String, expr: L.Tokens, cols: List<&2, T.Column>) -> L.Checked(E.Output):
  match use_target:
    case True{}:
      do L.Checked<E.Output>:
        e : P.Expr <- P.cast_expr(expr, target)
        lit : P.Literal <- P.literal_from_expr(e)
        return lit_output(lit)
    case False{}:
      do L.Checked<E.Output>:
        item : P.Item <- P.item(expr)
        bind_value(item, cols)

def bind_for_ref_kind(is_def: Bool, ref: E.ColumnRef, +expr: L.Tokens, cols: List<&2, T.Column>, defaults: List<&2, Maybe<&2, T.Cell>>, plan: Assignments) -> L.Checked(Assignments):
  match is_def ref:
    case True{} E.Ref{+i, _, _}:
      assign(i, E.BFixed{default_at(defaults, i)}, plan)
    case False{} E.Ref{i, name, +target}:
      do L.Checked<Assignments>:
        output : E.Output <- bind_assignment_expr(P.target_numeric_kind(target) && P.is_numeric_tokens(expr), target, expr, cols)
        add_assignment(E.Ref{i, name, target}, output, plan)

def assignment(tokens: L.Tokens, +cols: List<&2, T.Column>, defaults: List<&2, Maybe<&2, T.Cell>>, plan: Assignments) -> L.Checked(Assignments):
  match tokens:
    case L.Name{name} <> L.Symbol{61} <> +expr:
      do L.Checked<Assignments>:
        ref : E.ColumnRef <- E.find(cols, name, 0n)
        bind_for_ref_kind(is_default_kw(expr), ref, expr, cols, defaults, plan)
    case _: L.error(Assignments, "expected column = value in SET")

def bind_all(parts: List<&2, L.Tokens>, +cols: List<&2, T.Column>, +defaults: List<&2, Maybe<&2, T.Cell>>, plan: Assignments) -> L.Checked(Assignments):
  match parts:
    case Nil{}: Done{plan}
    case h <> t:
      do L.Checked<Assignments>:
        next : Assignments <- assignment(h, cols, defaults, plan)
        bind_all(t, cols, defaults, next)

def constraints_defaults(c: CM.TableConstraints) -> List<&2, Maybe<&2, T.Cell>>:
  CM.TableConstraints{_, ds, _, _} = c
  ds

def replacements(op: Operation, cols: List<&2, T.Column>, constraints: CM.TableConstraints) -> L.Checked(Maybe<&2, Assignments>):
  match op:
    case Delete{}: Done{None{}}
    case Update{parts}:
      do L.Checked<Maybe<&2, Assignments>>:
        plan : Assignments <- bind_all(parts, cols, constraints_defaults(constraints), Nil{})
        return Some{plan}

def predicate(condition: Maybe<&2, L.Tokens>, cols: List<&2, T.Column>) -> L.Checked(E.BPred):
  match condition:
    case None{}: Done{E.BAlways{E.TriTrue{}}}
    case Some{ts}: W.parse(ts, cols)

def Row() -> Data:
  List<&2, T.Cell>

type RowReplaced is Data:
  RowReplaced{row: Row, patches: List<&2, CM.CellPatch>}

def replace_step(slot: Maybe<&2, E.BExpr>, x: T.Cell, col_idx: U32, original: Row, acc: Row, ps: List<&2, CM.CellPatch>) -> L.Checked(RowReplaced):
  match slot:
    case None{}: Done{RowReplaced{x <> acc, ps}}
    case Some{bexpr}:
      do L.Checked<RowReplaced>:
        +v : T.Cell <- E.eval_bexpr(bexpr, original, Nil{}, Nil{})
        return RowReplaced{v <> acc, CM.CellPatch{col_idx, v} <> ps}

def replace_go(plan: Assignments, row: Row, +original: Row, +col_idx: U32, state: L.Checked(RowReplaced)) -> L.Checked(RowReplaced):
  match plan row state:
    case _ _ Fail{err}: Fail{err}
    case Nil{} rest Done{RowReplaced{acc, ps}}:
      Done{RowReplaced{List.reverse.go(&2, T.Cell, acc, rest), List.reverse(&2, CM.CellPatch, ps)}}
    case _ Nil{} Done{_}: L.error(RowReplaced, "row is shorter than its schema")
    case slot <> tail x <> xs Done{RowReplaced{acc, ps}}:
      replace_go(tail, xs, original, U32.inc(col_idx), replace_step(slot, x, col_idx, original, acc, ps))

type ResultRows is Data:
  ResultRows{
    rows: T.Rows,
    changed: Bool,
    deleted_indices: List<&2, U32>,
    row_patches: List<&2, CM.RowPatch>
  }

def prepend_replaced(r: L.Checked(RowReplaced), row_idx: U32, acc: T.Rows, dels: List<&2, U32>, patches: List<&2, CM.RowPatch>) -> L.Checked(ResultRows):
  match r:
    case Fail{err}: Fail{err}
    case Done{RowReplaced{updated, cps}}:
      Done{ResultRows{updated <> acc, True{}, dels, CM.RowPatch{row_idx, cps} <> patches}}

def select_row(hit: Bool, plan: Maybe<&2, Assignments>, +row: Row, row_idx: U32, acc: T.Rows, dirty: Bool,
    dels: List<&2, U32>, patches: List<&2, CM.RowPatch>) -> L.Checked(ResultRows):
  match hit:
    case False{}: Done{ResultRows{row <> acc, dirty, dels, patches}}
    case True{}:
      match plan:
        case None{}: Done{ResultRows{acc, True{}, row_idx <> dels, patches}}
        case Some{values}:
          prepend_replaced(replace_go(values, row, row, 0, Done{RowReplaced{Nil{}, Nil{}}}), row_idx, acc, dels, patches)

def edit_step(tested: L.Checked(Bool), row: Row, row_idx: U32, plan: Maybe<&2, Assignments>, acc: T.Rows, dirty: Bool,
    dels: List<&2, U32>, patches: List<&2, CM.RowPatch>) -> L.Checked(ResultRows):
  match tested:
    case Fail{err}: Fail{err}
    case Done{hit}: select_row(hit, plan, row, row_idx, acc, dirty, dels, patches)

def edit_go(rows: T.Rows, +row_idx: U32, +pred: E.BPred, +plan: Maybe<&2, Assignments>, state: L.Checked(ResultRows)) -> L.Checked(ResultRows):
  match rows state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{ResultRows{acc, dirty, dels, patches}}:
      Done{ResultRows{
        List.reverse(&2, Row, acc),
        dirty,
        List.reverse(&2, U32, dels),
        List.reverse(&2, CM.RowPatch, patches)
      }}
    case +row <> tail Done{ResultRows{acc, dirty, dels, patches}}:
      edit_go(tail, U32.inc(row_idx), pred, plan, edit_step(W.test(pred, row), row, row_idx, plan, acc, dirty, dels, patches))

def seq_u32_go(rows: T.Rows, +idx: U32, acc: List<&2, U32>) -> List<&2, U32>:
  match rows:
    case Nil{}: List.reverse(&2, U32, acc)
    case _ <> rest: seq_u32_go(rest, U32.inc(idx), idx <> acc)

def edit_matching(pred: E.BPred, plan: Maybe<&2, Assignments>, +rows: T.Rows) -> L.Checked(ResultRows):
  match pred plan:
    case E.BAlways{E.TriFalse{}} _: Done{ResultRows{rows, False{}, Nil{}, Nil{}}}
    case E.BAlways{E.TriUnknown{}} _: Done{ResultRows{rows, False{}, Nil{}, Nil{}}}
    case E.BAlways{E.TriTrue{}} None{}:
      Done{ResultRows{Nil{}, Bool.not(List.is_empty(&2, Row, rows)), seq_u32_go(rows, 0, Nil{}), Nil{}}}
    case p values: edit_go(rows, 0, p, values, Done{ResultRows{Nil{}, False{}, Nil{}, Nil{}}})

def rr_rows(r: ResultRows) -> T.Rows:
  ResultRows{rs, _, _, _} = r
  rs

def rr_changed(r: ResultRows) -> Bool:
  ResultRows{_, ch, _, _} = r
  ch

def check_update_constraints(is_update: Bool, changed: Bool, constraints: CM.TableConstraints, cols: List<&2, T.Column>, rows: T.Rows) -> L.Checked(Unit):
  match is_update changed:
    case True{} True{}: CM.check_constraints(constraints, cols, rows)
    case _ _: Done{Unit{}}

def is_update_op(op: Operation) -> Bool:
  match op:
    case Update{_}: True{}
    case Delete{}: False{}

def apply(+op: Operation, condition: Maybe<&2, L.Tokens>, +cols: List<&2, T.Column>, +constraints: CM.TableConstraints, rows: T.Rows) -> L.Checked(ResultRows):
  do L.Checked<ResultRows>:
    plan : Maybe<&2, Assignments> <- replacements(op, cols, constraints)
    pred : E.BPred <- predicate(condition, cols)
    +res : ResultRows <- edit_matching(pred, plan, rows)
    _ : Unit <- check_update_constraints(is_update_op(op), rr_changed(res), constraints, cols, rr_rows(res))
    return res
