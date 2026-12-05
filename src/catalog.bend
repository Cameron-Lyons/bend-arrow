import Base
import ./sql_lexer.bend as L
import ./sql_parse.bend as P
import ./sql_values.bend as V
import ./sql.bend as SQL
import ./catalog_rows.bend as M
import ./catalog_meta.bend as CM
import ./table.bend as T

def Entries() -> Data:
  List<&2, SQL.Entry>

type Catalog is Data:
  Catalog{
    stored: Entries,
    temporary: Entries,
    stored_meta: CM.MetaList,
    temp_meta: CM.MetaList
  }

def empty() -> Catalog:
  Catalog{Nil{}, Nil{}, Nil{}, Nil{}}

def visible(c: Catalog) -> Entries:
  Catalog{stored, temp, _, _} = c
  List.append(&2, SQL.Entry, temp, stored)

def contains_upper(xs: Entries, +upper: String) -> Bool:
  match xs:
    case Nil{}: False{}
    case SQL.Entry{key, _} <> t: String.eq(String.to_upper(key), upper) || contains_upper(t, upper)

def contains(xs: Entries, name: String) -> Bool:
  contains_upper(xs, String.to_upper(name))

def add_meta_if_needed(+metas: CM.MetaList, name: String, +constraints: CM.TableConstraints) -> CM.MetaList:
  Bool.pick(CM.MetaList, CM.is_trivial_constraints(constraints), metas, CM.set_meta(metas, name, constraints))

def add_valid(valid: Bool, stored: Entries, local: Entries, smeta: CM.MetaList, tmeta: CM.MetaList,
    +name: String, table: T.Table, constraints: CM.TableConstraints, temp: Bool) -> L.Checked(Catalog):
  match valid:
    case False{}: L.error(Catalog, "table already exists or name is empty")
    case True{}:
      match temp:
        case True{}: Done{Catalog{stored, SQL.Entry{name, table} <> local, smeta, add_meta_if_needed(tmeta, name, constraints)}}
        case False{}: Done{Catalog{SQL.Entry{name, table} <> stored, local, add_meta_if_needed(smeta, name, constraints), tmeta}}

def add_with_constraints(c: Catalog, +name: String, table: T.Table, constraints: CM.TableConstraints, temp: Bool) -> L.Checked(Catalog):
  Catalog{+stored, +local, smeta, tmeta} = c
  +upper = String.to_upper(name)
  valid = Bool.not(String.is_empty(name) || contains_upper(stored, upper) || contains_upper(local, upper))
  add_valid(valid, stored, local, smeta, tmeta, name, table, constraints, temp)

def add(c: Catalog, name: String, +table: T.Table, temp: Bool) -> L.Checked(Catalog):
  T.Table{cols, _} = table
  add_with_constraints(c, name, table, CM.empty_constraints(cols), temp)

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

def unique_columns(cols: List<&2, T.Column>) -> Bool:
  match cols:
    case Nil{}: True{}
    case T.Column{name, _} <> +rest: unique(rest, name) && unique_columns(rest)

def table_columns(table: T.Table) -> List<&2, T.Column>:
  T.Table{cols, _} = table
  cols

def table_rows(table: T.Table) -> T.Rows:
  T.Table{_, rows} = table
  rows

# --- Value Cell Parsing (Shared by DEFAULT & INSERT VALUES) ---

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

# --- CREATE TABLE Column & Table-Level Constraint Parsing ---

type ColDef is Data:
  ColDef{
    col: T.Column,
    not_null: Bool,
    default_val: Maybe<&2, T.Cell>,
    is_unique: Bool,
    is_pk: Bool
  }

type TableDefItem is Data:
  ItemCol{cdef: ColDef}
  ItemPK{col_names: List<&2, String>}
  ItemUnique{col_names: List<&2, String>}

def is_col_constraint_kw(+kw: String) -> Bool:
  String.eq(kw, "NOT") || String.eq(kw, "PRIMARY") || String.eq(kw, "UNIQUE") || String.eq(kw, "DEFAULT")

def take_default_step(stop: Bool, kw: String, tail: L.Tokens, acc: L.Tokens, more: Unit -> P.TokPair) -> P.TokPair:
  match stop:
    case True{}: P.TokPair{List.reverse(&2, L.Token, acc), L.Keyword{kw} <> tail}
    case False{}: more(Unit{})

def take_default_toks_go(tokens: L.Tokens, +acc: L.Tokens) -> P.TokPair:
  match tokens:
    case Nil{}: P.TokPair{List.reverse(&2, L.Token, acc), Nil{}}
    case L.Keyword{+kw} <> +tail:
      take_default_step(is_col_constraint_kw(kw), kw, tail, acc, _ => take_default_toks_go(tail, L.Keyword{kw} <> acc))
    case tok <> tail: take_default_toks_go(tail, tok <> acc)

type ColConState is Data:
  ColConState{
    not_null: Bool,
    default_val: Maybe<&2, T.Cell>,
    is_unique: Bool,
    is_pk: Bool
  }

type ColStep is Data:
  ColStep{rest: L.Tokens, state: ColConState}

def cs_rest(s: ColStep) -> L.Tokens:
  ColStep{r, _} = s
  r

def cs_state(s: ColStep) -> ColConState:
  ColStep{_, st} = s
  st

