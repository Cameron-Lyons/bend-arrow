import Base
import ./sql_lexer.bend as L
import ./sql_parse.bend as P
import ./sql_eval.bend as E
import ./sql_order.bend as O
import ./table.bend as T

def Row() -> Data:
  List<&2, T.Cell>

def Rows() -> Data:
  T.Rows

type ScopedTable is Data:
  ScopedTable{scope: E.Scope, rows: Rows}

type HavingPlan is Data:
  NoHaving{}
  HavingGroup{pred: E.BPred}
  HavingAlias{pred: E.BPred}

type GroupState is Data:
  GroupState{key: O.Values, sample: Row, accs: List<&2, E.AggAcc>, complete: Rows}

def key_indices(ks: List<&2, O.SortKey>) -> List<&2, Nat>:
  match ks:
    case Nil{}: Nil{}
    case O.SortKey{i, _} <> rest: i <> key_indices(rest)

def emit_if_keep(keep: Bool, row: Row, complete: Rows) -> Rows:
  match keep:
    case True{}: row <> complete
    case False{}: complete

def finish_group_keep(keep: Bool, outputs: List<&2, E.Output>, sample: Row, outer_row: Row, agg_cells: Row, complete: Rows) -> L.Checked(Rows):
  match keep:
    case False{}: Done{complete}
    case True{}:
      do L.Checked<Rows>:
        out_row : Row <- E.eval_outputs_row(outputs, sample, outer_row, agg_cells)
        return out_row <> complete

def finish_one_group(+sample: Row, accs: List<&2, E.AggAcc>, outputs: List<&2, E.Output>, having: HavingPlan, +outer_row: Row, complete: Rows) -> L.Checked(Rows):
  match having:
    case NoHaving{}:
      do L.Checked<Rows>:
        agg_cells : Row <- E.finish_aggs(accs)
        out_row : Row <- E.eval_outputs_row(outputs, sample, outer_row, agg_cells)
        return out_row <> complete
    case HavingGroup{hp}:
      do L.Checked<Rows>:
        +agg_cells : Row <- E.finish_aggs(accs)
        keep : Bool <- E.eval_bpred(hp, sample, outer_row, agg_cells)
        finish_group_keep(keep, outputs, sample, outer_row, agg_cells, complete)
    case HavingAlias{hp}:
      do L.Checked<Rows>:
        agg_cells : Row <- E.finish_aggs(accs)
        +out_row : Row <- E.eval_outputs_row(outputs, sample, outer_row, agg_cells)
        keep : Bool <- E.eval_bpred(hp, out_row, outer_row, Nil{})
        return emit_if_keep(keep, out_row, complete)

def start_group(key: O.Values, +row: Row, specs: List<&2, E.AggSpec>, complete: Rows) -> L.Checked(GroupState):
  do L.Checked<GroupState>:
    stepped : List<&2, E.AggAcc> <- E.step_aggs(E.init_agg_specs(specs), row)
    return GroupState{key, row, stepped, complete}

def add_to_group(equal: Bool, key: O.Values, row: Row, sample: Row, accs: List<&2, E.AggAcc>, complete: Rows,
    specs: List<&2, E.AggSpec>, outputs: List<&2, E.Output>, having: HavingPlan, outer_row: Row) -> L.Checked(GroupState):
  match equal:
    case True{}:
      do L.Checked<GroupState>:
        next : List<&2, E.AggAcc> <- E.step_aggs(accs, row)
        return GroupState{key, sample, next, complete}
    case False{}:
      do L.Checked<GroupState>:
        next_complete : Rows <- finish_one_group(sample, accs, outputs, having, outer_row, complete)
        start_group(key, row, specs, next_complete)

def summarize(sorted: List<&2, O.SortRow>, +specs: List<&2, E.AggSpec>, +outputs: List<&2, E.Output>, +having: HavingPlan, +outer_row: Row, state: GroupState) -> L.Checked(Rows):
  match sorted state:
    case Nil{} GroupState{_, sample, accs, acc}:
      do L.Checked<Rows>:
        final : Rows <- finish_one_group(sample, accs, outputs, having, outer_row, acc)
        return List.reverse(&2, Row, final)
    case O.SortRow{+next, row} <> rest GroupState{key, sample, accs, acc}:
      do L.Checked<Rows>:
        step : GroupState <- add_to_group(Cmp.is_eq(O.key_order(key, next, EQ{})), next, row, sample, accs, acc, specs, outputs, having, outer_row)
        summarize(rest, specs, outputs, having, outer_row, step)

