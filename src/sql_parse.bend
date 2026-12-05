import Base
import ./sql_lexer.bend as L
import ./table.bend as T
import ./sql_real.bend as Real

type Split is Data:
  BeforeAfter{before: L.Tokens, found: Bool, after: L.Tokens}

def delimiter(token: L.Token, key: L.Token) -> Bool:
  match token key:
    case L.Keyword{x} L.Keyword{y}: String.eq(x, y)
    case L.Symbol{x} L.Symbol{y}: U32.is_eq(x, y)
    case _ _: False{}

# Track parenthesis depth and CASE..END depth so top-level clause/comma/AS/cast
# splits never tear apart subqueries, IN/VALUES lists, or CASE expressions.
def next_pdepth(tok: L.Token, +pd: U32) -> U32:
  match tok:
    case L.Symbol{40}: U32.inc(pd)
    case L.Symbol{41}: Bool.pick(U32, U32.is_zero(pd), 0, (pd - 1 : U32))
    case _: pd

def next_cdepth(tok: L.Token, +cd: U32) -> U32:
  match tok:
    case L.Keyword{"CASE"}: U32.inc(cd)
    case L.Keyword{"END"}: Bool.pick(U32, U32.is_zero(cd), 0, (cd - 1 : U32))
    case _: cd

type SplitState is Data:
  SplitDone{result: Split}
  SplitCont{acc: L.Tokens, pd: U32, cd: U32}

def split_step(found: Bool, +h: L.Token, tail: L.Tokens, acc: L.Tokens, pd: U32, cd: U32) -> SplitState:
  match found:
    case True{}: SplitDone{BeforeAfter{List.reverse(&2, L.Token, acc), True{}, tail}}
    case False{}: SplitCont{h <> acc, next_pdepth(h, pd), next_cdepth(h, cd)}

def split_go(tokens: L.Tokens, +key: L.Token, state: SplitState) -> Split:
  match tokens state:
    case _ SplitDone{res}: res
    case Nil{} SplitCont{acc, _, _}: BeforeAfter{List.reverse(&2, L.Token, acc), False{}, Nil{}}
    case +h <> +t SplitCont{acc, +pd, +cd}:
      hit = U32.is_zero(pd) && U32.is_zero(cd) && delimiter(h, key)
      split_go(t, key, split_step(hit, h, t, acc, pd, cd))

def split(tokens: L.Tokens, key: L.Token) -> Split:
  split_go(tokens, key, SplitCont{Nil{}, 0, 0})

def expect(-A: Type, ok: Bool, value: A, error: String) -> L.Checked(A):
  match ok:
    case True{}: Done{value}
    case False{}: L.error(A, error)

# Extract balanced (...) content after consuming the opening '('.
type TokPair is Data:
  TokPair{inner: L.Tokens, rest: L.Tokens}

def tp_inner(tp: TokPair) -> L.Tokens:
  TokPair{inner, _} = tp
  inner

def tp_rest(tp: TokPair) -> L.Tokens:
  TokPair{_, rest} = tp
  rest

def take_parens_go(tokens: L.Tokens, +depth: U32, acc: L.Tokens) -> L.Checked(TokPair):
  match tokens:
    case Nil{}: L.error(TokPair, "unclosed '(' in SQL")
    case L.Symbol{40} <> tail: take_parens_go(tail, U32.inc(depth), L.Symbol{40} <> acc)
    case L.Symbol{41} <> +tail:
      match depth:
        case 0: Done{TokPair{List.reverse(&2, L.Token, acc), tail}}
        case k: take_parens_go(tail, (k - 1 : U32), L.Symbol{41} <> acc)
    case tok <> tail: take_parens_go(tail, depth, tok <> acc)

def take_parens(tokens: L.Tokens) -> L.Checked(TokPair):
  take_parens_go(tokens, 0, Nil{})

# A typed SQL literal, including its display name when projected without an AS.
type Literal is Data:
  Lit{cell: T.Cell, kind: String, label: String}

def integer_type(+hi: U32, +lo: U32) -> String:
  fits = (U32.is_zero(hi) && U32.is_lt(lo, 2147483648)) || (U32.is_eq(hi, 4294967295) && U32.is_ge(lo, 2147483648))
  Bool.pick(String, fits, "INTEGER", "BIGINT")

type Words is Data:
  Words{hi: U32, lo: U32}

def decimal_step(+d: U32, w: Words) -> L.Checked(Words):
  Words{+hi, +lo} = w
  +low = U32.add(U32.mul(U32.and(lo, 65535), 10), U32.sub(d, 48))
  +mid = U32.add(U32.mul(U32.shrn(lo, 16n), 10), U32.shrn(low, 16n))
  +carry = U32.shrn(mid, 16n)
  valid = Char.is_digit(Chr{d}) && U32.is_le(hi, U32.div(U32.sub(4294967295, carry), 10))
  expect(Words, valid, Words{U32.add(U32.mul(hi, 10), carry), U32.or(U32.shln(mid, 16n), U32.and(low, 65535))}, "invalid or overflowing integer literal")

def decimal_go(digits: String, state: L.Checked(Words)) -> L.Checked(Words):
  match digits state:
    case _ Fail{err}: Fail{err}
    case SNil{} Done{w}: Done{w}
    case SCon{Chr{d}, rest} Done{w}: decimal_go(rest, decimal_step(d, w))

def decimal(digits: String, hi: U32, lo: U32) -> L.Checked(Words):
  decimal_go(digits, Done{Words{hi, lo}})

def signed_pos(ok: Bool, +hi: U32, +lo: U32, label: String) -> L.Checked(Literal):
  match ok:
    case True{}: Done{Lit{T.Signed{hi, lo}, integer_type(hi, lo), label}}
    case False{}: L.error(Literal, "integer exceeds BIGINT")

def signed_neg(ok: Bool, +hi: U32, +lo: U32, label: String) -> L.Checked(Literal):
  match ok:
    case True{}:
      +upper = U32.sub(U32.sub(0, hi), Bool.to_u32(U32.is_ne(lo, 0)))
      +lower = U32.sub(0, lo)
      Done{Lit{T.Signed{upper, lower}, integer_type(upper, lower), "-" ++ label}}
    case False{}: L.error(Literal, "integer exceeds BIGINT")

def signed_words(negative: Bool, +hi: U32, +lo: U32, label: String) -> L.Checked(Literal):
  match negative:
    case False{}: signed_pos(U32.is_lt(hi, 2147483648), hi, lo, label)
    case True{}: signed_neg(U32.is_lt(hi, 2147483648) || (U32.is_eq(hi, 2147483648) && U32.is_zero(lo)), hi, lo, label)

def signed_result(w: Words, negative: Bool, label: String) -> L.Checked(Literal):
  Words{hi, lo} = w
  signed_words(negative, hi, lo, label)

def integer(+text: String, negative: Bool) -> L.Checked(Literal):
  do L.Checked<Literal>:
    words : Words <- decimal(text, 0, 0)
    signed_result(words, negative, text)

def unsigned_limit(+kind: String) -> U32:
  Bool.pick(U32, String.eq(kind, "UTINYINT"), 255, Bool.pick(U32, String.eq(kind, "USMALLINT"), 65535, 4294967295))

def unsigned_kind(+kind: String) -> Bool:
  String.eq(kind, "UTINYINT") || String.eq(kind, "USMALLINT") || String.eq(kind, "UINTEGER") || String.eq(kind, "UBIGINT")

def narrow_signed_kind(+kind: String) -> Bool:
  String.eq(kind, "TINYINT") || String.eq(kind, "SMALLINT")

def unsigned_rank(+kind: String) -> U32:
  Bool.pick(U32, String.eq(kind, "UTINYINT"), 1,
    Bool.pick(U32, String.eq(kind, "USMALLINT"), 2,
      Bool.pick(U32, String.eq(kind, "UINTEGER") || String.eq(kind, "UINT"), 3,
        Bool.pick(U32, String.eq(kind, "UBIGINT"), 4, 0))))

