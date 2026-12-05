import Base
import ./sql_lexer.bend as L
import ./sql_parse.bend as P
import ./sql_values.bend as V
import ./sql.bend as SQL
import ./catalog_rows.bend as M
import ./table.bend as T

def Entries() -> Data:
  List<&2, SQL.Entry>

type Catalog is Data:
  Catalog{stored: Entries, temporary: Entries}

def visible(c: Catalog) -> Entries:
  Catalog{stored, temp} = c
  List.append(&2, SQL.Entry, temp, stored)

def contains_upper(xs: Entries, +upper: String) -> Bool:
  match xs:
    case Nil{}: False{}
    case SQL.Entry{key, _} <> t: String.eq(String.to_upper(key), upper) || contains_upper(t, upper)

def contains(xs: Entries, name: String) -> Bool:
  contains_upper(xs, String.to_upper(name))

def add_valid(valid: Bool, stored: Entries, local: Entries, name: String, table: T.Table, temp: Bool) -> L.Checked(Catalog):
  match valid:
    case False{}: L.error(Catalog, "table already exists or name is empty")
    case True{}:
      match temp:
        case True{}: Done{Catalog{stored, SQL.Entry{name, table} <> local}}
        case False{}: Done{Catalog{SQL.Entry{name, table} <> stored, local}}

def add(c: Catalog, +name: String, table: T.Table, temp: Bool) -> L.Checked(Catalog):
  Catalog{+stored, +local} = c
  +upper = String.to_upper(name)
  valid = Bool.not(String.is_empty(name) || contains_upper(stored, upper) || contains_upper(local, upper))
  add_valid(valid, stored, local, name, table, temp)

def canonical_types() -> List<&2, String>:
  ["TINYINT", "SMALLINT", "INTEGER", "BIGINT", "UTINYINT", "USMALLINT",
   "UINTEGER", "UBIGINT", "FLOAT", "DOUBLE", "VARCHAR", "BOOLEAN", "BLOB"]

def sql_type_ok(ok: Bool, kind: String) -> L.Checked(String):
  match ok:
    case True{}: Done{kind}
    case False{}: L.error(String, "unsupported CREATE TABLE column type")

def sql_type(upper: String) -> L.Checked(String):
  +kind = P.canonical_type(upper)
  sql_type_ok(List.contains(~String, ~String.eq, canonical_types, kind), kind)

def unique_upper(cols: List<&2, T.Column>, +upper: String) -> Bool:
  match cols:
    case Nil{}: True{}
    case T.Column{n, _} <> t: Bool.not(String.eq(upper, String.to_upper(n))) && unique_upper(t, upper)

def unique(cols: List<&2, T.Column>, name: String) -> Bool:
  unique_upper(cols, String.to_upper(name))

def definitions(tokens: L.Tokens) -> L.Checked(List<&2, T.Column>):
  match tokens:
    case L.Name{name} <> L.Name{t} <> L.Symbol{41} <> Nil{}:
      do L.Checked<List<&2, T.Column>>:
        kind : String <- sql_type(String.to_upper(t))
        return [T.Column{name, kind}]
    case L.Name{+name} <> L.Name{t} <> L.Symbol{44} <> tail:
      do L.Checked<List<&2, T.Column>>:
        kind : String <- sql_type(String.to_upper(t))
        +rest : List<&2, T.Column> <- definitions(tail)
        P.expect(List<&2, T.Column>, unique(rest, name), T.Column{name, kind} <> rest, "duplicate column")
    case _: L.error(List<&2, T.Column>, "expected column name and type")

def unique_columns(cols: List<&2, T.Column>) -> Bool:
  match cols:
    case Nil{}: True{}
    case T.Column{name, _} <> +rest: unique(rest, name) && unique_columns(rest)

def table_columns(table: T.Table) -> List<&2, T.Column>:
  T.Table{cols, _} = table
  cols

def create_as(is_as: Bool, name: String, tail: L.Tokens, +catalog: Catalog, temp: Bool, external: Entries) -> L.Checked(Catalog):
  match is_as:
    case False{}: L.error(Catalog, "expected CREATE TABLE name (...) or AS SELECT")
    case True{}:
      do L.Checked<Catalog>:
        +table : T.Table <- SQL.query_tokens(tail, List.append(&2, SQL.Entry, external, visible(catalog)))
        _ : Unit <- P.expect(Unit, unique_columns(table_columns(table)), Unit{}, "duplicate column")
        add(catalog, name, table, temp)