def grouped_rows(sorted: List<&2, O.SortRow>, +specs: List<&2, E.AggSpec>, outputs: List<&2, E.Output>, having: HavingPlan, outer_row: Row) -> L.Checked(Rows):
  match sorted:
    case Nil{}: Done{Nil{}}
    case O.SortRow{key, row} <> rest:
      do L.Checked<Rows>:
        init : GroupState <- start_group(key, row, specs, Nil{})
        summarize(rest, specs, outputs, having, outer_row, init)

type HavingBound is Data:
  HavingBound{plan: HavingPlan, specs: List<&2, E.AggSpec>}

def bind_having_alias(res: L.Checked(E.BoundPredOut), orig_specs: List<&2, E.AggSpec>, err: U32 & String) -> L.Checked(HavingBound):
  match res:
    case Done{E.BoundPredOut{bp2, sp_alias}}:
      P.expect(HavingBound, Bool.not(E.has_agg_specs(sp_alias)), HavingBound{HavingAlias{bp2}, orig_specs}, "invalid aggregate in HAVING alias expression")
    case Fail{_}: Fail{err}

def bind_having_fallback(res: L.Checked(E.BoundPredOut), hpred: P.Pred, out_scope: E.Scope, outer: Maybe<&2, E.Scope>, orig_specs: List<&2, E.AggSpec>, allowed_keys: List<&2, Nat>) -> L.Checked(HavingBound):
  match res:
    case Done{E.BoundPredOut{+bp, sp2}}:
      P.expect(HavingBound, E.valid_bpred_keys(bp, allowed_keys), HavingBound{HavingGroup{bp}, sp2}, "column in HAVING must appear in GROUP BY or be used in an aggregate function")
    case Fail{err}:
      # Fallback: allow referencing SELECT output aliases in HAVING (e.g. HAVING cnt > 1).
      bind_having_alias(E.bind_pred_scoped(hpred, out_scope, outer, Nil{}), orig_specs, err)

def bind_having(having_opt: Maybe<&2, P.Pred>, scope: E.Scope, out_scope: E.Scope, +outer: Maybe<&2, E.Scope>, +specs: List<&2, E.AggSpec>, allowed_keys: List<&2, Nat>) -> L.Checked(HavingBound):
  match having_opt:
    case None{}: Done{HavingBound{NoHaving{}, specs}}
    case Some{+hp}:
      bind_having_fallback(E.bind_pred_scoped(hp, scope, outer, specs), hp, out_scope, outer, specs, allowed_keys)

def global_agg_keep(keep: Bool, +outputs: List<&2, E.Output>, outer_row: Row, agg_cells: Row) -> L.Checked(ScopedTable):
  match keep:
    case False{}: Done{ScopedTable{E.output_scope(outputs), Nil{}}}
    case True{}:
      do L.Checked<ScopedTable>:
        row : Row <- E.eval_outputs_row(outputs, Nil{}, outer_row, agg_cells)
        return ScopedTable{E.output_scope(outputs), row <> Nil{}}

def run_global_agg(rows: Rows, specs: List<&2, E.AggSpec>, +outputs: List<&2, E.Output>, having: HavingPlan, +outer_row: Row) -> L.Checked(ScopedTable):
  match having:
    case NoHaving{}:
      do L.Checked<ScopedTable>:
        agg_cells : Row <- E.fold_aggs(rows, E.init_agg_specs(specs))
        row : Row <- E.eval_outputs_row(outputs, Nil{}, outer_row, agg_cells)
        return ScopedTable{E.output_scope(outputs), row <> Nil{}}
    case HavingGroup{hp}:
      do L.Checked<ScopedTable>:
        +agg_cells : Row <- E.fold_aggs(rows, E.init_agg_specs(specs))
        keep : Bool <- E.eval_bpred(hp, Nil{}, outer_row, agg_cells)
        global_agg_keep(keep, outputs, outer_row, agg_cells)
    case HavingAlias{hp}:
      do L.Checked<ScopedTable>:
        agg_cells : Row <- E.fold_aggs(rows, E.init_agg_specs(specs))
        +row : Row <- E.eval_outputs_row(outputs, Nil{}, outer_row, agg_cells)
        keep : Bool <- E.eval_bpred(hp, row, outer_row, Nil{})
        return ScopedTable{E.output_scope(outputs), emit_if_keep(keep, row, Nil{})}