def unsigned_widens(source: String, target: String) -> Bool:
  +sr = unsigned_rank(source)
  +tr = unsigned_rank(target)
  U32.is_ne(sr, 0) && U32.is_ne(tr, 0) && U32.is_le(sr, tr)

def signed_rank(+kind: String) -> U32:
  Bool.pick(U32, String.eq(kind, "TINYINT"), 1,
    Bool.pick(U32, String.eq(kind, "SMALLINT"), 2,
      Bool.pick(U32, String.eq(kind, "INTEGER") || String.eq(kind, "INT"), 3,
        Bool.pick(U32, String.eq(kind, "BIGINT"), 4, 0))))

def signed_widens(source: String, target: String) -> Bool:
  +sr = signed_rank(source)
  +tr = signed_rank(target)
  U32.is_ne(sr, 0) && U32.is_ne(tr, 0) && U32.is_le(sr, tr)

def supported_null_cast(+typ: String) -> Bool:
  U32.is_ne(signed_rank(typ), 0) || unsigned_kind(typ) || String.eq(typ, "VARCHAR") || String.eq(typ, "BOOLEAN") || String.eq(typ, "FLOAT") || String.eq(typ, "DOUBLE") || String.eq(typ, "BLOB")

def narrow_signed_fits(kind: String, +hi: U32, +lo: U32) -> Bool:
  match kind:
    case "TINYINT": (U32.is_zero(hi) && U32.is_le(lo, 127)) || (U32.is_eq(hi, 4294967295) && U32.is_ge(lo, 4294967168))
    case "SMALLINT": (U32.is_zero(hi) && U32.is_le(lo, 32767)) || (U32.is_eq(hi, 4294967295) && U32.is_ge(lo, 4294934528))
    case _: False{}

def narrow_signed_value(lit: Literal, +kind: String) -> L.Checked(Literal):
  match lit:
    case Lit{T.Signed{+hi, +lo}, _, label}:
      expect(Literal, narrow_signed_fits(kind, hi, lo), Lit{T.Signed{hi, lo}, kind, label}, "signed literal exceeds its target type")
    case _: L.error(Literal, "unsupported SQL cast")

def unsigned_value(words: Words, +kind: String, label: String) -> L.Checked(Literal):
  Words{+hi, +lo} = words
  fits = String.eq(kind, "UBIGINT") || (U32.is_zero(hi) && U32.is_le(lo, unsigned_limit(kind)))
  expect(Literal, fits, Lit{T.Unsigned{hi, lo}, kind, label}, "unsigned literal exceeds its target type")

type NumParts is Data:
  IntParts{digits: String}
  RealParts{whole: String, frac: String, exp_neg: Bool, exp_digits: String}

def split_num_exp_sign(neg: Bool, plus: Bool, rest: String, orig: String, whole: String, frac: String) -> NumParts:
  match neg plus:
    case True{} _: RealParts{whole, frac, True{}, rest}
    case _ True{}: RealParts{whole, frac, False{}, rest}
    case _ _: RealParts{whole, frac, False{}, orig}

def split_num_exp(s: String, whole: String, frac: String) -> NumParts:
  match s:
    case SCon{Chr{+code}, +rest}:
      split_num_exp_sign(U32.is_eq(code, 45), U32.is_eq(code, 43), rest, SCon{Chr{code}, rest}, whole, frac)
    case empty: RealParts{whole, frac, False{}, empty}

def split_num_frac_next(is_exp: Bool, rest: String, whole: String, acc: String, cont: Unit -> NumParts) -> NumParts:
  match is_exp:
    case True{}: split_num_exp(rest, whole, String.reverse(acc))
    case False{}: cont(Unit{})

def split_num_frac(s: String, +whole: String, +acc: String) -> NumParts:
  match s:
    case SNil{}: RealParts{whole, String.reverse(acc), False{}, "0"}
    case SCon{Chr{+code}, +rest}:
      split_num_frac_next(U32.is_eq(code, 101) || U32.is_eq(code, 69), rest, whole, acc, _ => split_num_frac(rest, whole, SCon{Chr{code}, acc}))

def split_num_int_next(is_dot: Bool, is_exp: Bool, rest: String, acc: String, cont: Unit -> NumParts) -> NumParts:
  match is_dot is_exp:
    case True{} _: split_num_frac(rest, String.reverse(acc), "")
    case _ True{}: split_num_exp(rest, String.reverse(acc), "")
    case _ _: cont(Unit{})

def split_num_int(s: String, +acc: String) -> NumParts:
  match s:
    case SNil{}: IntParts{String.reverse(acc)}
    case SCon{Chr{+code}, +rest}:
      split_num_int_next(U32.is_eq(code, 46), U32.is_eq(code, 101) || U32.is_eq(code, 69), rest, acc, _ => split_num_int(rest, SCon{Chr{code}, acc}))

def split_num(s: String) -> NumParts:
  split_num_int(s, "")

def is_plain_int_parts(parts: NumParts) -> Bool:
  match parts:
    case IntParts{_}: True{}
    case RealParts{_, _, _, _}: False{}

def is_plain_int(s: String) -> Bool:
  is_plain_int_parts(split_num(s))

def is_numeric_tokens(tokens: L.Tokens) -> Bool:
  match tokens:
    case L.Number{_} <> Nil{}: True{}
    case L.Symbol{45} <> L.Number{_} <> Nil{}: True{}
    case L.Symbol{43} <> L.Number{_} <> Nil{}: True{}
    case _: False{}

def real_sci_literal(whole: String, fraction: String, exp_neg: Bool, exp_digits: String, negative: Bool, +kind: String, label: String) -> L.Checked(Literal):
  do L.Checked<Literal>:
    c : T.Cell <- Real.parse_sci(whole, fraction, exp_neg, exp_digits, negative, kind)
    return Lit{c, kind, label}

def bad_literal() -> L.Checked(Literal):
  L.error(Literal, "expected an integer, string, boolean, or NULL literal")

def number_parts_literal(parts: NumParts, +raw: String, +negative: Bool) -> L.Checked(Literal):
  match parts:
    case IntParts{digits}: integer(digits, negative)
    case RealParts{w, f, en, ed}:
      real_sci_literal(w, f, en, ed, negative, "DOUBLE", Bool.pick(String, negative, "-" ++ raw, raw))

def number_literal(+raw: String, negative: Bool) -> L.Checked(Literal):
  number_parts_literal(split_num(raw), raw, negative)

def signed_literal(tail: L.Tokens, negative: Bool) -> L.Checked(Literal):
  match tail:
    case L.Number{w} <> Nil{}: number_literal(w, negative)
    case _: bad_literal()

def keyword_literal_null(is_null: Bool) -> L.Checked(Literal):
  match is_null:
    case True{}: Done{Lit{T.Null{}, "NULL", "NULL"}}
    case False{}: bad_literal()

def keyword_literal_false(is_false: Bool, kw: String) -> L.Checked(Literal):
  match is_false:
    case True{}: Done{Lit{T.Boolean{False{}}, "BOOLEAN", "false"}}
    case False{}: keyword_literal_null(String.eq(kw, "NULL"))

def keyword_literal(is_true: Bool, +kw: String) -> L.Checked(Literal):
  match is_true:
    case True{}: Done{Lit{T.Boolean{True{}}, "BOOLEAN", "true"}}
    case False{}: keyword_literal_false(String.eq(kw, "FALSE"), kw)

def literal(tokens: L.Tokens) -> L.Checked(Literal):
  match tokens:
    case L.Number{w} <> Nil{}: number_literal(w, False{})
    case L.Symbol{45} <> tail: signed_literal(tail, True{})
    case L.Symbol{43} <> tail: signed_literal(tail, False{})
    case L.StringLiteral{+s} <> Nil{}: Done{Lit{T.Utf8{s}, "VARCHAR", s}}
    case L.Keyword{+kw} <> Nil{}: keyword_literal(String.eq(kw, "TRUE"), kw)
    case _: bad_literal()