def create_body(rest: L.Tokens, name: String, catalog: Catalog, temp: Bool, external: Entries) -> L.Checked(Catalog):
  match rest:
    case L.Symbol{40} <> tail:
      do L.Checked<Catalog>:
        cols : List<&2, T.Column> <- definitions(tail)
        add(catalog, name, T.Table{cols, Nil{}}, temp)
    case L.Keyword{kw} <> tail: create_as(String.eq(kw, "AS"), name, tail, catalog, temp, external)
    case _: L.error(Catalog, "expected CREATE TABLE name (...) or AS SELECT")

def create(tokens: L.Tokens, catalog: Catalog, temp: Bool, external: Entries) -> L.Checked(Catalog):
  match tokens:
    case L.Name{name} <> rest: create_body(rest, name, catalog, temp, external)
    case _: L.error(Catalog, "expected CREATE TABLE name (...) or AS SELECT")

def checked_value_cell(target: String, lit: P.Literal) -> L.Checked(T.Cell):
  P.Lit{cell, kind, _} = lit
  P.expect(T.Cell, M.compatible_type(target, kind), cell, "VALUES row disagrees with table schema")

def parse_uncast_value(use_target: Bool, +target: String, tokens: L.Tokens) -> L.Checked(T.Cell):
  match use_target:
    case True{}:
      do L.Checked<T.Cell>:
        e : P.Expr <- P.cast_expr(tokens, target)
        lit : P.Literal <- P.literal_from_expr(e)
        checked_value_cell(target, lit)
    case False{}:
      do L.Checked<T.Cell>:
        lit : P.Literal <- P.literal(tokens)
        checked_value_cell(target, lit)

def parse_value_split(s: P.Split, +target: String, +tokens: L.Tokens) -> L.Checked(T.Cell):
  P.BeforeAfter{_, has_cast, _} = s
  match has_cast:
    case True{}:
      do L.Checked<T.Cell>:
        lit : P.Literal <- P.typed_literal(tokens)
        checked_value_cell(target, lit)
    case False{}:
      parse_uncast_value(P.target_numeric_kind(target) && P.is_numeric_tokens(tokens), target, tokens)

def parse_value_cell(target: String, +tokens: L.Tokens) -> L.Checked(T.Cell):
  parse_value_split(P.split(tokens, L.Symbol{58}), target, tokens)

def parse_value_row(cols: List<&2, T.Column>, row: V.RawRow) -> L.Checked(M.Row):
  match cols row:
    case Nil{} Nil{}: Done{Nil{}}
    case T.Column{_, target} <> cs toks <> ts:
      do L.Checked<M.Row>:
        cell : T.Cell <- parse_value_cell(target, toks)
        rest : M.Row <- parse_value_row(cs, ts)
        return cell <> rest
    case _ _: L.error(M.Row, "VALUES row disagrees with table schema")

def parse_value_rows_go(rows: V.RawRows, +cols: List<&2, T.Column>, acc: T.Rows) -> L.Checked(T.Rows):
  match rows:
    case Nil{}: Done{List.reverse(&2, M.Row, acc)}
    case row <> tail:
      do L.Checked<T.Rows>:
        cells : M.Row <- parse_value_row(cols, row)
        parse_value_rows_go(tail, cols, cells <> acc)

def append_rows(added: T.Rows, rows: T.Rows) -> T.Rows:
  match added:
    case Nil{}: rows
    case extra: List.reverse.go(&2, List<&2, T.Cell>, List.reverse(&2, List<&2, T.Cell>, rows), extra)

def insert_rows(table: T.Table, values: V.RawRows) -> L.Checked(T.Table):
  T.Table{+cols, rows} = table
  do L.Checked<T.Table>:
    added : T.Rows <- parse_value_rows_go(values, cols, Nil{})
    return T.Table{cols, append_rows(added, rows)}

# A SELECT supplies one schema for every row, including an empty result.
def compatible_columns(target: List<&2, T.Column>, source: List<&2, T.Column>) -> Bool:
  match target source:
    case Nil{} Nil{}: True{}
    case T.Column{_, t} <> ts T.Column{_, s} <> ss: M.compatible_type(t, s) && compatible_columns(ts, ss)
    case _ _: False{}

