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

type GroupState is Data:
  GroupState{key: O.Values, accs: List<&2, E.AggAcc>, complete: Rows}

def start_group(key: O.Values, +row: Row, outputs: List<&2, E.Output>, complete: Rows) -> L.Checked(GroupState):
  do L.Checked<GroupState>:
    init : List<&2, E.AggAcc> <- E.init_aggs(outputs, Some{row})
    stepped : List<&2, E.AggAcc> <- E.step_aggs(init, row)
    return GroupState{key, stepped, complete}

def add(equal: Bool, key: O.Values, row: Row, accs: List<&2, E.AggAcc>, complete: Rows, outputs: List<&2, E.Output>) -> L.Checked(GroupState):
  match equal:
    case True{}:
      do L.Checked<GroupState>:
        next : List<&2, E.AggAcc> <- E.step_aggs(accs, row)
        return GroupState{key, next, complete}
    case False{}:
      do L.Checked<GroupState>:
        result : Row <- E.finish_aggs(accs)
        start_group(key, row, outputs, result <> complete)

# Update group accumulators incrementally and emit each group on key change.
def summarize(sorted: List<&2, O.SortRow>, +outputs: List<&2, E.Output>, state: GroupState) -> L.Checked(Rows):
  match sorted state:
    case Nil{} GroupState{_, accs, acc}:
      do L.Checked<Rows>:
        row : Row <- E.finish_aggs(accs)
        return List.reverse(&2, Row, row <> acc)
    case O.SortRow{+next, row} <> rest GroupState{key, accs, acc}:
      do L.Checked<Rows>:
        step : GroupState <- add(Cmp.is_eq(O.key_order(key, next, EQ{})), next, row, accs, acc, outputs)
        summarize(rest, outputs, step)

def grouped(sorted: List<&2, O.SortRow>, +outputs: List<&2, E.Output>) -> L.Checked(Rows):
  match sorted:
    case Nil{}: Done{Nil{}}
    case O.SortRow{key, row} <> rest:
      do L.Checked<Rows>:
        init : GroupState <- start_group(key, row, outputs, Nil{})
        summarize(rest, outputs, init)

def includes(keys: List<&2, O.SortKey>, +index: Nat) -> Bool:
  match keys:
    case Nil{}: False{}
    case O.SortKey{i, _} <> rest: Nat.is_eq(i, index) || includes(rest, index)

def valid(outputs: List<&2, E.Output>, +keys: List<&2, O.SortKey>) -> Bool:
  match outputs:
    case Nil{}: True{}
    case E.Out{E.At{i}, _} <> rest: includes(keys, i) && valid(rest, keys)
    case _ <> rest: valid(rest, keys)

def project(found: Bool, group_tokens: L.Tokens, items: L.Tokens, table: T.Table) -> L.Checked(T.Table):
  match found table:
    case False{} t: E.select(items, t)
    case True{} T.Table{+cols, rows}:
      do L.Checked<T.Table>:
        +keys : List<&2, O.SortKey> <- O.keys(group_tokens, cols, True{})
        +outputs : List<&2, E.Output> <- E.bind_select(items, cols)
        _ : Unit <- P.expect(Unit, valid(outputs, keys), Unit{}, "projected column is missing from GROUP BY")
        sorted : List<&2, O.SortRow> <- O.sorted(rows, keys)
        result : Rows <- grouped(sorted, outputs)
        return T.Table{E.output_columns(outputs), result}