# Normalize SQL type aliases to canonical Bend-Arrow column type names.
def canonical_type(+kind: String) -> String:
  Bool.pick(String, String.eq(kind, "INT"), "INTEGER",
    Bool.pick(String, String.eq(kind, "UINT"), "UINTEGER",
      Bool.pick(String, String.eq(kind, "REAL"), "FLOAT",
        Bool.pick(String, String.eq(kind, "TEXT"), "VARCHAR",
          Bool.pick(String, String.eq(kind, "BOOL"), "BOOLEAN",
            Bool.pick(String, String.eq(kind, "BYTEA"), "BLOB", kind))))))

def target_numeric_kind(+kind: String) -> Bool:
  unsigned_kind(kind) || narrow_signed_kind(kind) || String.eq(kind, "FLOAT") || String.eq(kind, "DOUBLE")

# --- Full SQL Expression & Predicate AST ---

type ColName is Data:
  Unqualified{name: String}
  Qualified{table: String, name: String}

type Comparison is Data:
  Equal{}
  Unequal{}
  Less{}
  Greater{}
  AtMost{}
  AtLeast{}

type CaseBranch is Data:
  WhenPred{cond: Pred, result: Expr}
  WhenVal{val: Expr, result: Expr}

type Expr is Data:
  Field{col: ColName}
  Constant{literal: Literal}
  RawNum{raw: String, negative: Bool}
  RowCount{}
  ColumnCount{col: ColName}
  ColumnSum{col: ColName}
  CastExpr{inner: Expr, target: String}
  CaseSearched{branches: List<&2, CaseBranch>, fallback: Maybe<&2, Expr>}
  CaseSimple{subject: Expr, branches: List<&2, CaseBranch>, fallback: Maybe<&2, Expr>}
  PredExpr{pred: Pred}
  SubqueryScalar{tokens: L.Tokens}
  SubqueryCell{cell: T.Cell, kind: String}

type Pred is Data:
  Always{value: Bool}
  NotPred{inner: Pred}
  Both{left: Pred, right: Pred}
  EitherTrue{left: Pred, right: Pred}
  IsNull{expr: Expr, invert: Bool}
  CmpExpr{left: Expr, op: Comparison, right: Expr}
  LikePred{expr: Expr, pattern: Expr, escape: Maybe<&2, Expr>, case_insensitive: Bool, invert: Bool}
  InList{expr: Expr, items: List<&2, Expr>, invert: Bool}
  InSubquery{expr: Expr, tokens: L.Tokens, invert: Bool}
  InValues{expr: Expr, values: List<&2, T.Cell>, elem_kind: String, invert: Bool}
  BetweenPred{expr: Expr, low: Expr, high: Expr, invert: Bool}
  ExistsSubquery{tokens: L.Tokens, invert: Bool}

type Item is Data:
  Item{expression: Expr, alias: Maybe<&2, String>, cast: Maybe<&2, String>}

type SelectItem is Data:
  SelectStar{}
  SelectTableStar{table: String}
  SelectProj{item: Item}

# --- Cast & Numeric Literal Helpers ---

def signed_or_real_lit(+kind: String, +whole: String, +negative: Bool, narrow: Bool) -> L.Checked(Literal):
  match narrow:
    case True{}:
      do L.Checked<Literal>:
        lit : Literal <- integer(whole, negative)
        narrow_signed_value(lit, kind)
    case False{}:
      real_sci_literal(whole, "", False{}, "0", negative, kind, Bool.pick(String, negative, "-" ++ whole, whole))

def numeric_lit(+kind: String, +whole: String, +negative: Bool, unsigned: Bool) -> L.Checked(Literal):
  match unsigned:
    case True{}:
      do L.Checked<Literal>:
        _ : Unit <- expect(Unit, Bool.not(negative), Unit{}, "unsigned integer cannot be negative")
        w : Words <- decimal(whole, 0, 0)
        unsigned_value(w, kind, whole)
    case False{}: signed_or_real_lit(kind, whole, negative, narrow_signed_kind(kind))

def cast_number_parts_lit(parts: NumParts, +raw: String, +negative: Bool, +kind: String) -> L.Checked(Literal):
  match parts:
    case IntParts{digits}: numeric_lit(kind, digits, negative, unsigned_kind(kind))
    case RealParts{w, f, en, ed}:
      real_sci_literal(w, f, en, ed, negative, kind, Bool.pick(String, negative, "-" ++ raw, raw))

def cast_number_lit(+raw: String, negative: Bool, kind: String) -> L.Checked(Literal):
  cast_number_parts_lit(split_num(raw), raw, negative, kind)

def cast_number(raw: String, negative: Bool, kind: String) -> L.Checked(Expr):
  do L.Checked<Expr>:
    lit : Literal <- cast_number_lit(raw, negative, kind)
    return Constant{lit}

def cast_type_name(rest: L.Tokens) -> L.Checked(String):
  match rest:
    case Con{L.Symbol{58}, Con{L.Name{name}, Nil{}}}: Done{canonical_type(String.to_upper(name))}
    case _: L.error(String, "expected ::TYPE")

def cast_tail(rest: L.Tokens) -> L.Checked(Maybe<&2, String>):
  do L.Checked<Maybe<&2, String>>:
    name : String <- cast_type_name(rest)
    return Some{name}

def cast_none(rest: L.Tokens) -> L.Checked(Maybe<&2, String>):
  match rest:
    case Nil{}: Done{None{}}
    case _: L.error(Maybe<&2, String>, "expected ::TYPE")

def cast(found: Bool, rest: L.Tokens) -> L.Checked(Maybe<&2, String>):
  match found:
    case True{}: cast_tail(rest)
    case False{}: cast_none(rest)

def literal_from_expr(e: Expr) -> L.Checked(Literal):
  match e:
    case Constant{lit}: Done{lit}
    case RawNum{raw, neg}: number_literal(raw, neg)
    case _: bad_literal()

def cast_literal_checked(lit: Literal, +target: String) -> L.Checked(Literal):
  Lit{cell, +old, label} = lit
  +source = canonical_type(old)
  allowed = String.eq(source, target) || signed_widens(source, target) || unsigned_widens(source, target) || (String.eq(source, "NULL") && supported_null_cast(target))
  expect(Literal, allowed, Lit{cell, target, label}, "unsupported SQL cast")

def is_subquery_tokens(tokens: L.Tokens) -> Bool:
  match tokens:
    case L.Keyword{+kw} <> _: String.eq(kw, "SELECT") || String.eq(kw, "WITH")
    case _: False{}

def is_not_pred_kw(+kw: String) -> Bool:
  String.eq(kw, "IN") || String.eq(kw, "LIKE") || String.eq(kw, "ILIKE") || String.eq(kw, "BETWEEN")

def starts_not_suffix(tail: L.Tokens) -> Bool:
  match tail:
    case L.Keyword{kw} <> _: is_not_pred_kw(kw)
    case _: False{}

def starts_kw_suffix(+kw: String, tail: L.Tokens) -> Bool:
  String.eq(kw, "IS") || is_not_pred_kw(kw) || (String.eq(kw, "NOT") && starts_not_suffix(tail))

def has_head_sym(tail: L.Tokens, want: U32) -> Bool:
  match tail:
    case L.Symbol{c} <> _: U32.is_eq(c, want)
    case _: False{}

def starts_sym_suffix(+code: U32, +tail: L.Tokens) -> Bool:
  U32.is_eq(code, 61) || U32.is_eq(code, 60) || U32.is_eq(code, 62)
    || (U32.is_eq(code, 33) && has_head_sym(tail, 61))
    || (U32.is_eq(code, 58) && has_head_sym(tail, 58))

def starts_pred_suffix(tokens: L.Tokens) -> Bool:
  match tokens:
    case L.Symbol{c} <> tail: starts_sym_suffix(c, tail)
    case L.Keyword{kw} <> tail: starts_kw_suffix(kw, tail)
    case _: False{}

def is_escape_tok(tok: L.Token) -> Bool:
  match tok:
    case L.Name{s}: String.eq(String.to_upper(s), "ESCAPE")
    case _: False{}

# --- Recursive-Descent Parser for Expressions & Predicates ---

