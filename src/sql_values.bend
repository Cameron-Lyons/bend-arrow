import Base
import ./sql_lexer.bend as L
import ./sql_parse.bend as P
import ./table.bend as T

def Literals() -> Data:
  List<&2, P.Literal>

def Rows() -> Data:
  List<&2, Literals>

def literals(parts: List<&2, L.Tokens>) -> L.Checked(Literals):
  match parts:
    case Nil{}: Done{Nil{}}
    case h <> t:
      do L.Checked<Literals>:
        v : P.Literal <- P.literal(h)
        vs : Literals <- literals(t)
        return v <> vs

@unsafe def row_end(found: Bool, rest: L.Tokens, row: Literals, acc: Rows) -> L.Checked(Rows):
  match found:
    case False{}: L.error(Rows, "expected comma or end after VALUES row")
    case True{}:
      match rest:
        case Nil{}: Done{List.reverse(&2, Literals, row <> acc)}
        case Con{L.Symbol{44}, tail}: parse_rows_go(tail, row <> acc)
        case _: L.error(Rows, "expected comma or end after VALUES row")

@unsafe def row_cells(r: L.Checked(Literals), found: Bool, rest: L.Tokens, acc: Rows) -> L.Checked(Rows):
  match r:
    case Fail{err}: Fail{err}
    case Done{cells}: row_end(found, rest, cells, acc)

@unsafe def row_body(s: P.Split, acc: Rows) -> L.Checked(Rows):
  P.BeforeAfter{fields, found, rest} = s
  row_cells(literals(P.segments(fields, Nil{}, Nil{})), found, rest, acc)

@unsafe def parse_rows_go(tokens: L.Tokens, acc: Rows) -> L.Checked(Rows):
  match tokens:
    case Con{L.Symbol{40}, t}: row_body(P.split(t, L.Symbol{41}), acc)
    case _: L.error(Rows, "expected parenthesized VALUES row")

def parse_rows(tokens: L.Tokens) -> L.Checked(Rows):
  parse_rows_go(tokens, Nil{})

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

def merge_int(ok: Bool) -> L.Checked(String):
  match ok:
    case True{}: Done{"BIGINT"}
    case False{}: L.error(String, "incompatible types in VALUES column")

def merge_null_kind(is_null: Bool, prior: String, kind: String) -> L.Checked(String):
  match is_null:
    case True{}: Done{prior}
    case False{}: merge_int(integer_kind(prior) && integer_kind(kind))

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

@unsafe def infer_step(next: L.Checked(List<&2, T.Column>), rest: Rows) -> L.Checked(List<&2, T.Column>):
  match next:
    case Fail{err}: Fail{err}
    case Done{new_schema}: infer(rest, new_schema)

@unsafe def infer(rows: Rows, schema: List<&2, T.Column>) -> L.Checked(List<&2, T.Column>):
  match rows:
    case Nil{}: Done{schema}
    case h <> t: infer_step(merge_row(schema, h), t)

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