type Change is Data:
  AddValues{values: V.RawRows}
  AddSelection{source: T.Table}
  Drop{}
  ModifyRows{operation: M.Operation, condition: Maybe<&2, L.Tokens>}

type Changed is Data:
  Missing{}
  Changed{entries: Entries, dirty: Bool}

def updated_entry(result: M.ResultRows, cols: List<&2, T.Column>, key: String, tail: Entries) -> Changed:
  M.ResultRows{updated, dirty} = result
  Changed{SQL.Entry{key, T.Table{cols, updated}} <> tail, dirty}

def change_table(change: Change, key: String, table: T.Table, tail: Entries) -> L.Checked(Changed):
  match change:
    case Drop{}: Done{Changed{tail, True{}}}
    case AddValues{values}:
      do L.Checked<Changed>:
        updated : T.Table <- insert_rows(table, values)
        return Changed{SQL.Entry{key, updated} <> tail, True{}}
    case AddSelection{T.Table{source, +extra}}:
      T.Table{+cols, rows} = table
      do L.Checked<Changed>:
        _ : Unit <- P.expect(Unit, compatible_columns(cols, source), Unit{}, "SELECT columns disagree with target schema")
        return Changed{SQL.Entry{key, T.Table{cols, append_rows(extra, rows)}} <> tail, Bool.not(List.is_empty(&2, M.Row, extra))}
    case ModifyRows{op, condition}:
      T.Table{+cols, rows} = table
      do L.Checked<Changed>:
        result : M.ResultRows <- M.apply(op, condition, cols, rows)
        return updated_entry(result, cols, key, tail)

def prepend_rev(rev: Entries, change: Changed) -> Changed:
  match change:
    case Missing{}: Missing{}
    case Changed{entries, dirty}: Changed{List.reverse.go(&2, SQL.Entry, rev, entries), dirty}

def change_branch(found: Bool, key: String, table: T.Table, tail: Entries, change: Change, rev: Entries, more: Unit -> L.Checked(Changed)) -> L.Checked(Changed):
  match found:
    case True{}:
      do L.Checked<Changed>:
        result : Changed <- change_table(change, key, table, tail)
        return prepend_rev(rev, result)
    case False{}: more(Unit{})

def change_entries_go(xs: Entries, +upper: String, +change: Change, +rev: Entries) -> L.Checked(Changed):
  match xs:
    case Nil{}: Done{Missing{}}
    case SQL.Entry{+key, +table} <> +tail:
      change_branch(String.eq(String.to_upper(key), upper), key, table, tail, change, rev, _ => change_entries_go(tail, upper, change, SQL.Entry{key, table} <> rev))

def change_entries_upper(xs: Entries, upper: String, change: Change) -> L.Checked(Changed):
  change_entries_go(xs, upper, change, Nil{})

def change_entries(xs: Entries, name: String, change: Change) -> L.Checked(Changed):
  change_entries_upper(xs, String.to_upper(name), change)

# Track persistent changes separately from connection-local changes.
type Edit is Data:
  Edit{catalog: Catalog, dirty: Bool}

def modified(value: L.Checked(Catalog), dirty: Bool) -> L.Checked(Edit):
  do L.Checked<Edit>:
    c : Catalog <- value
    return Edit{c, dirty}

def stored_change(result: Changed, original: Catalog, local: Entries, optional: Bool) -> L.Checked(Edit):
  match result optional:
    case Changed{entries, dirty} _: Done{Edit{Catalog{entries, local}, dirty}}
    case Missing{} True{}: Done{Edit{original, False{}}}
    case Missing{} False{}: L.error(Edit, "unknown table")

def local_change(result: Changed, c: Catalog, upper: String, change: Change, optional: Bool) -> L.Checked(Edit):
  match result c:
    case Changed{entries, _} Catalog{stored, _}: Done{Edit{Catalog{stored, entries}, False{}}}
    case Missing{} Catalog{+stored, +local}:
      do L.Checked<Edit>:
        result : Changed <- change_entries_upper(stored, upper, change)
        stored_change(result, Catalog{stored, local}, local, optional)

def alter(c: Catalog, name: String, +change: Change, optional: Bool) -> L.Checked(Edit):
  Catalog{stored, +local} = c
  +upper = String.to_upper(name)
  do L.Checked<Edit>:
    result : Changed <- change_entries_upper(local, upper, change)
    local_change(result, Catalog{stored, local}, upper, change, optional)

