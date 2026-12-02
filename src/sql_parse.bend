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

@unsafe def split_step(found: Bool, h: L.Token, tail: L.Tokens, key: L.Token, acc: L.Tokens) -> Split:
  match found:
    case True{}: BeforeAfter{List.reverse(&2, L.Token, acc), True{}, tail}
    case False{}: split_go(tail, key, h <> acc)

@unsafe def split_go(tokens: L.Tokens, +key: L.Token, acc: L.Tokens) -> Split:
  match tokens:
    case Nil{}: BeforeAfter{List.reverse(&2, L.Token, acc), False{}, Nil{}}
    case +h <> t: split_step(delimiter(h, key), h, t, key, acc)

def split(tokens: L.Tokens, key: L.Token) -> Split:
  split_go(tokens, key, Nil{})

def expect(-A: Type, ok: Bool, value: A, error: String) -> L.Checked(A):
  match ok:
    case True{}: Done{value}
    case False{}: L.error(A, error)

# A typed SQL literal, including its display name when projected without an AS.
type Literal is Data:
  Lit{cell: T.Cell, kind: String, label: String}

def integer_type(+hi: U32, +lo: U32) -> String:
  fits = (U32.is_zero(hi) && U32.is_lt(lo, 2147483648)) || (U32.is_eq(hi, 4294967295) && U32.is_ge(lo, 2147483648))
  Bool.pick(String, fits, "INTEGER", "BIGINT")

type Words is Data:
  Words{hi: U32, lo: U32}

@unsafe def decimal_step(valid: Bool, rest: String, hi: U32, lo: U32) -> L.Checked(Words):
  match valid:
    case True{}: decimal(rest, hi, lo)
    case False{}: L.error(Words, "invalid or overflowing integer literal")

@unsafe def decimal(digits: String, +hi: U32, +lo: U32) -> L.Checked(Words):
  match digits:
    case SNil{}: Done{Words{hi, lo}}
    case SCon{Chr{+d}, rest}:
      # Split the low word so multiplying it by ten retains the carry.
      +low = U32.add(U32.mul(U32.and(lo, 65535), 10), U32.sub(d, 48))
      +mid = U32.add(U32.mul(U32.shrn(lo, 16n), 10), U32.shrn(low, 16n))
      +carry = U32.shrn(mid, 16n)
      valid = Char.is_digit(Chr{d}) && U32.is_le(hi, U32.div(U32.sub(4294967295, carry), 10))
      decimal_step(valid, rest, U32.add(U32.mul(hi, 10), carry), U32.or(U32.shln(mid, 16n), U32.and(low, 65535)))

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

def unsigned_value(words: Words, +kind: String, label: String) -> L.Checked(Literal):
  Words{+hi, +lo} = words
  fits = String.eq(kind, "UBIGINT") || (U32.is_zero(hi) && U32.is_le(lo, unsigned_limit(kind)))
  expect(Literal, fits, Lit{T.Unsigned{hi, lo}, kind, label}, "unsigned literal exceeds its target type")

def real_literal(+whole: String, +fraction: String, +negative: Bool, +kind: String) -> L.Checked(Literal):
  do L.Checked<Literal>:
    c : T.Cell <- Real.parse(whole, fraction, negative, kind)
    return Lit{c, kind, Bool.pick(String, negative, "-", "") ++ whole ++ "." ++ fraction}

def bad_literal() -> L.Checked(Literal):
  L.error(Literal, "expected an integer, string, boolean, or NULL literal")

def number_literal(whole: String, tail: L.Tokens, negative: Bool) -> L.Checked(Literal):
  match tail:
    case Nil{}: integer(whole, negative)
    case L.Symbol{46} <> L.Number{f} <> Nil{}: real_literal(whole, f, negative, "DOUBLE")
    case _: bad_literal()

def neg_literal(tail: L.Tokens) -> L.Checked(Literal):
  match tail:
    case L.Number{w} <> rest: number_literal(w, rest, True{})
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
    case L.Number{w} <> tail: number_literal(w, tail, False{})
    case L.Symbol{45} <> tail: neg_literal(tail)
    case L.StringLiteral{+s} <> Nil{}: Done{Lit{T.Utf8{s}, "VARCHAR", s}}
    case L.Keyword{+kw} <> Nil{}: keyword_literal(String.eq(kw, "TRUE"), kw)
    case _: bad_literal()

type Expr is Data:
  Field{name: String}
  Constant{literal: Literal}
  RowCount{}
  ColumnCount{name: String}
  ColumnSum{name: String}

type Item is Data:
  Item{expression: Expr, alias: Maybe<&2, String>, cast: Maybe<&2, String>}

def aggregate_sum(is_sum: Bool, name: String) -> L.Checked(Expr):
  match is_sum:
    case True{}: Done{ColumnSum{name}}
    case False{}: L.error(Expr, "expected COUNT(column) or SUM(column)")

def aggregate_count(is_count: Bool, func: String, name: String) -> L.Checked(Expr):
  match is_count:
    case True{}: Done{ColumnCount{name}}
    case False{}: aggregate_sum(String.eq(func, "SUM"), name)

def aggregate_fn(+func: String, name: String) -> L.Checked(Expr):
  aggregate_count(String.eq(func, "COUNT"), func, name)

def call_arg(func: String, args: L.Tokens) -> L.Checked(Expr):
  match args:
    case L.Symbol{42} <> L.Symbol{41} <> Nil{}:
      expect(Expr, String.eq(String.to_upper(func), "COUNT"), RowCount{}, "expected COUNT(*)")
    case L.Name{name} <> L.Symbol{41} <> Nil{}: aggregate_fn(String.to_upper(func), name)
    case _: L.error(Expr, "expected an integer, string, boolean, or NULL literal")