type ParseVal is Data:
  PVExpr{expr: Expr, rest: L.Tokens}
  PVPred{pred: Pred, rest: L.Tokens}
  PVBranches{branches: List<&2, CaseBranch>, fallback: Maybe<&2, Expr>, rest: L.Tokens}
  PVExprs{exprs: List<&2, Expr>, rest: L.Tokens}

def pv_expr(v: ParseVal) -> L.Checked(Expr):
  match v:
    case PVExpr{e, _}: Done{e}
    case _: L.error(Expr, "internal expression parser error")

def pv_pred(v: ParseVal) -> L.Checked(Pred):
  match v:
    case PVPred{p, _}: Done{p}
    case _: L.error(Pred, "internal predicate parser error")

def pv_rest(v: ParseVal) -> L.Tokens:
  match v:
    case PVExpr{_, r}: r
    case PVPred{_, r}: r
    case PVBranches{_, _, r}: r
    case PVExprs{_, r}: r

def pv_expect_expr_eof(v: ParseVal) -> L.Checked(Expr):
  match v:
    case PVExpr{e, Nil{}}: Done{e}
    case _: L.error(Expr, "unexpected trailing tokens in SQL expression")

def pv_expect_pred_eof(v: ParseVal) -> L.Checked(Pred):
  match v:
    case PVPred{p, Nil{}}: Done{p}
    case _: L.error(Pred, "unexpected trailing tokens in SQL predicate")

def aggregate_fn_col_is_count(is_count: Bool, func: String, col: ColName) -> L.Checked(Expr):
  match is_count:
    case True{}: Done{ColumnCount{col}}
    case False{}:
      expect(Expr, String.eq(func, "SUM"), ColumnSum{col}, "expected COUNT(column) or SUM(column)")

def aggregate_fn_col(+func: String, col: ColName) -> L.Checked(Expr):
  aggregate_fn_col_is_count(String.eq(func, "COUNT"), func, col)

def call_arg_inner(func: String, inner: L.Tokens) -> L.Checked(Expr):
  match inner:
    case L.Symbol{42} <> Nil{}:
      expect(Expr, String.eq(String.to_upper(func), "COUNT"), RowCount{}, "expected COUNT(*)")
    case L.Name{t} <> L.Symbol{46} <> L.Name{c} <> Nil{}:
      aggregate_fn_col(String.to_upper(func), Qualified{t, c})
    case L.Name{c} <> Nil{}:
      aggregate_fn_col(String.to_upper(func), Unqualified{c})
    case _: L.error(Expr, "expected COUNT(*), COUNT(column), or SUM(column)")

def apply_cast_rawnum(special: Bool, w: String, neg: Bool, kind: String) -> L.Checked(Expr):
  match special:
    case True{}: cast_number(w, neg, kind)
    case False{}:
      do L.Checked<Expr>:
        lit : Literal <- number_literal(w, neg)
        return CastExpr{Constant{lit}, kind}

def apply_cast_to_expr(e: Expr, +kind: String) -> L.Checked(Expr):
  match e:
    case RawNum{w, neg}: apply_cast_rawnum(target_numeric_kind(kind), w, neg, kind)
    case other: Done{CastExpr{other, kind}}

def parse_cast_suffix(tokens: L.Tokens, e: Expr) -> L.Checked(ParseVal):
  match tokens:
    case L.Symbol{58} <> L.Symbol{58} <> L.Name{typ} <> tail:
      do L.Checked<ParseVal>:
        next : Expr <- apply_cast_to_expr(e, canonical_type(String.to_upper(typ)))
        parse_cast_suffix(tail, next)
    case L.Symbol{58} <> _: L.error(ParseVal, "expected ::TYPE")
    case rest: Done{PVExpr{e, rest}}

def parse_signed_num(neg: Bool, tail: L.Tokens) -> L.Checked(ParseVal):
  match tail:
    case L.Number{w} <> rest: parse_cast_suffix(rest, RawNum{w, neg})
    case _: L.error(ParseVal, "expected numeric literal after sign")

def parse_kw_expr_null(is_null: Bool, tail: L.Tokens) -> L.Checked(ParseVal):
  match is_null:
    case True{}: parse_cast_suffix(tail, Constant{Lit{T.Null{}, "NULL", "NULL"}})
    case False{}: L.error(ParseVal, "unexpected keyword in expression")

def parse_kw_expr_false(is_false: Bool, kw: String, tail: L.Tokens) -> L.Checked(ParseVal):
  match is_false:
    case True{}: parse_cast_suffix(tail, Constant{Lit{T.Boolean{False{}}, "BOOLEAN", "false"}})
    case False{}: parse_kw_expr_null(String.eq(kw, "NULL"), tail)

def parse_kw_expr_true(is_true: Bool, +kw: String, tail: L.Tokens) -> L.Checked(ParseVal):
  match is_true:
    case True{}: parse_cast_suffix(tail, Constant{Lit{T.Boolean{True{}}, "BOOLEAN", "true"}})
    case False{}: parse_kw_expr_false(String.eq(kw, "FALSE"), kw, tail)

def parse_kw_expr(+kw: String, tail: L.Tokens) -> L.Checked(ParseVal):
  parse_kw_expr_true(String.eq(kw, "TRUE"), kw, tail)

def parse_name_expr(name: String, tail: L.Tokens) -> L.Checked(ParseVal):
  match tail:
    case L.Symbol{40} <> rest:
      do L.Checked<ParseVal>:
        +tp : TokPair <- take_parens(rest)
        e : Expr <- call_arg_inner(name, tp_inner(tp))
        parse_cast_suffix(tp_rest(tp), e)
    case L.Symbol{46} <> L.Name{col} <> rest:
      parse_cast_suffix(rest, Field{Qualified{name, col}})
    case rest:
      parse_cast_suffix(rest, Field{Unqualified{name}})

def check_pred_bare_expr(lhs: Expr, rest: L.Tokens) -> L.Checked(ParseVal):
  match lhs:
    case Constant{Lit{T.Boolean{b}, _, _}}: Done{PVPred{Always{b}, rest}}
    case Field{col}: Done{PVPred{CmpExpr{Field{col}, Equal{}, Constant{Lit{T.Boolean{True{}}, "BOOLEAN", "true"}}}, rest}}
    case CaseSearched{bs, fb}: Done{PVPred{CmpExpr{CaseSearched{bs, fb}, Equal{}, Constant{Lit{T.Boolean{True{}}, "BOOLEAN", "true"}}}, rest}}
    case CaseSimple{s, bs, fb}: Done{PVPred{CmpExpr{CaseSimple{s, bs, fb}, Equal{}, Constant{Lit{T.Boolean{True{}}, "BOOLEAN", "true"}}}, rest}}
    case PredExpr{p}: Done{PVPred{p, rest}}
    case SubqueryScalar{ts}: Done{PVPred{CmpExpr{SubqueryScalar{ts}, Equal{}, Constant{Lit{T.Boolean{True{}}, "BOOLEAN", "true"}}}, rest}}
    case CastExpr{i, t}: Done{PVPred{CmpExpr{CastExpr{i, t}, Equal{}, Constant{Lit{T.Boolean{True{}}, "BOOLEAN", "true"}}}, rest}}
    case _: L.error(ParseVal, "expected a comparison, IS [NOT] NULL, IN, BETWEEN, or LIKE predicate")

def is_kw(tokens: L.Tokens, target: String) -> Bool:
  match tokens:
    case L.Keyword{kw} <> _: String.eq(kw, target)
    case _: False{}

def expect_keyword(kw: String, tokens: L.Tokens, msg: String) -> L.Checked(L.Tokens):
  match tokens:
    case L.Keyword{got} <> tail:
      expect(L.Tokens, String.eq(got, kw), tail, msg)
    case _: L.error(L.Tokens, msg)

def unwrap_branches(v: ParseVal) -> L.Checked(List<&2, CaseBranch>):
  match v:
    case PVBranches{bs, _, _}: Done{bs}
    case _: L.error(List<&2, CaseBranch>, "internal CASE parser error")

