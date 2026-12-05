import Base
import ./sql_lexer.bend as L
import ./sql_parse.bend as P
import ./arrow_layout.bend as A
import ./sql_eval.bend as E
import ./sql_where.bend as W
import ./table.bend as T

type SortKey is Data:
  SortKey{index: Nat, descending: Bool}

type Values is Data:
  EndKeys{}
  KeyValue{cell: T.Cell, descending: Bool, tail: Values}

type SortRow is Data:
  SortRow{keys: Values, row: List<&2, T.Cell>}

def then_order(order: Cmp, next: Unit -> Cmp) -> Cmp:
  match order:
    case EQ{}: next(Unit{})
    case unequal: unequal

def byte_order(xs: List<&2, U32>, ys: List<&2, U32>) -> Cmp:
  match xs ys:
    case Nil{} Nil{}: EQ{}
    case Nil{} _: LT{}
    case _ Nil{}: GT{}
    case x <> xt y <> yt:
      then_order(U32.cmp(x, y), _ => byte_order(xt, yt))

def wide_order(a: U32, b: U32, c: U32, d: U32, w: U32, x: U32, y: U32, z: U32) -> Cmp:
  then_order(W.unsigned_cmp(a, b, w, x), _ => W.unsigned_cmp(c, d, y, z))

def scalar_order(x: T.Cell, y: T.Cell) -> Cmp:
  match x y:
    case T.Signed{ah, al} T.Signed{bh, bl}: W.cmp_int(ah, al, bh, bl)
    case T.Unsigned{ah, al} T.Unsigned{bh, bl}: W.unsigned_cmp(ah, al, bh, bl)
    case T.WideSigned{a, b, c, d} T.WideSigned{w, x, y, z}:
      wide_order(U32.xor(a, 2147483648), b, c, d, U32.xor(w, 2147483648), x, y, z)
    case T.WideUnsigned{a, b, c, d} T.WideUnsigned{w, x, y, z}: wide_order(a, b, c, d, w, x, y, z)
    case T.Float{a} T.Float{b}: W.float_order(a, b)
    case T.Double{ah, al} T.Double{bh, bl}: W.real_order(ah, al, bh, bl)
    case T.Boolean{a} T.Boolean{b}: Bool.cmp(a, b)
    case T.Utf8{a} T.Utf8{b}: String.order(a, b)
    case T.Bytes{a} T.Bytes{b}: byte_order(a, b)
    case T.Date32{a} T.Date32{b}: U32.cmp(U32.xor(a, 2147483648), U32.xor(b, 2147483648))
    case T.Timestamp{ah, al} T.Timestamp{bh, bl}: W.cmp_int(ah, al, bh, bl)
    case T.Decimal128{a, b, c, d} T.Decimal128{w, x, y, z}:
      wide_order(U32.xor(a, 2147483648), b, c, d, U32.xor(w, 2147483648), x, y, z)
    case _ _: EQ{}

def directed(order: Cmp, descending: Bool) -> Cmp:
  match order descending:
    case LT{} True{}: GT{}
    case GT{} True{}: LT{}
    case same _: same

# Bound keys in a column share a physical type. NULL sorts last in either direction.
def cell_order(x: T.Cell, y: T.Cell, descending: Bool) -> Cmp:
  match x y:
    case T.Null{} T.Null{}: EQ{}
    case T.Null{} _: GT{}
    case _ T.Null{}: LT{}
    case a b: directed(scalar_order(a, b), descending)

def key_order(xs: Values, ys: Values, prior: Cmp) -> Cmp:
  match xs ys prior:
    case _ _ LT{}: LT{}
    case _ _ GT{}: GT{}
    case EndKeys{} EndKeys{} _: EQ{}
    case EndKeys{} _ _: LT{}
    case _ EndKeys{} _: GT{}
    case KeyValue{x, desc, xt} KeyValue{y, _, yt} _: key_order(xt, yt, cell_order(x, y, desc))

def before(x: SortRow, y: SortRow) -> Bool:
  SortRow{a, _} = x
  SortRow{b, _} = y
  Cmp.is_le(key_order(a, b, EQ{}))

def row_keys(keys: List<&2, SortKey>, +row: List<&2, T.Cell>) -> L.Checked(Values):
  match keys:
    case Nil{}: Done{EndKeys{}}
    case SortKey{index, desc} <> rest:
      do L.Checked<Values>:
        cell : T.Cell <- E.at(row, index)
        tail : Values <- row_keys(rest, row)
        return KeyValue{cell, desc, tail}

type InputOrder is Data:
  FirstKey{}
  Forward{}
  Backward{}
  Unsorted{}

def direction(previous: InputOrder, step: Cmp) -> InputOrder:
  match previous step:
    case FirstKey{} GT{}: Backward{}
    case FirstKey{} _: Forward{}
    case Forward{} GT{}: Unsorted{}
    case Forward{} _: Forward{}
    case Backward{} GT{}: Backward{}
    case _ _: Unsorted{}

def input_order(previous: InputOrder, last_key: Maybe<&2, Values>, next: Values) -> InputOrder:
  match previous last_key:
    case Unsorted{} _: Unsorted{}
    case state None{}: state
    case state Some{last}: direction(state, key_order(last, next, EQ{}))

def finish_sort(order: InputOrder, reversed: List<&2, SortRow>) -> List<&2, SortRow>:
  match order:
    case Backward{}: reversed
    case Unsorted{}: List.sort(~SortRow, ~before, List.reverse(&2, SortRow, reversed))
    case _: List.reverse(&2, SortRow, reversed)