def insert(c: Catalog, name: String, tokens: L.Tokens) -> L.Checked(Edit):
  do L.Checked<Edit>:
    rows : V.RawRows <- V.parse_raw_rows(tokens)
    alter(c, name, AddValues{rows}, False{})

def drop_exists(is_exists: Bool, tail: L.Tokens, c: Catalog) -> L.Checked(Edit):
  match is_exists:
    case False{}: L.error(Edit, "expected DROP TABLE [IF EXISTS] name")
    case True{}:
      match tail:
        case L.Name{name} <> Nil{}: alter(c, name, Drop{}, True{})
        case _: L.error(Edit, "expected DROP TABLE [IF EXISTS] name")

def drop_if(is_if: Bool, tail: L.Tokens, c: Catalog) -> L.Checked(Edit):
  match is_if:
    case False{}: L.error(Edit, "expected DROP TABLE [IF EXISTS] name")
    case True{}:
      match tail:
        case Nil{}: alter(c, "IF", Drop{}, False{})
        case L.Keyword{kw} <> rest: drop_exists(String.eq(kw, "EXISTS"), rest, c)
        case _: L.error(Edit, "expected DROP TABLE [IF EXISTS] name")

def drop_table(tokens: L.Tokens, c: Catalog) -> L.Checked(Edit):
  match tokens:
    case L.Name{name} <> Nil{}: alter(c, name, Drop{}, False{})
    case L.Keyword{kw} <> tail: drop_if(String.eq(kw, "IF"), tail, c)
    case _: L.error(Edit, "expected DROP TABLE [IF EXISTS] name")

def delete_where(is_where: Bool, name: String, ts: L.Tokens, c: Catalog) -> L.Checked(Edit):
  match is_where:
    case True{}: alter(c, name, ModifyRows{M.Delete{}, Some{ts}}, False{})
    case False{}: L.error(Edit, "expected DELETE FROM name [WHERE condition]")

def delete_tail(rest: L.Tokens, name: String, c: Catalog) -> L.Checked(Edit):
  match rest:
    case Nil{}: alter(c, name, ModifyRows{M.Delete{}, None{}}, False{})
    case L.Keyword{kw} <> ts: delete_where(String.eq(kw, "WHERE"), name, ts, c)
    case _: L.error(Edit, "expected DELETE FROM name [WHERE condition]")

def delete_rows(tokens: L.Tokens, c: Catalog) -> L.Checked(Edit):
  match tokens:
    case L.Name{name} <> rest: delete_tail(rest, name, c)
    case _: L.error(Edit, "expected DELETE FROM name [WHERE condition]")

def condition_of(has_where: Bool, ts: L.Tokens) -> Maybe<&2, L.Tokens>:
  match has_where:
    case True{}: Some{ts}
    case False{}: None{}

def update_rows(body: P.Split, name: String, c: Catalog) -> L.Checked(Edit):
  P.BeforeAfter{assignments, has_where, ts} = body
  op : M.Operation = M.Update{P.segments(assignments, Nil{}, Nil{})}
  alter(c, name, ModifyRows{op, condition_of(has_where, ts)}, False{})

def bad_statement() -> L.Checked(Edit):
  L.error(Edit, "unsupported SQL statement")