def unwrap_fallback(v: ParseVal) -> Maybe<&2, Expr>:
  match v:
    case PVBranches{_, fb, _}: fb
    case _: None{}

def unwrap_exprs(v: ParseVal) -> L.Checked(List<&2, Expr>):
  match v:
    case PVExprs{es, _}: Done{es}
    case _: L.error(List<&2, Expr>, "internal expression list parser error")

def check_nonempty_branches(bs: List<&2, CaseBranch>) -> L.Checked(Unit):
  match bs:
    case Nil{}: L.error(Unit, "CASE requires at least one WHEN branch")
    case _: Done{Unit{}}

def check_nonempty_exprs(es: List<&2, Expr>) -> L.Checked(Unit):
  match es:
    case Nil{}: L.error(Unit, "IN (...) requires at least one value")
    case _: Done{Unit{}}

def build_case_searched(+bs: List<&2, CaseBranch>, fb: Maybe<&2, Expr>, rest: L.Tokens) -> L.Checked(ParseVal):
  do L.Checked<ParseVal>:
    _ : Unit <- check_nonempty_branches(bs)
    parse_cast_suffix(rest, CaseSearched{List.reverse(&2, CaseBranch, bs), fb})

def build_case_simple(subj: Expr, +bs: List<&2, CaseBranch>, fb: Maybe<&2, Expr>, rest: L.Tokens) -> L.Checked(ParseVal):
  do L.Checked<ParseVal>:
    _ : Unit <- check_nonempty_branches(bs)
    parse_cast_suffix(rest, CaseSimple{subj, List.reverse(&2, CaseBranch, bs), fb})

def pick_branch(cond: Bool, on_t: Unit -> L.Checked(ParseVal), on_f: Unit -> L.Checked(ParseVal)) -> L.Checked(ParseVal):
  match cond:
    case True{}: on_t(Unit{})
    case False{}: on_f(Unit{})

def like_escape_check(rest: L.Tokens, lhs: Expr, pat: Expr, ci: Bool, inv: Bool, parse_esc: L.Tokens -> L.Checked(ParseVal)) -> L.Checked(ParseVal):
  match rest:
    case +tok <> +etail:
      pick_branch(is_escape_tok(tok),
        _ => parse_esc(etail),
        _ => Done{PVPred{LikePred{lhs, pat, None{}, ci, inv}, tok <> etail}})
    case Nil{}: Done{PVPred{LikePred{lhs, pat, None{}, ci, inv}, Nil{}}}

def in_list_next(rest: L.Tokens, e: Expr, acc: List<&2, Expr>, cont: L.Tokens -> List<&2, Expr> -> L.Checked(ParseVal)) -> L.Checked(ParseVal):
  match rest:
    case Nil{}: Done{PVExprs{List.reverse(&2, Expr, e <> acc), Nil{}}}
    case L.Symbol{44} <> Nil{}: L.error(ParseVal, "trailing comma in IN list")
    case L.Symbol{44} <> more: cont(more)(e <> acc)
    case _: L.error(ParseVal, "expected ',' or ')' in IN list")

# Classify predicate suffix without giant nested string-literal pattern tables.
type SuffixKind is Data:
  SufNone{}
  SufIsNull{invert: Bool, rest: L.Tokens}
  SufIsBad{}
  SufIn{invert: Bool, rest: L.Tokens}
  SufBetween{invert: Bool, rest: L.Tokens}
  SufLike{invert: Bool, ci: Bool, rest: L.Tokens}
  SufCmp{op: Comparison, rest: L.Tokens}

def classify_is_not(tail: L.Tokens) -> SuffixKind:
  match tail:
    case L.Keyword{kw} <> rest:
      Bool.pick(SuffixKind, String.eq(kw, "NULL"), SufIsNull{True{}, rest}, SufIsBad{})
    case _: SufIsBad{}

def classify_is(tail: L.Tokens) -> SuffixKind:
  match tail:
    case L.Keyword{+kw} <> +rest:
      Bool.pick(SuffixKind, String.eq(kw, "NULL"), SufIsNull{False{}, rest},
        Bool.pick(SuffixKind, String.eq(kw, "NOT"), classify_is_not(rest), SufIsBad{}))
    case _: SufIsBad{}

def classify_negatable(+kw: String, +tail: L.Tokens, +inv: Bool) -> SuffixKind:
  Bool.pick(SuffixKind, String.eq(kw, "IN"), SufIn{inv, tail},
    Bool.pick(SuffixKind, String.eq(kw, "BETWEEN"), SufBetween{inv, tail},
      Bool.pick(SuffixKind, String.eq(kw, "LIKE"), SufLike{inv, False{}, tail},
        Bool.pick(SuffixKind, String.eq(kw, "ILIKE"), SufLike{inv, True{}, tail}, SufNone{}))))

def classify_not_kw(tail: L.Tokens) -> SuffixKind:
  match tail:
    case L.Keyword{kw} <> rest: classify_negatable(kw, rest, True{})
    case _: SufNone{}

def classify_kw_suffix(+kw: String, +tail: L.Tokens) -> SuffixKind:
  Bool.pick(SuffixKind, String.eq(kw, "IS"), classify_is(tail),
    Bool.pick(SuffixKind, String.eq(kw, "NOT"), classify_not_kw(tail), classify_negatable(kw, tail, False{})))

def classify_lt(tail: L.Tokens) -> SuffixKind:
  match tail:
    case L.Symbol{61} <> r: SufCmp{AtMost{}, r}
    case L.Symbol{62} <> r: SufCmp{Unequal{}, r}
    case r: SufCmp{Less{}, r}

def classify_gt(tail: L.Tokens) -> SuffixKind:
  match tail:
    case L.Symbol{61} <> r: SufCmp{AtLeast{}, r}
    case r: SufCmp{Greater{}, r}

def classify_bang(tail: L.Tokens) -> SuffixKind:
  match tail:
    case L.Symbol{61} <> r: SufCmp{Unequal{}, r}
    case _: SufNone{}

def classify_sym_suffix(code: U32, tail: L.Tokens) -> SuffixKind:
  match code:
    case 61: SufCmp{Equal{}, tail}
    case 60: classify_lt(tail)
    case 62: classify_gt(tail)
    case 33: classify_bang(tail)
    case _: SufNone{}

def classify_suffix(tokens: L.Tokens) -> SuffixKind:
  match tokens:
    case L.Keyword{kw} <> tail: classify_kw_suffix(kw, tail)
    case L.Symbol{code} <> tail: classify_sym_suffix(code, tail)
    case _: SufNone{}

type CaseTokKind is Data:
  CTWhen{tail: L.Tokens}
  CTElse{tail: L.Tokens}
  CTEnd{tail: L.Tokens}
  CTOther{}

def classify_case_tok(tokens: L.Tokens) -> CaseTokKind:
  match tokens:
    case L.Keyword{+kw} <> +tail:
      Bool.pick(CaseTokKind, String.eq(kw, "WHEN"), CTWhen{tail},
        Bool.pick(CaseTokKind, String.eq(kw, "ELSE"), CTElse{tail},
          Bool.pick(CaseTokKind, String.eq(kw, "END"), CTEnd{tail}, CTOther{})))
    case _: CTOther{}

def handle_suffix(sk: SuffixKind, lhs: Expr, orig: L.Tokens,
    on_in: Bool -> L.Tokens -> L.Checked(ParseVal),
    on_between: Bool -> L.Tokens -> L.Checked(ParseVal),
    on_like: Bool -> Bool -> L.Tokens -> L.Checked(ParseVal),
    on_cmp: Comparison -> L.Tokens -> L.Checked(ParseVal)) -> L.Checked(ParseVal):
  match sk:
    case SufNone{}: check_pred_bare_expr(lhs, orig)
    case SufIsNull{inv, rest}: Done{PVPred{IsNull{lhs, inv}, rest}}
    case SufIsBad{}: L.error(ParseVal, "expected IS NULL or IS NOT NULL")
    case SufIn{inv, rest}: on_in(inv)(rest)
    case SufBetween{inv, rest}: on_between(inv)(rest)
    case SufLike{inv, ci, rest}: on_like(inv)(ci)(rest)
    case SufCmp{op, rest}: on_cmp(op)(rest)