def parse_col_not(is_null: Bool, tail: L.Tokens, st: ColConState) -> L.Checked(ColStep):
  match is_null st:
    case True{} ColConState{_, dv, uq, pk}: Done{ColStep{tail, ColConState{True{}, dv, uq, pk}}}
    case False{} _: L.error(ColStep, "expected NULL after NOT in column constraint")

def parse_col_pk(is_key: Bool, tail: L.Tokens, st: ColConState) -> L.Checked(ColStep):
  match is_key st:
    case True{} ColConState{_, dv, uq, _}: Done{ColStep{tail, ColConState{True{}, dv, uq, True{}}}}
    case False{} _: L.error(ColStep, "expected KEY after PRIMARY in column constraint")

def parse_col_default(def_toks: L.Tokens, rest: L.Tokens, kind: String, st: ColConState) -> L.Checked(ColStep):
  ColConState{nn, dv, uq, pk} = st
  match dv:
    case Some{_}: L.error(ColStep, "duplicate DEFAULT constraint on column")
    case None{}:
      do L.Checked<ColStep>:
        cell : T.Cell <- parse_value_cell(kind, def_toks)
        return ColStep{rest, ColConState{nn, Some{cell}, uq, pk}}

def parse_col_def_split(pair: P.TokPair, kind: String, st: ColConState) -> L.Checked(ColStep):
  P.TokPair{def_toks, rest} = pair
  parse_col_default(def_toks, rest, kind, st)

type ColKw is Data:
  CKNot{}
  CKPrimary{}
  CKUnique{}
  CKDefault{}
  CKOther{}

def parse_col_kw_type(+kw: String) -> ColKw:
  Bool.pick(ColKw, String.eq(kw, "NOT"), CKNot{},
    Bool.pick(ColKw, String.eq(kw, "PRIMARY"), CKPrimary{},
      Bool.pick(ColKw, String.eq(kw, "UNIQUE"), CKUnique{},
        Bool.pick(ColKw, String.eq(kw, "DEFAULT"), CKDefault{}, CKOther{}))))

def parse_col_kw_step(tag: ColKw, tail: L.Tokens, kind: String, st: ColConState) -> L.Checked(ColStep):
  match tag tail st:
    case CKNot{} L.Keyword{kw2} <> rest s: parse_col_not(String.eq(kw2, "NULL"), rest, s)
    case CKPrimary{} L.Name{k2} <> rest s: parse_col_pk(String.eq(String.to_upper(k2), "KEY"), rest, s)
    case CKUnique{} rest ColConState{nn, dv, _, pk}: Done{ColStep{rest, ColConState{nn, dv, True{}, pk}}}
    case CKDefault{} rest s: parse_col_def_split(take_default_toks_go(rest, Nil{}), kind, s)
    case _ _ _: L.error(ColStep, "unsupported column constraint in CREATE TABLE")

def parse_col_constraints_go(fuel: Nat, tokens: L.Tokens, +kind: String, st: ColConState) -> L.Checked(ColConState):
  match fuel tokens:
    case _ Nil{}: Done{st}
    case 0n _: L.error(ColConState, "too many column constraints")
    case Succ{f} L.Keyword{kw} <> tail:
      do L.Checked<ColConState>:
        +step : ColStep <- parse_col_kw_step(parse_col_kw_type(kw), tail, kind, st)
        parse_col_constraints_go(f, cs_rest(step), kind, cs_state(step))
    case _ _: L.error(ColConState, "unexpected token in column definition")

def parse_key_names(tokens: L.Tokens) -> L.Checked(List<&2, String>):
  match tokens:
    case L.Name{n} <> Nil{}: Done{[n]}
    case L.Name{n} <> L.Symbol{44} <> tail:
      do L.Checked<List<&2, String>>:
        rest : List<&2, String> <- parse_key_names(tail)
        return n <> rest
    case _: L.error(List<&2, String>, "expected column name list in table constraint")

def parse_table_key_parens(tail: L.Tokens, is_pk: Bool) -> L.Checked(TableDefItem):
  do L.Checked<TableDefItem>:
    +tp : P.TokPair <- P.take_parens(tail)
    _ : Unit <- P.expect(Unit, List.is_empty(&2, L.Token, P.tp_rest(tp)), Unit{}, "unexpected tokens after table constraint")
    +names : List<&2, String> <- parse_key_names(P.tp_inner(tp))
    return Bool.pick(TableDefItem, is_pk, ItemPK{names}, ItemUnique{names})

def parse_table_pk_check(ok: Bool, tail: L.Tokens) -> L.Checked(TableDefItem):
  match ok:
    case True{}: parse_table_key_parens(tail, True{})
    case False{}: L.error(TableDefItem, "expected PRIMARY KEY (column, ...)")

type TblKw is Data:
  TKPrimary{}
  TKUnique{}
  TKOther{}

def parse_table_uq_check(ok: Bool, tail: L.Tokens) -> L.Checked(TableDefItem):
  match ok:
    case True{}: parse_table_key_parens(tail, False{})
    case False{}: L.error(TableDefItem, "expected UNIQUE (column, ...)")

