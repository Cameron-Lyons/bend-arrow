import Base
import ./sql_lexer.bend as L
import ./sql_parse.bend as P
import ./sql_eval.bend as E
import ./table.bend as T

# Re-export comparison helpers for sql_order.bend and catalog_rows.bend.
def cmp_int(ah: U32, al: U32, bh: U32, bl: U32) -> Cmp:
  E.cmp_int(ah, al, bh, bl)

def unsigned_cmp(ah: U32, al: U32, bh: U32, bl: U32) -> Cmp:
  E.unsigned_cmp(ah, al, bh, bl)

def real_order(ah: U32, al: U32, bh: U32, bl: U32) -> Cmp:
  E.real_order(ah, al, bh, bl)

def float_order(a: F32, b: F32) -> Cmp:
  E.float_order(a, b)

def compare(a: T.Cell, b: T.Cell, op: P.Comparison) -> L.Checked(Bool):
  E.compare(a, b, op)

def Predicate() -> Data:
  E.BPred

def bind_where_pred(pred: P.Pred, scope: E.Scope, outer: Maybe<&2, E.Scope>) -> L.Checked(E.BPred):
  do L.Checked<E.BPred>:
    +bp : E.BoundPredOut <- E.bind_pred_scoped(pred, scope, outer, Nil{})
    P.expect(E.BPred, Bool.not(E.has_agg_specs(E.bpo_specs(bp))), E.bpo_pred(bp), "aggregate functions are not allowed in WHERE")

def parse_scoped(tokens: L.Tokens, scope: E.Scope, outer: Maybe<&2, E.Scope>) -> L.Checked(E.BPred):
  do L.Checked<E.BPred>:
    p : P.Pred <- P.parse_pred_full(tokens)
    bind_where_pred(p, scope, outer)

def parse(tokens: L.Tokens, cols: List<&2, T.Column>) -> L.Checked(E.BPred):
  parse_scoped(tokens, E.scope_from_cols(cols, None{}), None{})

def test(pred: E.BPred, row: List<&2, T.Cell>) -> L.Checked(Bool):
  E.eval_bpred(pred, row, Nil{}, Nil{})

def test_scoped(pred: E.BPred, row: List<&2, T.Cell>, outer_row: List<&2, T.Cell>) -> L.Checked(Bool):
  E.eval_bpred(pred, row, outer_row, Nil{})

def keep_row(keep: Bool, row: List<&2, T.Cell>, acc: T.Rows) -> T.Rows:
  match keep:
    case True{}: row <> acc
    case False{}: acc

def filter_go(rows: T.Rows, +pred: E.BPred, +outer_row: List<&2, T.Cell>, acc: T.Rows) -> L.Checked(T.Rows):
  match rows:
    case Nil{}: Done{List.reverse(&2, List<&2, T.Cell>, acc)}
    case +row <> rest:
      do L.Checked<T.Rows>:
        keep : Bool <- E.eval_bpred(pred, row, outer_row, Nil{})
        filter_go(rest, pred, outer_row, keep_row(keep, row, acc))

def filter_bound(pred: E.BPred, rows: T.Rows, outer_row: List<&2, T.Cell>) -> L.Checked(T.Rows):
  match pred:
    case E.BAlways{E.TriTrue{}}: Done{rows}
    case E.BAlways{E.TriFalse{}}: Done{Nil{}}
    case E.BAlways{E.TriUnknown{}}: Done{Nil{}}
    case p: filter_go(rows, p, outer_row, Nil{})

def apply_pred(rows: T.Rows, pred: P.Pred, scope: E.Scope, outer: Maybe<&2, E.Scope>, outer_row: List<&2, T.Cell>) -> L.Checked(T.Rows):
  do L.Checked<T.Rows>:
    bp : E.BPred <- bind_where_pred(pred, scope, outer)
    filter_bound(bp, rows, outer_row)

def apply(table: T.Table, tokens: L.Tokens) -> L.Checked(T.Table):
  T.Table{+cols, rows} = table
  do L.Checked<T.Table>:
    bp : E.BPred <- parse(tokens, cols)
    valid : T.Rows <- filter_bound(bp, rows, Nil{})
    return T.Table{cols, valid}