def run_global_hb(hb: HavingBound, rows: Rows, outputs: List<&2, E.Output>, outer_row: Row) -> L.Checked(ScopedTable):
  HavingBound{hplan, all_specs} = hb
  run_global_agg(rows, all_specs, outputs, hplan, outer_row)

def project_ungrouped(is_agg: Bool, +outputs: List<&2, E.Output>, specs: List<&2, E.AggSpec>, having_opt: Maybe<&2, P.Pred>,
    scope: E.Scope, outer: Maybe<&2, E.Scope>, rows: Rows, outer_row: Row) -> L.Checked(ScopedTable):
  match is_agg:
    case False{}:
      do L.Checked<ScopedTable>:
        out_rows : Rows <- E.project_rows_scoped(rows, outputs, outer_row, Nil{})
        return ScopedTable{E.output_scope(outputs), out_rows}
    case True{}:
      do L.Checked<ScopedTable>:
        _ : Unit <- P.expect(Unit, E.valid_outputs_keys(outputs, Nil{}), Unit{}, "mixing aggregates and other projections requires GROUP BY")
        hb : HavingBound <- bind_having(having_opt, scope, E.output_scope(outputs), outer, specs, Nil{})
        run_global_hb(hb, rows, outputs, outer_row)

def finish_ungrouped(plan: E.SelectPlan, +having_opt: Maybe<&2, P.Pred>, scope: E.Scope, outer: Maybe<&2, E.Scope>, rows: Rows, outer_row: Row) -> L.Checked(ScopedTable):
  E.SelectPlan{outputs, +specs} = plan
  project_ungrouped(E.has_agg_specs(specs) || Maybe.is_some(&2, P.Pred, having_opt), outputs, specs, having_opt, scope, outer, rows, outer_row)

def run_grouped_hb(hb: HavingBound, +outputs: List<&2, E.Output>, ks: List<&2, O.SortKey>, rows: Rows, outer_row: Row) -> L.Checked(ScopedTable):
  HavingBound{hplan, all_specs} = hb
  do L.Checked<ScopedTable>:
    sorted : List<&2, O.SortRow> <- O.sorted(rows, ks)
    result : Rows <- grouped_rows(sorted, all_specs, outputs, hplan, outer_row)
    return ScopedTable{E.output_scope(outputs), result}

def finish_grouped(plan: E.SelectPlan, +ks: List<&2, O.SortKey>, having_opt: Maybe<&2, P.Pred>, scope: E.Scope, outer: Maybe<&2, E.Scope>, rows: Rows, outer_row: Row) -> L.Checked(ScopedTable):
  E.SelectPlan{+outputs, specs1} = plan
  +allowed : List<&2, Nat> = key_indices(ks)
  do L.Checked<ScopedTable>:
    _ : Unit <- P.expect(Unit, E.valid_outputs_keys(outputs, allowed), Unit{}, "projected column is missing from GROUP BY")
    hb : HavingBound <- bind_having(having_opt, scope, E.output_scope(outputs), outer, specs1, allowed)
    run_grouped_hb(hb, outputs, ks, rows, outer_row)

def project_scoped(grouped: Bool, group_tokens: L.Tokens, sitems: List<&2, P.SelectItem>, having_opt: Maybe<&2, P.Pred>,
    +scope: E.Scope, +outer: Maybe<&2, E.Scope>, rows: Rows, outer_row: Row) -> L.Checked(ScopedTable):
  match grouped:
    case False{}:
      do L.Checked<ScopedTable>:
        plan : E.SelectPlan <- E.bind_select_items(sitems, scope, outer)
        finish_ungrouped(plan, having_opt, scope, outer, rows, outer_row)
    case True{}:
      do L.Checked<ScopedTable>:
        ks : List<&2, O.SortKey> <- O.keys_scoped(group_tokens, scope, True{})
        plan : E.SelectPlan <- E.bind_select_items(sitems, scope, outer)
        finish_grouped(plan, ks, having_opt, scope, outer, rows, outer_row)