def parse_table_kw_item(tag: TblKw, tail: L.Tokens) -> L.Checked(TableDefItem):
  match tag tail:
    case TKPrimary{} L.Name{k2} <> L.Symbol{c} <> rest: parse_table_pk_check(U32.is_eq(c, 40) && String.eq(String.to_upper(k2), "KEY"), rest)
    case TKUnique{} L.Symbol{c} <> rest: parse_table_uq_check(U32.is_eq(c, 40), rest)
    case _ _: L.error(TableDefItem, "expected column definition or PRIMARY KEY / UNIQUE constraint")

def table_item_kw_tag(+kw: String) -> TblKw:
  Bool.pick(TblKw, String.eq(kw, "PRIMARY"), TKPrimary{}, Bool.pick(TblKw, String.eq(kw, "UNIQUE"), TKUnique{}, TKOther{}))

def finish_col_def(name: String, kind: String, st: ColConState) -> TableDefItem:
  ColConState{nn, dv, uq, pk} = st
  ItemCol{ColDef{T.Column{name, kind}, nn, dv, uq, pk}}

def parse_def_item(seg: L.Tokens) -> L.Checked(TableDefItem):
  match seg:
    case L.Keyword{kw} <> tail: parse_table_kw_item(table_item_kw_tag(kw), tail)
    case L.Name{name} <> L.Name{t} <> tail:
      do L.Checked<TableDefItem>:
        +kind : String <- sql_type(String.to_upper(t))
        st : ColConState <- parse_col_constraints_go(32n, tail, kind, ColConState{False{}, None{}, False{}, False{}})
        return finish_col_def(name, kind, st)
    case _: L.error(TableDefItem, "expected column name and type")

def parse_def_items(segs: List<&2, L.Tokens>) -> L.Checked(List<&2, TableDefItem>):
  match segs:
    case Nil{}: Done{Nil{}}
    case seg <> rest:
      do L.Checked<List<&2, TableDefItem>>:
        it : TableDefItem <- parse_def_item(seg)
        tail : List<&2, TableDefItem> <- parse_def_items(rest)
        return it <> tail

def col_index_hit(hit: Bool, idx: Nat, more: Unit -> L.Checked(Nat)) -> L.Checked(Nat):
  match hit:
    case True{}: Done{idx}
    case False{}: more(Unit{})

def col_index_upper(cols: List<&2, T.Column>, +upper: String, +idx: Nat) -> L.Checked(Nat):
  match cols:
    case Nil{}: L.error(Nat, "unknown column in table constraint")
    case T.Column{n, _} <> rest:
      col_index_hit(String.eq(String.to_upper(n), upper), idx, _ => col_index_upper(rest, upper, Succ{idx}))

def nat_eq(a: Nat, b: Nat) -> Bool:
  match a b:
    case 0n 0n: True{}
    case Succ{x} Succ{y}: nat_eq(x, y)
    case _ _: False{}

def nat_in(xs: List<&2, Nat>, +target: Nat) -> Bool:
  match xs:
    case Nil{}: False{}
    case h <> t: nat_eq(h, target) || nat_in(t, target)

def resolve_key_indices_go(names: List<&2, String>, +cols: List<&2, T.Column>, +seen: List<&2, Nat>, acc: List<&2, Nat>) -> L.Checked(List<&2, Nat>):
  match names:
    case Nil{}: Done{List.reverse(&2, Nat, acc)}
    case n <> rest:
      do L.Checked<List<&2, Nat>>:
        +idx : Nat <- col_index_upper(cols, String.to_upper(n), 0n)
        _ : Unit <- P.expect(Unit, Bool.not(nat_in(seen, idx)), Unit{}, "duplicate column in constraint key")
        resolve_key_indices_go(rest, cols, idx <> seen, idx <> acc)

def mark_not_null(nns: List<&2, Bool>, +pk_cols: List<&2, Nat>, +idx: Nat) -> List<&2, Bool>:
  match nns:
    case Nil{}: Nil{}
    case b <> rest: (b || nat_in(pk_cols, idx)) <> mark_not_null(rest, pk_cols, Succ{idx})

type ParsedSchema is Data:
  ParsedSchema{cols: List<&2, T.Column>, constraints: CM.TableConstraints}

def split_def_cols(items: List<&2, TableDefItem>) -> List<&2, ColDef>:
  match items:
    case Nil{}: Nil{}
    case ItemCol{cd} <> rest: cd <> split_def_cols(rest)
    case _ <> rest: split_def_cols(rest)

def cols_from_cdefs(cdefs: List<&2, ColDef>) -> List<&2, T.Column>:
  match cdefs:
    case Nil{}: Nil{}
    case ColDef{c, _, _, _, _} <> rest: c <> cols_from_cdefs(rest)

def nn_from_cdefs(cdefs: List<&2, ColDef>) -> List<&2, Bool>:
  match cdefs:
    case Nil{}: Nil{}
    case ColDef{_, nn, _, _, _} <> rest: nn <> nn_from_cdefs(rest)

def def_from_cdefs(cdefs: List<&2, ColDef>) -> List<&2, Maybe<&2, T.Cell>>:
  match cdefs:
    case Nil{}: Nil{}
    case ColDef{_, _, dv, _, _} <> rest: dv <> def_from_cdefs(rest)

def col_uniques_from_cdefs(cdefs: List<&2, ColDef>, +idx: Nat) -> List<&2, List<&2, Nat>>:
  match cdefs:
    case Nil{}: Nil{}
    case ColDef{_, _, _, True{}, _} <> rest: [idx] <> col_uniques_from_cdefs(rest, Succ{idx})
    case ColDef{_, _, _, False{}, _} <> rest: col_uniques_from_cdefs(rest, Succ{idx})