def sorted_rows(rows: T.Rows, +keys: List<&2, SortKey>, order: InputOrder, last_key: Maybe<&2, Values>, acc: List<&2, SortRow>) -> L.Checked(List<&2, SortRow>):
  match rows:
    case Nil{}: Done{finish_sort(order, acc)}
    case +row <> rest:
      do L.Checked<List<&2, SortRow>>:
        +values : Values <- row_keys(keys, row)
        sorted_rows(rest, keys, input_order(order, last_key, values), Some{values}, SortRow{values, row} <> acc)

def sorted(rows: T.Rows, keys: List<&2, SortKey>) -> L.Checked(List<&2, SortRow>):
  sorted_rows(rows, keys, FirstKey{}, None{}, Nil{})

def unkey_go(rows: List<&2, SortRow>, acc: T.Rows) -> T.Rows:
  match rows:
    case Nil{}: List.reverse(&2, List<&2, T.Cell>, acc)
    case SortRow{_, row} <> rest: unkey_go(rest, row <> acc)

def unkey(rows: List<&2, SortRow>) -> T.Rows:
  unkey_go(rows, Nil{})

def sortable(+kind: String) -> Bool:
  Maybe.is_some(&2, A.Physical, A.kind(kind)) || String.eq(kind, "HUGEINT") || String.eq(kind, "UHUGEINT") || String.eq(kind, "NULL") || String.eq(kind, "DATE")

def bind_ref(ref: E.ColumnRef, desc: Bool) -> L.Checked(SortKey):
  E.Ref{index, _, kind} = ref
  P.expect(SortKey, sortable(kind), SortKey{index, desc}, "unsupported sort key type")

def bind_col(scope: E.Scope, col: P.ColName, desc: Bool) -> L.Checked(SortKey):
  do L.Checked<SortKey>:
    ref : E.ColumnRef <- E.find_in_scope(scope, col)
    bind_ref(ref, desc)

def dir_from_kw_go(is_asc: Bool, kw: String) -> L.Checked(Bool):
  match is_asc:
    case True{}: Done{False{}}
    case False{}: P.expect(Bool, String.eq(kw, "DESC"), True{}, "expected ORDER BY output_column [ASC|DESC]")

def dir_from_kw(+kw: String) -> L.Checked(Bool):
  dir_from_kw_go(String.eq(kw, "ASC"), kw)

def key_dir(tail: L.Tokens, grouping: Bool) -> L.Checked(Bool):
  match tail grouping:
    case Nil{} _: Done{False{}}
    case L.Keyword{kw} <> Nil{} False{}: dir_from_kw(kw)
    case _ True{}: L.error(Bool, "expected GROUP BY column")
    case _ False{}: L.error(Bool, "expected ORDER BY output_column [ASC|DESC]")

def key_scoped(part: L.Tokens, scope: E.Scope, grouping: Bool) -> L.Checked(SortKey):
  match part:
    case L.Name{tbl} <> L.Symbol{46} <> L.Name{name} <> rest:
      do L.Checked<SortKey>:
        desc : Bool <- key_dir(rest, grouping)
        bind_col(scope, P.Qualified{tbl, name}, desc)
    case L.Name{name} <> rest:
      do L.Checked<SortKey>:
        desc : Bool <- key_dir(rest, grouping)
        bind_col(scope, P.Unqualified{name}, desc)
    case _:
      match grouping:
        case True{}: L.error(SortKey, "expected GROUP BY column")
        case False{}: L.error(SortKey, "expected ORDER BY output_column [ASC|DESC]")

def bind_keys_scoped(parts: List<&2, L.Tokens>, +scope: E.Scope, +grouping: Bool) -> L.Checked(List<&2, SortKey>):
  match parts:
    case Nil{}: Done{Nil{}}
    case part <> rest:
      do L.Checked<List<&2, SortKey>>:
        head : SortKey <- key_scoped(part, scope, grouping)
        tail : List<&2, SortKey> <- bind_keys_scoped(rest, scope, grouping)
        return head <> tail

def check_by(ok: Bool, rest: L.Tokens, scope: E.Scope, grouping: Bool) -> L.Checked(List<&2, SortKey>):
  match ok:
    case True{}: bind_keys_scoped(P.segments(rest, Nil{}, Nil{}), scope, grouping)
    case False{}: L.error(List<&2, SortKey>, "expected BY and column names")

def keys_scoped(tokens: L.Tokens, scope: E.Scope, grouping: Bool) -> L.Checked(List<&2, SortKey>):
  match tokens:
    case L.Keyword{kw} <> rest: check_by(String.eq(kw, "BY"), rest, scope, grouping)
    case _: L.error(List<&2, SortKey>, "expected BY and column names")

def keys(tokens: L.Tokens, cols: List<&2, T.Column>, grouping: Bool) -> L.Checked(List<&2, SortKey>):
  keys_scoped(tokens, E.scope_from_cols(cols, None{}), grouping)

def apply_scoped(tokens: L.Tokens, +scope: E.Scope, rows: T.Rows) -> L.Checked(T.Table):
  do L.Checked<T.Table>:
    ks : List<&2, SortKey> <- keys_scoped(tokens, scope, False{})
    ordered : List<&2, SortRow> <- sorted(rows, ks)
    return T.Table{E.scope_columns(scope), unkey(ordered)}

def apply(tokens: L.Tokens, table: T.Table) -> L.Checked(T.Table):
  T.Table{+cols, rows} = table
  apply_scoped(tokens, E.scope_from_cols(cols, None{}), rows)
