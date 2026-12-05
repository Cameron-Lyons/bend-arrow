import Base
import ./sql_lexer.bend as L
import ./sql_parse.bend as P
import ./table.bend as T

def Literals() -> Data:
  List<&2, P.Literal>

def Rows() -> Data:
  List<&2, Literals>

type RowParse is Data:
  NeedOpen{rows: Rows}
  InRow{current: L.Tokens, cells: Literals, rows: Rows}
  AfterClose{rows: Rows}

def row_token(state: RowParse, tok: L.Token) -> L.Checked(RowParse):
  match state tok:
    case NeedOpen{rows} L.Symbol{40}: Done{InRow{Nil{}, Nil{}, rows}}
    case NeedOpen{_} _: L.error(RowParse, "expected parenthesized VALUES row")
    case InRow{cur, cells, rows} L.Symbol{44}:
      do L.Checked<RowParse>:
        v : P.Literal <- P.typed_literal(List.reverse(&2, L.Token, cur))
        return InRow{Nil{}, v <> cells, rows}
    case InRow{cur, cells, rows} L.Symbol{41}:
      do L.Checked<RowParse>:
        v : P.Literal <- P.typed_literal(List.reverse(&2, L.Token, cur))
        return AfterClose{List.reverse(&2, P.Literal, v <> cells) <> rows}
    case InRow{cur, cells, rows} t: Done{InRow{t <> cur, cells, rows}}
    case AfterClose{rows} L.Symbol{44}: Done{NeedOpen{rows}}
    case AfterClose{_} _: L.error(RowParse, "expected comma or end after VALUES row")

def parse_rows_go(tokens: L.Tokens, state: L.Checked(RowParse)) -> L.Checked(Rows):
  match tokens state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{AfterClose{rows}}: Done{List.reverse(&2, Literals, rows)}
    case Nil{} Done{NeedOpen{_}}: L.error(Rows, "expected parenthesized VALUES row")
    case Nil{} Done{InRow{_, _, _}}: L.error(Rows, "expected comma or end after VALUES row")
    case tok <> tail Done{st}: parse_rows_go(tail, row_token(st, tok))

def parse_rows(tokens: L.Tokens) -> L.Checked(Rows):
  parse_rows_go(tokens, Done{NeedOpen{Nil{}}})

def RawRow() -> Data:
  List<&2, L.Tokens>

def RawRows() -> Data:
  List<&2, RawRow>

type RawRowParse is Data:
  RawNeedOpen{rows: RawRows}
  RawInRow{current: L.Tokens, cells: RawRow, rows: RawRows}
  RawAfterClose{rows: RawRows}

def raw_nonempty(cur: L.Tokens) -> L.Checked(L.Tokens):
  match cur:
    case Nil{}: L.error(L.Tokens, "expected an integer, string, boolean, or NULL literal")
    case ts: Done{List.reverse(&2, L.Token, ts)}

def raw_row_token(state: RawRowParse, tok: L.Token) -> L.Checked(RawRowParse):
  match state tok:
    case RawNeedOpen{rows} L.Symbol{40}: Done{RawInRow{Nil{}, Nil{}, rows}}
    case RawNeedOpen{_} _: L.error(RawRowParse, "expected parenthesized VALUES row")
    case RawInRow{cur, cells, rows} L.Symbol{44}:
      do L.Checked<RawRowParse>:
        v : L.Tokens <- raw_nonempty(cur)
        return RawInRow{Nil{}, v <> cells, rows}
    case RawInRow{cur, cells, rows} L.Symbol{41}:
      do L.Checked<RawRowParse>:
        v : L.Tokens <- raw_nonempty(cur)
        return RawAfterClose{List.reverse(&2, L.Tokens, v <> cells) <> rows}
    case RawInRow{cur, cells, rows} t: Done{RawInRow{t <> cur, cells, rows}}
    case RawAfterClose{rows} L.Symbol{44}: Done{RawNeedOpen{rows}}
    case RawAfterClose{_} _: L.error(RawRowParse, "expected comma or end after VALUES row")

def parse_raw_rows_go(tokens: L.Tokens, state: L.Checked(RawRowParse)) -> L.Checked(RawRows):
  match tokens state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{RawAfterClose{rows}}: Done{List.reverse(&2, RawRow, rows)}
    case Nil{} Done{RawNeedOpen{_}}: L.error(RawRows, "expected parenthesized VALUES row")
    case Nil{} Done{RawInRow{_, _, _}}: L.error(RawRows, "expected comma or end after VALUES row")
    case tok <> tail Done{st}: parse_raw_rows_go(tail, raw_row_token(st, tok))

def parse_raw_rows(tokens: L.Tokens) -> L.Checked(RawRows):
  parse_raw_rows_go(tokens, Done{RawNeedOpen{Nil{}}})