def col_pks_from_cdefs(cdefs: List<&2, ColDef>, +idx: Nat) -> List<&2, List<&2, Nat>>:
  match cdefs:
    case Nil{}: Nil{}
    case ColDef{_, _, _, _, True{}} <> rest: [idx] <> col_pks_from_cdefs(rest, Succ{idx})
    case ColDef{_, _, _, _, False{}} <> rest: col_pks_from_cdefs(rest, Succ{idx})

def collect_table_pks(items: List<&2, TableDefItem>, +cols: List<&2, T.Column>) -> L.Checked(List<&2, List<&2, Nat>>):
  match items:
    case Nil{}: Done{Nil{}}
    case ItemPK{ns} <> rest:
      do L.Checked<List<&2, List<&2, Nat>>>:
        k : List<&2, Nat> <- resolve_key_indices_go(ns, cols, Nil{}, Nil{})
        tail : List<&2, List<&2, Nat>> <- collect_table_pks(rest, cols)
        return k <> tail
    case _ <> rest: collect_table_pks(rest, cols)

def collect_table_uniques(items: List<&2, TableDefItem>, +cols: List<&2, T.Column>) -> L.Checked(List<&2, List<&2, Nat>>):
  match items:
    case Nil{}: Done{Nil{}}
    case ItemUnique{ns} <> rest:
      do L.Checked<List<&2, List<&2, Nat>>>:
        k : List<&2, Nat> <- resolve_key_indices_go(ns, cols, Nil{}, Nil{})
        tail : List<&2, List<&2, Nat>> <- collect_table_uniques(rest, cols)
        return k <> tail
    case _ <> rest: collect_table_uniques(rest, cols)

def single_pk(pks: List<&2, List<&2, Nat>>) -> L.Checked(Maybe<&2, List<&2, Nat>>):
  match pks:
    case Nil{}: Done{None{}}
    case k <> Nil{}: Done{Some{k}}
    case _ <> _ <> _: L.error(Maybe<&2, List<&2, Nat>>, "table may have at most one PRIMARY KEY")

def apply_pk_nn(nns: List<&2, Bool>, pk: Maybe<&2, List<&2, Nat>>) -> List<&2, Bool>:
  match pk:
    case None{}: nns
    case Some{pk_cols}: mark_not_null(nns, pk_cols, 0n)

def build_parsed_schema(+items: List<&2, TableDefItem>) -> L.Checked(ParsedSchema):
  +cdefs : List<&2, ColDef> = split_def_cols(items)
  +cols : List<&2, T.Column> = cols_from_cdefs(cdefs)
  do L.Checked<ParsedSchema>:
    _ : Unit <- P.expect(Unit, Bool.not(List.is_empty(&2, T.Column, cols)), Unit{}, "CREATE TABLE requires at least one column")
    _ : Unit <- P.expect(Unit, unique_columns(cols), Unit{}, "duplicate column")
    tpks : List<&2, List<&2, Nat>> <- collect_table_pks(items, cols)
    tuks : List<&2, List<&2, Nat>> <- collect_table_uniques(items, cols)
    all_pks : List<&2, List<&2, Nat>> = List.append(&2, List<&2, Nat>, col_pks_from_cdefs(cdefs, 0n), tpks)
    +pk : Maybe<&2, List<&2, Nat>> <- single_pk(all_pks)
    nns : List<&2, Bool> = apply_pk_nn(nn_from_cdefs(cdefs), pk)
    defs : List<&2, Maybe<&2, T.Cell>> = def_from_cdefs(cdefs)
    uks : List<&2, List<&2, Nat>> = List.append(&2, List<&2, Nat>, col_uniques_from_cdefs(cdefs, 0n), tuks)
    return ParsedSchema{cols, CM.TableConstraints{nns, defs, uks, pk}}

def parse_table_defs(tail: L.Tokens) -> L.Checked(ParsedSchema):
  do L.Checked<ParsedSchema>:
    +tp : P.TokPair <- P.take_parens(tail)
    _ : Unit <- P.expect(Unit, List.is_empty(&2, L.Token, P.tp_rest(tp)), Unit{}, "unexpected tokens after CREATE TABLE (...)")
    items : List<&2, TableDefItem> <- parse_def_items(P.segments(P.tp_inner(tp), Nil{}, Nil{}))
    build_parsed_schema(items)

# --- Edit & Delta Tracking ---

type Edit is Data:
  Edit{catalog: Catalog, dirty: Bool, deltas: CM.Deltas}

def modified(value: L.Checked(Catalog), dirty: Bool) -> L.Checked(Edit):
  do L.Checked<Edit>:
    c : Catalog <- value
    return Edit{c, dirty, Nil{}}

def create_delta_list(temp: Bool, name: String, cols: List<&2, T.Column>, constraints: CM.TableConstraints, rows: T.Rows) -> CM.Deltas:
  match temp:
    case True{}: Nil{}
    case False{}: [CM.DeltaCreate{name, cols, constraints, rows}]