def handle_case_tok(ck: CaseTokKind, br_acc: List<&2, CaseBranch>,
    on_when: L.Tokens -> L.Checked(ParseVal),
    on_else: L.Tokens -> L.Checked(ParseVal)) -> L.Checked(ParseVal):
  match ck:
    case CTWhen{tail}: on_when(tail)
    case CTElse{tail}: on_else(tail)
    case CTEnd{tail}: Done{PVBranches{br_acc, None{}, tail}}
    case CTOther{}: L.error(ParseVal, "expected WHEN, ELSE, or END in CASE expression")

def dispatch_atom_kw(is_exists: Bool, tail: L.Tokens, orig: L.Tokens, on_expr: L.Tokens -> L.Checked(ParseVal)) -> L.Checked(ParseVal):
  match is_exists:
    case False{}: on_expr(orig)
    case True{}:
      match tail:
        case L.Symbol{40} <> rest:
          do L.Checked<ParseVal>:
            +tp : TokPair <- take_parens(rest)
            _ : Unit <- expect(Unit, is_subquery_tokens(tp_inner(tp)), Unit{}, "EXISTS requires a SELECT subquery")
            return PVPred{ExistsSubquery{tp_inner(tp), False{}}, tp_rest(tp)}
        case _: L.error(ParseVal, "expected '(' after EXISTS")

def dispatch_expr_kw(is_case: Bool, kw: String, tail: L.Tokens, on_case: L.Tokens -> L.Checked(ParseVal)) -> L.Checked(ParseVal):
  match is_case:
    case True{}: on_case(tail)
    case False{}: parse_kw_expr(kw, tail)

type ParseMode is Data:
  PMOr{}
  PMOrTail{}
  PMAnd{}
  PMAndTail{}
  PMNot{}
  PMAtom{}
  PMExpr{}
  PMCaseSearched{}
  PMCaseSimple{}
  PMInList{}
  PMSuffix{}
  PMLikeTail{}
  PMBetweenTail{}
  PMInTail{}

def is_open_paren(code: U32) -> Bool:
  U32.is_eq(code, 40)

def is_case_delim_tok(tokens: L.Tokens) -> Bool:
  match tokens:
    case L.Keyword{+kw} <> _: String.eq(kw, "WHEN") || String.eq(kw, "ELSE") || String.eq(kw, "END")
    case _: False{}

def case_expr_or_pred(res: L.Checked(ParseVal), check_end_only: Bool, fallback: Unit -> L.Checked(ParseVal)) -> L.Checked(ParseVal):
  match res:
    case Done{PVExpr{e, +rest}}:
      ok = Bool.pick(Bool, check_end_only, is_kw(rest, "END"), is_case_delim_tok(rest))
      pick_branch(ok, _ => Done{PVExpr{e, rest}}, fallback)
    case _: fallback(Unit{})

def wrap_pred_expr(v: ParseVal) -> L.Checked(ParseVal):
  match v:
    case PVPred{p, rest}: Done{PVExpr{PredExpr{p}, rest}}
    case _: L.error(ParseVal, "expected expression in CASE branch")

def dispatch_expr_sym(+code: U32, +tail: L.Tokens, on_paren: L.Tokens -> L.Checked(ParseVal)) -> L.Checked(ParseVal):
  pick_branch(U32.is_eq(code, 40),
    _ => on_paren(tail),
    _ => pick_branch(U32.is_eq(code, 45),
      _ => parse_signed_num(True{}, tail),
      _ => pick_branch(U32.is_eq(code, 43),
        _ => parse_signed_num(False{}, tail),
        _ => L.error(ParseVal, "expected SQL expression"))))