def exec_create_temp_table(is_table: Bool, tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match is_table:
    case True{}: modified(create(tail, c, True{}, external), False{})
    case False{}: bad_statement()

def exec_create_temp(is_temp: Bool, tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match is_temp:
    case False{}: bad_statement()
    case True{}:
      match tail:
        case L.Keyword{kw} <> rest: exec_create_temp_table(String.eq(kw, "TABLE"), rest, c, external)
        case _: bad_statement()

def exec_create_kw(is_table: Bool, +kw: String, tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match is_table:
    case True{}: modified(create(tail, c, False{}, external), True{})
    case False{}: exec_create_temp(String.eq(kw, "TEMP") || String.eq(kw, "TEMPORARY"), tail, c, external)

def exec_create(tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match tail:
    case L.Keyword{+kw} <> rest: exec_create_kw(String.eq(kw, "TABLE"), kw, rest, c, external)
    case _: bad_statement()

def exec_insert_select(is_select: Bool, name: String, tail: L.Tokens, +c: Catalog, external: Entries) -> L.Checked(Edit):
  match is_select:
    case False{}: bad_statement()
    case True{}:
      do L.Checked<Edit>:
        source : T.Table <- SQL.raw_query_tokens(L.Keyword{"SELECT"} <> tail, List.append(&2, SQL.Entry, external, visible(c)))
        alter(c, name, AddSelection{source}, False{})

def exec_insert_kind(is_values: Bool, kw: String, name: String, tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match is_values:
    case True{}: insert(c, name, tail)
    case False{}: exec_insert_select(String.eq(kw, "SELECT"), name, tail, c, external)

def exec_insert_target(rest: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match rest:
    case L.Name{n} <> L.Keyword{+kw} <> t: exec_insert_kind(String.eq(kw, "VALUES"), kw, n, t, c, external)
    case _: bad_statement()

def exec_insert_into(is_into: Bool, rest: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match is_into:
    case True{}: exec_insert_target(rest, c, external)
    case False{}: bad_statement()

def exec_insert(tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match tail:
    case L.Keyword{kw} <> rest: exec_insert_into(String.eq(kw, "INTO"), rest, c, external)
    case _: bad_statement()

def exec_drop_kw(is_table: Bool, rest: L.Tokens, c: Catalog) -> L.Checked(Edit):
  match is_table:
    case True{}: drop_table(rest, c)
    case False{}: bad_statement()

def exec_drop(tail: L.Tokens, c: Catalog) -> L.Checked(Edit):
  match tail:
    case L.Keyword{kw} <> rest: exec_drop_kw(String.eq(kw, "TABLE"), rest, c)
    case _: bad_statement()

def exec_delete_kw(is_from: Bool, rest: L.Tokens, c: Catalog) -> L.Checked(Edit):
  match is_from:
    case True{}: delete_rows(rest, c)
    case False{}: bad_statement()

def exec_delete(tail: L.Tokens, c: Catalog) -> L.Checked(Edit):
  match tail:
    case L.Keyword{kw} <> rest: exec_delete_kw(String.eq(kw, "FROM"), rest, c)
    case _: bad_statement()

def exec_update_set(is_set: Bool, name: String, rest: L.Tokens, c: Catalog) -> L.Checked(Edit):
  match is_set:
    case True{}: update_rows(P.split(rest, L.Keyword{"WHERE"}), name, c)
    case False{}: bad_statement()

def exec_update(tail: L.Tokens, c: Catalog) -> L.Checked(Edit):
  match tail:
    case L.Name{name} <> L.Keyword{kw} <> rest: exec_update_set(String.eq(kw, "SET"), name, rest, c)
    case _: bad_statement()

def exec_select(tail: L.Tokens, +c: Catalog, external: Entries) -> L.Checked(Edit):
  do L.Checked<Edit>:
    _ : T.Table <- SQL.query_tokens(L.Keyword{"SELECT"} <> tail, List.append(&2, SQL.Entry, external, visible(c)))
    return Edit{c, False{}}

def dispatch_select(ok: Bool, tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match ok:
    case True{}: exec_select(tail, c, external)
    case False{}: bad_statement()

def dispatch_update(ok: Bool, kw: String, tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match ok:
    case True{}: exec_update(tail, c)
    case False{}: dispatch_select(String.eq(kw, "SELECT"), tail, c, external)

def dispatch_delete(ok: Bool, +kw: String, tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match ok:
    case True{}: exec_delete(tail, c)
    case False{}: dispatch_update(String.eq(kw, "UPDATE"), kw, tail, c, external)

def dispatch_drop(ok: Bool, +kw: String, tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match ok:
    case True{}: exec_drop(tail, c)
    case False{}: dispatch_delete(String.eq(kw, "DELETE"), kw, tail, c, external)

def dispatch_insert(ok: Bool, +kw: String, tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match ok:
    case True{}: exec_insert(tail, c, external)
    case False{}: dispatch_drop(String.eq(kw, "DROP"), kw, tail, c, external)

def dispatch_create(ok: Bool, +kw: String, tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match ok:
    case True{}: exec_create(tail, c, external)
    case False{}: dispatch_insert(String.eq(kw, "INSERT"), kw, tail, c, external)

def execute(tokens: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match tokens:
    case L.Keyword{+kw} <> tail: dispatch_create(String.eq(kw, "CREATE"), kw, tail, c, external)
    case _: bad_statement()