def create_as(is_as: Bool, +name: String, tail: L.Tokens, +catalog: Catalog, +temp: Bool, external: Entries) -> L.Checked(Edit):
  match is_as:
    case False{}: L.error(Edit, "expected CREATE TABLE name (...) or AS SELECT")
    case True{}:
      do L.Checked<Edit>:
        +table : T.Table <- SQL.query_tokens(tail, List.append(&2, SQL.Entry, external, visible(catalog)))
        +cols : List<&2, T.Column> = table_columns(table)
        _ : Unit <- P.expect(Unit, unique_columns(cols), Unit{}, "duplicate column")
        +empty_con : CM.TableConstraints = CM.empty_constraints(cols)
        next : Catalog <- add_with_constraints(catalog, name, table, empty_con, temp)
        return Edit{next, Bool.not(temp), create_delta_list(temp, name, cols, empty_con, table_rows(table))}

def finish_create_schema(schema: ParsedSchema, +name: String, catalog: Catalog, +temp: Bool) -> L.Checked(Edit):
  ParsedSchema{+cols, +constraints} = schema
  do L.Checked<Edit>:
    next : Catalog <- add_with_constraints(catalog, name, T.Table{cols, Nil{}}, constraints, temp)
    return Edit{next, Bool.not(temp), create_delta_list(temp, name, cols, constraints, Nil{})}

def create_body(rest: L.Tokens, name: String, catalog: Catalog, temp: Bool, external: Entries) -> L.Checked(Edit):
  match rest:
    case L.Symbol{40} <> tail:
      do L.Checked<Edit>:
        schema : ParsedSchema <- parse_table_defs(tail)
        finish_create_schema(schema, name, catalog, temp)
    case L.Keyword{kw} <> tail: create_as(String.eq(kw, "AS"), name, tail, catalog, temp, external)
    case _: L.error(Edit, "expected CREATE TABLE name (...) or AS SELECT")

def create(tokens: L.Tokens, catalog: Catalog, temp: Bool, external: Entries) -> L.Checked(Edit):
  match tokens:
    case L.Name{name} <> rest: create_body(rest, name, catalog, temp, external)
    case _: L.error(Edit, "expected CREATE TABLE name (...) or AS SELECT")

# --- INSERT VALUES & INSERT SELECT (with optional column list, DEFAULT, constraints) ---

def col_at(cols: List<&2, T.Column>, idx: Nat) -> L.Checked(T.Column):
  match cols idx:
    case c <> _ 0n: Done{c}
    case _ <> rest 1n+k: col_at(rest, k)
    case Nil{} _: L.error(T.Column, "column index out of range")

def default_cell_at(defaults: List<&2, Maybe<&2, T.Cell>>, idx: Nat) -> T.Cell:
  match defaults idx:
    case Some{c} <> _ 0n: c
    case None{} <> _ 0n: T.Null{}
    case _ <> rest 1n+k: default_cell_at(rest, k)
    case Nil{} _: T.Null{}

def parse_value_or_default(is_def: Bool, target: String, def_cell: T.Cell, tokens: L.Tokens) -> L.Checked(T.Cell):
  match is_def:
    case True{}: Done{def_cell}
    case False{}: parse_value_cell(target, tokens)

def parse_value_cell_def(target: String, def_cell: T.Cell, +tokens: L.Tokens) -> L.Checked(T.Cell):
  parse_value_or_default(M.is_default_kw(tokens), target, def_cell, tokens)

def defs_tail(defs: List<&2, Maybe<&2, T.Cell>>) -> List<&2, Maybe<&2, T.Cell>>:
  match defs:
    case Nil{}: Nil{}
    case _ <> ds: ds

def parse_full_value_row(cols: List<&2, T.Column>, +defs: List<&2, Maybe<&2, T.Cell>>, row: V.RawRow) -> L.Checked(M.Row):
  match cols row:
    case Nil{} Nil{}: Done{Nil{}}
    case T.Column{_, target} <> cs toks <> ts:
      do L.Checked<M.Row>:
        cell : T.Cell <- parse_value_cell_def(target, default_cell_at(defs, 0n), toks)
        rest : M.Row <- parse_full_value_row(cs, defs_tail(defs), ts)
        return cell <> rest
    case _ _: L.error(M.Row, "VALUES row disagrees with table schema")

def find_pos_hit(hit: Bool, pos: Nat, more: Unit -> Maybe<&2, Nat>) -> Maybe<&2, Nat>:
  match hit:
    case True{}: Some{pos}
    case False{}: more(Unit{})

def find_pos_in_list(indices: List<&2, Nat>, +target: Nat, +pos: Nat) -> Maybe<&2, Nat>:
  match indices:
    case Nil{}: None{}
    case h <> t: find_pos_hit(nat_eq(h, target), pos, _ => find_pos_in_list(t, target, Succ{pos}))

def raw_at(xs: List<&2, L.Tokens>, pos: Nat) -> L.Checked(L.Tokens):
  match xs pos:
    case x <> _ 0n: Done{x}
    case _ <> t 1n+k: raw_at(t, k)
    case Nil{} _: L.error(L.Tokens, "VALUES row disagrees with column list")

def cell_from_src(xs: M.Row, pos: Nat) -> L.Checked(T.Cell):
  match xs pos:
    case x <> _ 0n: Done{x}
    case _ <> t 1n+k: cell_from_src(t, k)
    case Nil{} _: L.error(T.Cell, "SELECT row disagrees with column list")