def parse_node(fuel: Nat, mode: ParseMode, +tokens: L.Tokens, +lhs: Expr, +pred_acc: Pred, +br_acc: List<&2, CaseBranch>, +exp_acc: List<&2, Expr>, +flag_a: Bool, +flag_b: Bool) -> L.Checked(ParseVal):
  match fuel:
    case 0n: L.error(ParseVal, "SQL expression exceeds nesting depth limit")
    case Succ{+f}:
      match mode:
        case PMOr{}:
          do L.Checked<ParseVal>:
            +v : ParseVal <- parse_node(f, PMAnd{}, tokens, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
            p : Pred <- pv_pred(v)
            parse_node(f, PMOrTail{}, pv_rest(v), lhs, p, Nil{}, Nil{}, False{}, False{})
        case PMOrTail{}:
          match tokens:
            case L.Keyword{+kw} <> +tail:
              pick_branch(String.eq(kw, "OR"),
                _ => do L.Checked<ParseVal>:
                  +v : ParseVal <- parse_node(f, PMAnd{}, tail, lhs, Always{True{}}, Nil{}, Nil{}, False{}, False{})
                  q : Pred <- pv_pred(v)
                  parse_node(f, PMOrTail{}, pv_rest(v), lhs, EitherTrue{pred_acc, q}, Nil{}, Nil{}, False{}, False{}),
                _ => Done{PVPred{pred_acc, L.Keyword{kw} <> tail}})
            case rest: Done{PVPred{pred_acc, rest}}
        case PMAnd{}:
          do L.Checked<ParseVal>:
            +v : ParseVal <- parse_node(f, PMNot{}, tokens, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
            p : Pred <- pv_pred(v)
            parse_node(f, PMAndTail{}, pv_rest(v), lhs, p, Nil{}, Nil{}, False{}, False{})
        case PMAndTail{}:
          match tokens:
            case L.Keyword{+kw} <> +tail:
              pick_branch(String.eq(kw, "AND"),
                _ => do L.Checked<ParseVal>:
                  +v : ParseVal <- parse_node(f, PMNot{}, tail, lhs, Always{True{}}, Nil{}, Nil{}, False{}, False{})
                  q : Pred <- pv_pred(v)
                  parse_node(f, PMAndTail{}, pv_rest(v), lhs, Both{pred_acc, q}, Nil{}, Nil{}, False{}, False{}),
                _ => Done{PVPred{pred_acc, L.Keyword{kw} <> tail}})
            case rest: Done{PVPred{pred_acc, rest}}
        case PMNot{}:
          match tokens:
            case L.Keyword{+kw} <> +tail:
              pick_branch(String.eq(kw, "NOT"),
                _ => do L.Checked<ParseVal>:
                  +v : ParseVal <- parse_node(f, PMNot{}, tail, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                  p : Pred <- pv_pred(v)
                  return PVPred{NotPred{p}, pv_rest(v)},
                _ => parse_node(f, PMAtom{}, L.Keyword{kw} <> tail, lhs, pred_acc, Nil{}, Nil{}, False{}, False{}))
            case ts: parse_node(f, PMAtom{}, ts, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
        case PMAtom{}:
          match tokens:
            case L.Keyword{+kw} <> +tail:
              dispatch_atom_kw(String.eq(kw, "EXISTS"), tail, L.Keyword{kw} <> tail,
                orig => do L.Checked<ParseVal>:
                  +ev : ParseVal <- parse_node(f, PMExpr{}, orig, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                  e : Expr <- pv_expr(ev)
                  parse_node(f, PMSuffix{}, pv_rest(ev), e, pred_acc, Nil{}, Nil{}, False{}, False{}))
            case L.Symbol{+code} <> +tail:
              pick_branch(is_open_paren(code),
                _ => do L.Checked<ParseVal>:
                  +tp : TokPair <- take_parens(tail)
                  pick_branch(is_subquery_tokens(tp_inner(tp)) || starts_pred_suffix(tp_rest(tp)),
                    _ => do L.Checked<ParseVal>:
                      +ev : ParseVal <- parse_node(f, PMExpr{}, L.Symbol{40} <> tail, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                      e : Expr <- pv_expr(ev)
                      parse_node(f, PMSuffix{}, pv_rest(ev), e, pred_acc, Nil{}, Nil{}, False{}, False{}),
                    _ => do L.Checked<ParseVal>:
                      pv : ParseVal <- parse_node(f, PMOr{}, tp_inner(tp), lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                      p : Pred <- pv_expect_pred_eof(pv)
                      return PVPred{p, tp_rest(tp)}),
                _ => do L.Checked<ParseVal>:
                  +ev : ParseVal <- parse_node(f, PMExpr{}, L.Symbol{code} <> tail, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                  e : Expr <- pv_expr(ev)
                  parse_node(f, PMSuffix{}, pv_rest(ev), e, pred_acc, Nil{}, Nil{}, False{}, False{}))
            case ts:
              do L.Checked<ParseVal>:
                +ev : ParseVal <- parse_node(f, PMExpr{}, ts, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                e : Expr <- pv_expr(ev)
                parse_node(f, PMSuffix{}, pv_rest(ev), e, pred_acc, Nil{}, Nil{}, False{}, False{})
        case PMSuffix{}:
          handle_suffix(classify_suffix(tokens), lhs, tokens,
            inv => rest => parse_node(f, PMInTail{}, rest, lhs, pred_acc, Nil{}, Nil{}, inv, False{}),
            inv => rest => parse_node(f, PMBetweenTail{}, rest, lhs, pred_acc, Nil{}, Nil{}, inv, False{}),
            inv => ci => rest => parse_node(f, PMLikeTail{}, rest, lhs, pred_acc, Nil{}, Nil{}, inv, ci),
            op => rest => do L.Checked<ParseVal>:
              +rv : ParseVal <- parse_node(f, PMExpr{}, rest, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
              rhs : Expr <- pv_expr(rv)
              return PVPred{CmpExpr{lhs, op, rhs}, pv_rest(rv)})
        case PMLikeTail{}:
          do L.Checked<ParseVal>:
            +pv : ParseVal <- parse_node(f, PMExpr{}, tokens, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
            +pat : Expr <- pv_expr(pv)
            like_escape_check(pv_rest(pv), lhs, pat, flag_b, flag_a,
              etail => do L.Checked<ParseVal>:
                +ev : ParseVal <- parse_node(f, PMExpr{}, etail, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                esc : Expr <- pv_expr(ev)
                return PVPred{LikePred{lhs, pat, Some{esc}, flag_b, flag_a}, pv_rest(ev)})
        case PMBetweenTail{}:
          do L.Checked<ParseVal>:
            +lv : ParseVal <- parse_node(f, PMExpr{}, tokens, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
            low : Expr <- pv_expr(lv)
            after_and : L.Tokens <- expect_keyword("AND", pv_rest(lv), "expected AND in BETWEEN predicate")
            +hv : ParseVal <- parse_node(f, PMExpr{}, after_and, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
            high : Expr <- pv_expr(hv)
            return PVPred{BetweenPred{lhs, low, high, flag_a}, pv_rest(hv)}
        case PMInTail{}:
          match tokens:
            case L.Symbol{code} <> tail:
              pick_branch(is_open_paren(code),
                _ => do L.Checked<ParseVal>:
                  +tp : TokPair <- take_parens(tail)
                  pick_branch(is_subquery_tokens(tp_inner(tp)),
                    _ => Done{PVPred{InSubquery{lhs, tp_inner(tp), flag_a}, tp_rest(tp)}},
                    _ => do L.Checked<ParseVal>:
                      ev : ParseVal <- parse_node(f, PMInList{}, tp_inner(tp), lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                      +es : List<&2, Expr> <- unwrap_exprs(ev)
                      _ : Unit <- check_nonempty_exprs(es)
                      return PVPred{InList{lhs, es, flag_a}, tp_rest(tp)}),
                _ => L.error(ParseVal, "expected '(' after IN"))
            case _: L.error(ParseVal, "expected '(' after IN")
        case PMInList{}:
          match tokens:
            case Nil{}: Done{PVExprs{List.reverse(&2, Expr, exp_acc), Nil{}}}
            case ts:
              do L.Checked<ParseVal>:
                +ev : ParseVal <- parse_node(f, PMExpr{}, ts, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                e : Expr <- pv_expr(ev)
                in_list_next(pv_rest(ev), e, exp_acc, more => acc2 => parse_node(f, PMInList{}, more, lhs, pred_acc, Nil{}, acc2, False{}, False{}))
        case PMExpr{}:
          match tokens:
            case L.Keyword{+kw} <> +tail:
              dispatch_expr_kw(String.eq(kw, "CASE"), kw, tail,
                +ctail => pick_branch(is_kw(ctail, "WHEN"),
                  _ => do L.Checked<ParseVal>:
                    +bv : ParseVal <- parse_node(f, PMCaseSearched{}, ctail, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                    bs : List<&2, CaseBranch> <- unwrap_branches(bv)
                    build_case_searched(bs, unwrap_fallback(bv), pv_rest(bv)),
                  _ => do L.Checked<ParseVal>:
                    +sv : ParseVal <- parse_node(f, PMExpr{}, ctail, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                    subj : Expr <- pv_expr(sv)
                    +bv : ParseVal <- parse_node(f, PMCaseSimple{}, pv_rest(sv), lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                    bs : List<&2, CaseBranch> <- unwrap_branches(bv)
                    build_case_simple(subj, bs, unwrap_fallback(bv), pv_rest(bv))))
            case L.Symbol{code} <> tail:
              dispatch_expr_sym(code, tail,
                ptail => do L.Checked<ParseVal>:
                  +tp : TokPair <- take_parens(ptail)
                  pick_branch(is_subquery_tokens(tp_inner(tp)),
                    _ => parse_cast_suffix(tp_rest(tp), SubqueryScalar{tp_inner(tp)}),
                    _ => do L.Checked<ParseVal>:
                      iv : ParseVal <- parse_node(f, PMExpr{}, tp_inner(tp), lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                      e : Expr <- pv_expect_expr_eof(iv)
                      parse_cast_suffix(tp_rest(tp), e)))
            case L.Number{w} <> tail: parse_cast_suffix(tail, RawNum{w, False{}})
            case L.StringLiteral{+s} <> tail: parse_cast_suffix(tail, Constant{Lit{T.Utf8{s}, "VARCHAR", s}})
            case L.Name{name} <> tail: parse_name_expr(name, tail)
            case _: L.error(ParseVal, "expected SQL expression")
        case PMCaseSearched{}:
          handle_case_tok(classify_case_tok(tokens), br_acc,
            tail => do L.Checked<ParseVal>:
              +cv : ParseVal <- parse_node(f, PMOr{}, tail, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
              cond : Pred <- pv_pred(cv)
              +after_then : L.Tokens <- expect_keyword("THEN", pv_rest(cv), "expected THEN in CASE expression")
              +rv : ParseVal <- case_expr_or_pred(
                parse_node(f, PMExpr{}, after_then, lhs, pred_acc, Nil{}, Nil{}, False{}, False{}),
                False{},
                _ => do L.Checked<ParseVal>:
                  pv : ParseVal <- parse_node(f, PMOr{}, after_then, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                  wrap_pred_expr(pv))
              res : Expr <- pv_expr(rv)
              parse_node(f, PMCaseSearched{}, pv_rest(rv), lhs, pred_acc, WhenPred{cond, res} <> br_acc, Nil{}, False{}, False{}),
            +tail => do L.Checked<ParseVal>:
              +ev : ParseVal <- case_expr_or_pred(
                parse_node(f, PMExpr{}, tail, lhs, pred_acc, Nil{}, Nil{}, False{}, False{}),
                True{},
                _ => do L.Checked<ParseVal>:
                  pv : ParseVal <- parse_node(f, PMOr{}, tail, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                  wrap_pred_expr(pv))
              fb : Expr <- pv_expr(ev)
              after_end : L.Tokens <- expect_keyword("END", pv_rest(ev), "expected END after ELSE in CASE")
              return PVBranches{br_acc, Some{fb}, after_end})
        case PMCaseSimple{}:
          handle_case_tok(classify_case_tok(tokens), br_acc,
            tail => do L.Checked<ParseVal>:
              +wv : ParseVal <- parse_node(f, PMExpr{}, tail, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
              val : Expr <- pv_expr(wv)
              +after_then : L.Tokens <- expect_keyword("THEN", pv_rest(wv), "expected THEN in CASE expression")
              +rv : ParseVal <- case_expr_or_pred(
                parse_node(f, PMExpr{}, after_then, lhs, pred_acc, Nil{}, Nil{}, False{}, False{}),
                False{},
                _ => do L.Checked<ParseVal>:
                  pv : ParseVal <- parse_node(f, PMOr{}, after_then, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                  wrap_pred_expr(pv))
              res : Expr <- pv_expr(rv)
              parse_node(f, PMCaseSimple{}, pv_rest(rv), lhs, pred_acc, WhenVal{val, res} <> br_acc, Nil{}, False{}, False{}),
            +tail => do L.Checked<ParseVal>:
              +ev : ParseVal <- case_expr_or_pred(
                parse_node(f, PMExpr{}, tail, lhs, pred_acc, Nil{}, Nil{}, False{}, False{}),
                True{},
                _ => do L.Checked<ParseVal>:
                  pv : ParseVal <- parse_node(f, PMOr{}, tail, lhs, pred_acc, Nil{}, Nil{}, False{}, False{})
                  wrap_pred_expr(pv))
              fb : Expr <- pv_expr(ev)
              after_end : L.Tokens <- expect_keyword("END", pv_rest(ev), "expected END after ELSE in CASE")
              return PVBranches{br_acc, Some{fb}, after_end})

def dummy_expr() -> Expr:
  Constant{Lit{T.Null{}, "NULL", "NULL"}}

def parse_expr_full(+tokens: L.Tokens) -> L.Checked(Expr):
  +fuel : Nat = Nat.add(64n, List.length(&2, L.Token, tokens))
  do L.Checked<Expr>:
    v : ParseVal <- parse_node(fuel, PMExpr{}, tokens, dummy_expr(), Always{True{}}, Nil{}, Nil{}, False{}, False{})
    pv_expect_expr_eof(v)

def parse_pred_full(+tokens: L.Tokens) -> L.Checked(Pred):
  +fuel : Nat = Nat.add(64n, List.length(&2, L.Token, tokens))
  do L.Checked<Pred>:
    v : ParseVal <- parse_node(fuel, PMOr{}, tokens, dummy_expr(), Always{True{}}, Nil{}, Nil{}, False{}, False{})
    pv_expect_pred_eof(v)

def parse_pred_prefix(+tokens: L.Tokens) -> L.Checked(ParseVal):
  +fuel : Nat = Nat.add(64n, List.length(&2, L.Token, tokens))
  parse_node(fuel, PMOr{}, tokens, dummy_expr(), Always{True{}}, Nil{}, Nil{}, False{}, False{})

# --- Legacy & Catalog Compatibility Helpers ---

def expression(tokens: L.Tokens) -> L.Checked(Expr):
  parse_expr_full(tokens)

def cast_signed(tail: L.Tokens, negative: Bool, kind: String, orig: L.Tokens) -> L.Checked(Expr):
  match tail:
    case L.Number{w} <> Nil{}: cast_number(w, negative, kind)
    case _: expression(orig)

def cast_expr(+tokens: L.Tokens, kind: String) -> L.Checked(Expr):
  match tokens:
    case L.Number{w} <> Nil{}: cast_number(w, False{}, kind)
    case L.Symbol{45} <> rest: cast_signed(rest, True{}, kind, tokens)
    case L.Symbol{43} <> rest: cast_signed(rest, False{}, kind, tokens)
    case ts: expression(ts)

def typed_branch(special: Bool, tokens: L.Tokens, kind: String) -> L.Checked(Expr):
  match special:
    case True{}: cast_expr(tokens, kind)
    case False{}: expression(tokens)

def typed_expr(cast_opt: Maybe<&2, String>, tokens: L.Tokens) -> L.Checked(Expr):
  match cast_opt:
    case None{}: expression(tokens)
    case Some{+kind}: typed_branch(target_numeric_kind(kind), tokens, kind)

def typed_literal_split(s: Split) -> L.Checked(Literal):
  BeforeAfter{body, has_cast, cast_tokens} = s
  match has_cast:
    case False{}: literal(body)
    case True{}:
      do L.Checked<Literal>:
        +target : String <- cast_type_name(cast_tokens)
        e : Expr <- typed_expr(Some{target}, body)
        lit : Literal <- literal_from_expr(e)
        cast_literal_checked(lit, target)

def typed_literal(tokens: L.Tokens) -> L.Checked(Literal):
  typed_literal_split(split(tokens, L.Symbol{58}))

def alias_tail(rest: L.Tokens) -> L.Checked(Maybe<&2, String>):
  match rest:
    case Con{L.Name{name}, Nil{}}: Done{Some{name}}
    case _: L.error(Maybe<&2, String>, "expected an identifier after AS")

def alias_none(rest: L.Tokens) -> L.Checked(Maybe<&2, String>):
  match rest:
    case Nil{}: Done{None{}}
    case _: L.error(Maybe<&2, String>, "expected an identifier after AS")

def alias(found: Bool, rest: L.Tokens) -> L.Checked(Maybe<&2, String>):
  match found:
    case True{}: alias_tail(rest)
    case False{}: alias_none(rest)

def item_alias(s: Split) -> L.Checked(Item):
  BeforeAfter{body, has_alias, alias_tokens} = s
  do L.Checked<Item>:
    e : Expr <- parse_expr_full(body)
    a : Maybe<&2, String> <- alias(has_alias, alias_tokens)
    return Item{e, a, None{}}

def item(tokens: L.Tokens) -> L.Checked(Item):
  item_alias(split(tokens, L.Keyword{"AS"}))

def select_item(tokens: L.Tokens) -> L.Checked(SelectItem):
  match tokens:
    case L.Symbol{42} <> Nil{}: Done{SelectStar{}}
    case L.Name{t} <> L.Symbol{46} <> L.Symbol{42} <> Nil{}: Done{SelectTableStar{t}}
    case ts:
      do L.Checked<SelectItem>:
        it : Item <- item(ts)
        return SelectProj{it}

# Split top-level comma-separated items (depth-aware for parens and CASE..END).
def segments_go(tokens: L.Tokens, +current: L.Tokens, +acc: List<&2, L.Tokens>, +pd: U32, +cd: U32) -> List<&2, L.Tokens>:
  match tokens:
    case Nil{}: List.reverse(&2, L.Tokens, List.reverse(&2, L.Token, current) <> acc)
    case L.Symbol{44} <> tail:
      +top = U32.is_zero(pd) && U32.is_zero(cd)
      next_cur : L.Tokens = Bool.pick(L.Tokens, top, Nil{}, L.Symbol{44} <> current)
      next_acc : List<&2, L.Tokens> = Bool.pick(List<&2, L.Tokens>, top, List.reverse(&2, L.Token, current) <> acc, acc)
      segments_go(tail, next_cur, next_acc, pd, cd)
    case +t <> tail: segments_go(tail, t <> current, acc, next_pdepth(t, pd), next_cdepth(t, cd))

def segments(tokens: L.Tokens, current: L.Tokens, acc: List<&2, L.Tokens>) -> List<&2, L.Tokens>:
  segments_go(tokens, current, acc, 0, 0)

def items(parts: List<&2, L.Tokens>) -> L.Checked(List<&2, Item>):
  match parts:
    case Nil{}: Done{Nil{}}
    case h <> t:
      do L.Checked<List<&2, Item>>:
        first : Item <- item(h)
        rest : List<&2, Item> <- items(t)
        return first <> rest

def select_items(parts: List<&2, L.Tokens>) -> L.Checked(List<&2, SelectItem>):
  match parts:
    case Nil{}: Done{Nil{}}
    case h <> t:
      do L.Checked<List<&2, SelectItem>>:
        first : SelectItem <- select_item(h)
        rest : List<&2, SelectItem> <- select_items(t)
        return first <> rest