def name_expr(name: String, tail: L.Tokens) -> L.Checked(Expr):
  match tail:
    case Nil{}: Done{Field{name}}
    case L.Symbol{40} <> args: call_arg(name, args)
    case _: L.error(Expr, "expected an integer, string, boolean, or NULL literal")

def expression(tokens: L.Tokens) -> L.Checked(Expr):
  match tokens:
    case L.Name{name} <> tail: name_expr(name, tail)
    case ts:
      do L.Checked<Expr>:
        lit : Literal <- literal(ts)
        return Constant{lit}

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

# INT and INTEGER name the same SQL type.
def canonical_type(+kind: String) -> String:
  Bool.pick(String, String.eq(kind, "INT"), "INTEGER", kind)

def cast_tail(rest: L.Tokens) -> L.Checked(Maybe<&2, String>):
  match rest:
    case Con{L.Symbol{58}, Con{L.Name{name}, Nil{}}}: Done{Some{canonical_type(String.to_upper(name))}}
    case _: L.error(Maybe<&2, String>, "expected ::TYPE")

def cast_none(rest: L.Tokens) -> L.Checked(Maybe<&2, String>):
  match rest:
    case Nil{}: Done{None{}}
    case _: L.error(Maybe<&2, String>, "expected ::TYPE")

def cast(found: Bool, rest: L.Tokens) -> L.Checked(Maybe<&2, String>):
  match found:
    case True{}: cast_tail(rest)
    case False{}: cast_none(rest)

def numeric_expr(+kind: String, +whole: String, +negative: Bool, unsigned: Bool) -> L.Checked(Expr):
  match unsigned:
    case True{}:
      do L.Checked<Expr>:
        _ : Unit <- expect(Unit, Bool.not(negative), Unit{}, "unsigned integer cannot be negative")
        w : Words <- decimal(whole, 0, 0)
        value : Literal <- unsigned_value(w, kind, whole)
        return Constant{value}
    case False{}:
      do L.Checked<Expr>:
        value : Literal <- real_literal(whole, "0", negative, kind)
        return Constant{value}

def cast_number(whole: String, tail: L.Tokens, negative: Bool, +kind: String, orig: L.Tokens) -> L.Checked(Expr):
  match tail:
    case Nil{}: numeric_expr(kind, whole, negative, unsigned_kind(kind))
    case L.Symbol{46} <> L.Number{f} <> Nil{}:
      do L.Checked<Expr>:
        v : Literal <- real_literal(whole, f, negative, kind)
        return Constant{v}
    case _: expression(orig)

def cast_neg(tail: L.Tokens, kind: String, orig: L.Tokens) -> L.Checked(Expr):
  match tail:
    case L.Number{w} <> rest: cast_number(w, rest, True{}, kind, orig)
    case _: expression(orig)

def cast_expr(+tokens: L.Tokens, kind: String) -> L.Checked(Expr):
  match tokens:
    case L.Number{w} <> rest: cast_number(w, rest, False{}, kind, tokens)
    case L.Symbol{45} <> rest: cast_neg(rest, kind, tokens)
    case ts: expression(ts)

def typed_branch(special: Bool, tokens: L.Tokens, kind: String) -> L.Checked(Expr):
  match special:
    case True{}: cast_expr(tokens, kind)
    case False{}: expression(tokens)

def typed_expr(cast: Maybe<&2, String>, tokens: L.Tokens) -> L.Checked(Expr):
  match cast:
    case None{}: expression(tokens)
    case Some{+kind}:
      numeric = unsigned_kind(kind) || String.eq(kind, "FLOAT") || String.eq(kind, "DOUBLE")
      typed_branch(numeric, tokens, kind)

def item_cast(s: Split, has_alias: Bool, alias_tokens: L.Tokens) -> L.Checked(Item):
  BeforeAfter{expr, has_cast, cast_tokens} = s
  do L.Checked<Item>:
    +c : Maybe<&2, String> <- cast(has_cast, cast_tokens)
    e : Expr <- typed_expr(c, expr)
    a : Maybe<&2, String> <- alias(has_alias, alias_tokens)
    return Item{e, a, c}

def item_alias(s: Split) -> L.Checked(Item):
  BeforeAfter{body, has_alias, alias_tokens} = s
  item_cast(split(body, L.Symbol{58}), has_alias, alias_tokens)

def item(tokens: L.Tokens) -> L.Checked(Item):
  item_alias(split(tokens, L.Keyword{"AS"}))

# Split comma-separated items. Empty segments are preserved for syntax errors.
def segments(tokens: L.Tokens, current: L.Tokens, acc: List<&2, L.Tokens>) -> List<&2, L.Tokens>:
  match tokens:
    case Nil{}: List.reverse(&2, L.Tokens, List.reverse(&2, L.Token, current) <> acc)
    case L.Symbol{44} <> tail: segments(tail, Nil{}, List.reverse(&2, L.Token, current) <> acc)
    case t <> tail: segments(tail, t <> current, acc)

def items(parts: List<&2, L.Tokens>) -> L.Checked(List<&2, Item>):
  match parts:
    case Nil{}: Done{Nil{}}
    case h <> t:
      do L.Checked<List<&2, Item>>:
        first : Item <- item(h)
        rest : List<&2, Item> <- items(t)
        return first <> rest