def build_mapped_val_cell(pos_opt: Maybe<&2, Nat>, target: String, def_cell: T.Cell, row: V.RawRow) -> L.Checked(T.Cell):
  match pos_opt:
    case None{}: Done{def_cell}
    case Some{p}:
      do L.Checked<T.Cell>:
        toks : L.Tokens <- raw_at(row, p)
        parse_value_cell_def(target, def_cell, toks)

def parse_mapped_value_row(cols: List<&2, T.Column>, +defs: List<&2, Maybe<&2, T.Cell>>, +col_idx: Nat,
    +indices: List<&2, Nat>, +row: V.RawRow) -> L.Checked(M.Row):
  match cols:
    case Nil{}: Done{Nil{}}
    case T.Column{_, target} <> cs:
      dcell = default_cell_at(defs, col_idx)
      do L.Checked<M.Row>:
        cell : T.Cell <- build_mapped_val_cell(find_pos_in_list(indices, col_idx, 0n), target, dcell, row)
        rest : M.Row <- parse_mapped_value_row(cs, defs, Succ{col_idx}, indices, row)
        return cell <> rest

def parse_one_insert_row(col_map: Maybe<&2, List<&2, Nat>>, cols: List<&2, T.Column>, defs: List<&2, Maybe<&2, T.Cell>>, +row: V.RawRow) -> L.Checked(M.Row):
  match col_map:
    case None{}: parse_full_value_row(cols, defs, row)
    case Some{+idxs}:
      do L.Checked<M.Row>:
        _ : Unit <- P.expect(Unit, nat_eq(List.length(&2, Nat, idxs), List.length(&2, L.Tokens, row)), Unit{}, "VALUES row width disagrees with column list")
        parse_mapped_value_row(cols, defs, 0n, idxs, row)

def parse_value_rows_go(rows: V.RawRows, +col_map: Maybe<&2, List<&2, Nat>>, +cols: List<&2, T.Column>,
    +defs: List<&2, Maybe<&2, T.Cell>>, acc: T.Rows) -> L.Checked(T.Rows):
  match rows:
    case Nil{}: Done{List.reverse(&2, M.Row, acc)}
    case row <> tail:
      do L.Checked<T.Rows>:
        cells : M.Row <- parse_one_insert_row(col_map, cols, defs, row)
        parse_value_rows_go(tail, col_map, cols, defs, cells <> acc)

def resolve_col_map(opt_names: Maybe<&2, List<&2, String>>, cols: List<&2, T.Column>) -> L.Checked(Maybe<&2, List<&2, Nat>>):
  match opt_names:
    case None{}: Done{None{}}
    case Some{ns}:
      do L.Checked<Maybe<&2, List<&2, Nat>>>:
        idxs : List<&2, Nat> <- resolve_key_indices_go(ns, cols, Nil{}, Nil{})
        return Some{idxs}

def compatible_columns(target: List<&2, T.Column>, source: List<&2, T.Column>) -> Bool:
  match target source:
    case Nil{} Nil{}: True{}
    case T.Column{_, t} <> ts T.Column{_, s} <> ss: M.compatible_type(t, s) && compatible_columns(ts, ss)
    case _ _: False{}

def col_kind(c: T.Column) -> String:
  T.Column{_, k} = c
  k

def compatible_mapped_cols(indices: List<&2, Nat>, +target_cols: List<&2, T.Column>, source: List<&2, T.Column>) -> L.Checked(Unit):
  match indices source:
    case Nil{} Nil{}: Done{Unit{}}
    case idx <> it T.Column{_, sk} <> st:
      do L.Checked<Unit>:
        tc : T.Column <- col_at(target_cols, idx)
        _ : Unit <- P.expect(Unit, M.compatible_type(col_kind(tc), sk), Unit{}, "SELECT columns disagree with target schema")
        compatible_mapped_cols(it, target_cols, st)
    case _ _: L.error(Unit, "SELECT columns disagree with target schema")

def build_mapped_sel_cell(pos_opt: Maybe<&2, Nat>, def_cell: T.Cell, srow: M.Row) -> L.Checked(T.Cell):
  match pos_opt:
    case None{}: Done{def_cell}
    case Some{p}: cell_from_src(srow, p)

def remap_sel_row(cols: List<&2, T.Column>, +defs: List<&2, Maybe<&2, T.Cell>>, +col_idx: Nat, +indices: List<&2, Nat>, +srow: M.Row) -> L.Checked(M.Row):
  match cols:
    case Nil{}: Done{Nil{}}
    case _ <> cs:
      dcell = default_cell_at(defs, col_idx)
      do L.Checked<M.Row>:
        cell : T.Cell <- build_mapped_sel_cell(find_pos_in_list(indices, col_idx, 0n), dcell, srow)
        rest : M.Row <- remap_sel_row(cs, defs, Succ{col_idx}, indices, srow)
        return cell <> rest

def remap_sel_rows(srows: T.Rows, +cols: List<&2, T.Column>, +defs: List<&2, Maybe<&2, T.Cell>>, +indices: List<&2, Nat>, acc: T.Rows) -> L.Checked(T.Rows):
  match srows:
    case Nil{}: Done{List.reverse(&2, M.Row, acc)}
    case sr <> tail:
      do L.Checked<T.Rows>:
        full : M.Row <- remap_sel_row(cols, defs, 0n, indices, sr)
        remap_sel_rows(tail, cols, defs, indices, full <> acc)