def drop_close(reversed: L.Tokens) -> L.Checked(L.Tokens):
  match reversed:
    case L.Symbol{41} <> t: Done{List.reverse(&2, L.Token, t)}
    case _: L.error(L.Tokens, "expected ')' in VALUES source")

def names(tokens: L.Tokens) -> L.Checked(List<&2, T.Column>):
  match tokens:
    case L.Name{name} <> Nil{}: Done{T.Column{name, "NULL"} <> Nil{}}
    case L.Name{name} <> L.Symbol{44} <> t:
      do L.Checked<List<&2, T.Column>>:
        other : List<&2, T.Column> <- names(t)
        return T.Column{name, "NULL"} <> other
    case _: L.error(List<&2, T.Column>, "expected a VALUES column name")

def columns(tokens: L.Tokens) -> L.Checked(List<&2, T.Column>):
  match tokens:
    case L.Name{_} <> L.Symbol{40} <> t:
      do L.Checked<List<&2, T.Column>>:
        ns : L.Tokens <- drop_close(List.reverse(&2, L.Token, t))
        names(ns)
    case _: L.error(List<&2, T.Column>, "VALUES source requires AS name(column, ...)")

def integer_kind(+kind: String) -> Bool:
  String.eq(kind, "TINYINT") || String.eq(kind, "SMALLINT") || String.eq(kind, "INTEGER") || String.eq(kind, "INT") || String.eq(kind, "BIGINT")

def merge_unsigned(ok: Bool) -> L.Checked(String):
  match ok:
    case True{}: Done{"UBIGINT"}
    case False{}: L.error(String, "incompatible types in VALUES column")

def merge_int(ok: Bool, prior: String, kind: String) -> L.Checked(String):
  match ok:
    case True{}: Done{"BIGINT"}
    case False{}: merge_unsigned(P.unsigned_kind(prior) && P.unsigned_kind(kind))

def merge_null_kind(is_null: Bool, +prior: String, +kind: String) -> L.Checked(String):
  match is_null:
    case True{}: Done{prior}
    case False{}: merge_int(integer_kind(prior) && integer_kind(kind), prior, kind)

def merge_same(same: Bool, prior: String, +kind: String) -> L.Checked(String):
  match same:
    case True{}: Done{kind}
    case False{}: merge_null_kind(String.eq(kind, "NULL"), prior, kind)

def merge(+prior: String, +kind: String) -> L.Checked(String):
  merge_same(String.eq(prior, kind) || String.eq(prior, "NULL"), prior, kind)

def merge_row(schema: List<&2, T.Column>, row: Literals) -> L.Checked(List<&2, T.Column>):
  match schema row:
    case Nil{} Nil{}: Done{Nil{}}
    case Con{T.Column{name, prior}, tail} Con{P.Lit{_, kind, _}, t}:
      do L.Checked<List<&2, T.Column>>:
        common : String <- merge(prior, kind)
        cs : List<&2, T.Column> <- merge_row(tail, t)
        return T.Column{name, common} <> cs
    case _ _: L.error(List<&2, T.Column>, "VALUES row width differs from its column list")

def finish(schema: List<&2, T.Column>) -> List<&2, T.Column>:
  match schema:
    case Nil{}: Nil{}
    case T.Column{name, +t} <> rest: T.Column{name, Bool.pick(String, String.eq(t, "NULL"), "INTEGER", t)} <> finish(rest)

def infer_go(rows: Rows, state: L.Checked(List<&2, T.Column>)) -> L.Checked(List<&2, T.Column>):
  match rows state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{schema}: Done{schema}
    case h <> t Done{schema}: infer_go(t, merge_row(schema, h))

def infer(rows: Rows, schema: List<&2, T.Column>) -> L.Checked(List<&2, T.Column>):
  infer_go(rows, Done{schema})

def cells(row: Literals) -> List<&2, T.Cell>:
  match row:
    case Nil{}: Nil{}
    case P.Lit{cell, _, _} <> t: cell <> cells(t)

def table_rows_go(rows: Rows, acc: List<&2, List<&2, T.Cell>>) -> List<&2, List<&2, T.Cell>>:
  match rows:
    case Nil{}: List.reverse(&2, List<&2, T.Cell>, acc)
    case h <> t: table_rows_go(t, cells(h) <> acc)

def table_rows(rows: Rows) -> List<&2, List<&2, T.Cell>>:
  table_rows_go(rows, Nil{})

def from_split(s: P.Split) -> L.Checked(T.Table):
  P.BeforeAfter{body, _, suffix} = s
  do L.Checked<T.Table>:
    cols : List<&2, T.Column> <- columns(suffix)
    toks : L.Tokens <- drop_close(List.reverse(&2, L.Token, body))
    +rows : Rows <- parse_rows(toks)
    schema : List<&2, T.Column> <- infer(rows, cols)
    return T.Table{schema, table_rows(rows)}

def source(tokens: L.Tokens) -> L.Checked(T.Table):
  from_split(P.split(tokens, L.Keyword{"AS"}))