def prepare_select_rows(col_map: Maybe<&2, List<&2, Nat>>, +cols: List<&2, T.Column>, defs: List<&2, Maybe<&2, T.Cell>>,
    source_cols: List<&2, T.Column>, extra: T.Rows) -> L.Checked(T.Rows):
  match col_map:
    case None{}:
      do L.Checked<T.Rows>:
        _ : Unit <- P.expect(Unit, compatible_columns(cols, source_cols), Unit{}, "SELECT columns disagree with target schema")
        return extra
    case Some{+idxs}:
      do L.Checked<T.Rows>:
        _ : Unit <- compatible_mapped_cols(idxs, cols, source_cols)
        remap_sel_rows(extra, cols, defs, idxs, Nil{})

# --- Table Alteration & Delta Emission ---

type Change is Data:
  AddValues{col_names: Maybe<&2, List<&2, String>>, values: V.RawRows}
  AddSelection{col_names: Maybe<&2, List<&2, String>>, source: T.Table}
  Drop{}
  ModifyRows{operation: M.Operation, condition: Maybe<&2, L.Tokens>}

type Changed is Data:
  Missing{}
  Changed{entries: Entries, metas: CM.MetaList, dirty: Bool, deltas: CM.Deltas}

def modify_delta(op: M.Operation, key: String, dirty: Bool, dels: List<&2, U32>, patches: List<&2, CM.RowPatch>) -> CM.Deltas:
  match op dirty:
    case _ False{}: Nil{}
    case M.Delete{} True{}: [CM.DeltaDelete{key, dels}]
    case M.Update{_} True{}: [CM.DeltaUpdate{key, patches}]

def updated_entry(result: M.ResultRows, op: M.Operation, cols: List<&2, T.Column>, +key: String, tail: Entries, metas: CM.MetaList) -> Changed:
  M.ResultRows{updated, +dirty, dels, patches} = result
  Changed{SQL.Entry{key, T.Table{cols, updated}} <> tail, metas, dirty, modify_delta(op, key, dirty, dels, patches)}

def insert_deltas(key: String, +added: T.Rows) -> CM.Deltas:
  Bool.pick(CM.Deltas, List.is_empty(&2, M.Row, added), Nil{}, [CM.DeltaInsert{key, added}])

def change_table(change: Change, +key: String, table: T.Table, tail: Entries, +metas: CM.MetaList) -> L.Checked(Changed):
  match change table:
    case Drop{} _:
      Done{Changed{tail, CM.drop_meta_upper(metas, String.to_upper(key)), True{}, [CM.DeltaDrop{key}]}}
    case AddValues{cnames, values} T.Table{+cols, rows}:
      +constraints : CM.TableConstraints = CM.get_constraints(metas, key, cols)
      do L.Checked<Changed>:
        col_map : Maybe<&2, List<&2, Nat>> <- resolve_col_map(cnames, cols)
        +added : T.Rows <- parse_value_rows_go(values, col_map, cols, M.constraints_defaults(constraints), Nil{})
        +all_rows : T.Rows = CM.append_rows(rows, added)
        _ : Unit <- CM.check_constraints(constraints, cols, all_rows)
        return Changed{SQL.Entry{key, T.Table{cols, all_rows}} <> tail, metas, Bool.not(List.is_empty(&2, M.Row, added)), insert_deltas(key, added)}
    case AddSelection{cnames, T.Table{source_cols, extra}} T.Table{+cols, rows}:
      +constraints : CM.TableConstraints = CM.get_constraints(metas, key, cols)
      do L.Checked<Changed>:
        col_map : Maybe<&2, List<&2, Nat>> <- resolve_col_map(cnames, cols)
        +added : T.Rows <- prepare_select_rows(col_map, cols, M.constraints_defaults(constraints), source_cols, extra)
        +all_rows : T.Rows = CM.append_rows(rows, added)
        _ : Unit <- CM.check_constraints(constraints, cols, all_rows)
        return Changed{SQL.Entry{key, T.Table{cols, all_rows}} <> tail, metas, Bool.not(List.is_empty(&2, M.Row, added)), insert_deltas(key, added)}
    case ModifyRows{+op, condition} T.Table{+cols, rows}:
      +constraints : CM.TableConstraints = CM.get_constraints(metas, key, cols)
      do L.Checked<Changed>:
        result : M.ResultRows <- M.apply(op, condition, cols, constraints, rows)
        return updated_entry(result, op, cols, key, tail, metas)

def prepend_rev(rev: Entries, change: Changed) -> Changed:
  match change:
    case Missing{}: Missing{}
    case Changed{entries, metas, dirty, deltas}: Changed{List.reverse.go(&2, SQL.Entry, rev, entries), metas, dirty, deltas}

def change_branch(found: Bool, key: String, table: T.Table, tail: Entries, metas: CM.MetaList, change: Change, rev: Entries, more: Unit -> L.Checked(Changed)) -> L.Checked(Changed):
  match found:
    case True{}:
      do L.Checked<Changed>:
        result : Changed <- change_table(change, key, table, tail, metas)
        return prepend_rev(rev, result)
    case False{}: more(Unit{})

def change_entries_go(xs: Entries, +metas: CM.MetaList, +upper: String, +change: Change, +rev: Entries) -> L.Checked(Changed):
  match xs:
    case Nil{}: Done{Missing{}}
    case SQL.Entry{+key, +table} <> +tail:
      change_branch(String.eq(String.to_upper(key), upper), key, table, tail, metas, change, rev,
        _ => change_entries_go(tail, metas, upper, change, SQL.Entry{key, table} <> rev))

def change_entries_upper(xs: Entries, metas: CM.MetaList, upper: String, change: Change) -> L.Checked(Changed):
  change_entries_go(xs, metas, upper, change, Nil{})

def stored_change(result: Changed, original: Catalog, local: Entries, tmeta: CM.MetaList, optional: Bool) -> L.Checked(Edit):
  match result optional:
    case Changed{entries, smeta, dirty, deltas} _:
      Done{Edit{Catalog{entries, local, smeta, tmeta}, dirty, deltas}}
    case Missing{} True{}: Done{Edit{original, False{}, Nil{}}}
    case Missing{} False{}: L.error(Edit, "unknown table")

def local_change(result: Changed, c: Catalog, upper: String, change: Change, optional: Bool) -> L.Checked(Edit):
  match result c:
    case Changed{entries, tmeta, _, _} Catalog{stored, _, smeta, _}:
      Done{Edit{Catalog{stored, entries, smeta, tmeta}, False{}, Nil{}}}
    case Missing{} Catalog{+stored, +local, +smeta, +tmeta}:
      do L.Checked<Edit>:
        res : Changed <- change_entries_upper(stored, smeta, upper, change)
        stored_change(res, Catalog{stored, local, smeta, tmeta}, local, tmeta, optional)

def alter(c: Catalog, name: String, +change: Change, optional: Bool) -> L.Checked(Edit):
  Catalog{stored, +local, smeta, +tmeta} = c
  +upper = String.to_upper(name)
  do L.Checked<Edit>:
    res : Changed <- change_entries_upper(local, tmeta, upper, change)
    local_change(res, Catalog{stored, local, smeta, tmeta}, upper, change, optional)

# --- SQL Statement Dispatch ---

def insert_vals(c: Catalog, name: String, cnames: Maybe<&2, List<&2, String>>, tokens: L.Tokens) -> L.Checked(Edit):
  do L.Checked<Edit>:
    rows : V.RawRows <- V.parse_raw_rows(tokens)
    alter(c, name, AddValues{cnames, rows}, False{})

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
    case True{}: create(tail, c, True{}, external)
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
    case True{}: create(tail, c, False{}, external)
    case False{}: exec_create_temp(String.eq(kw, "TEMP") || String.eq(kw, "TEMPORARY"), tail, c, external)

def exec_create(tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match tail:
    case L.Keyword{+kw} <> rest: exec_create_kw(String.eq(kw, "TABLE"), kw, rest, c, external)
    case _: bad_statement()

def exec_insert_query(is_q: Bool, kw: String, name: String, cnames: Maybe<&2, List<&2, String>>, tail: L.Tokens, +c: Catalog, external: Entries) -> L.Checked(Edit):
  match is_q:
    case False{}: bad_statement()
    case True{}:
      do L.Checked<Edit>:
        source : T.Table <- SQL.raw_query_tokens(L.Keyword{kw} <> tail, List.append(&2, SQL.Entry, external, visible(c)))
        alter(c, name, AddSelection{cnames, source}, False{})

def exec_insert_kind(is_values: Bool, +kw: String, name: String, cnames: Maybe<&2, List<&2, String>>, tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match is_values:
    case True{}: insert_vals(c, name, cnames, tail)
    case False{}: exec_insert_query(String.eq(kw, "SELECT") || String.eq(kw, "WITH"), kw, name, cnames, tail, c, external)

def exec_insert_after_cols(name: String, cnames: Maybe<&2, List<&2, String>>, rest: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match rest:
    case L.Keyword{+kw} <> t: exec_insert_kind(String.eq(kw, "VALUES"), kw, name, cnames, t, c, external)
    case _: bad_statement()

def exec_insert_target(rest: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match rest:
    case L.Name{n} <> L.Symbol{40} <> tail:
      do L.Checked<Edit>:
        +tp : P.TokPair <- P.take_parens(tail)
        cnames : List<&2, String> <- parse_key_names(P.tp_inner(tp))
        exec_insert_after_cols(n, Some{cnames}, P.tp_rest(tp), c, external)
    case L.Name{n} <> tail: exec_insert_after_cols(n, None{}, tail, c, external)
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

def exec_query(kw: String, tail: L.Tokens, +c: Catalog, external: Entries) -> L.Checked(Edit):
  do L.Checked<Edit>:
    _ : T.Table <- SQL.query_tokens(L.Keyword{kw} <> tail, List.append(&2, SQL.Entry, external, visible(c)))
    return Edit{c, False{}, Nil{}}

def dispatch_query(ok: Bool, kw: String, tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match ok:
    case True{}: exec_query(kw, tail, c, external)
    case False{}: bad_statement()

def dispatch_update(ok: Bool, +kw: String, tail: L.Tokens, c: Catalog, external: Entries) -> L.Checked(Edit):
  match ok:
    case True{}: exec_update(tail, c)
    case False{}: dispatch_query(String.eq(kw, "SELECT") || String.eq(kw, "WITH"), kw, tail, c, external)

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
