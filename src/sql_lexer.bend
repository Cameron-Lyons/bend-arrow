import Base
import ./table.bend as T

type Token is Data:
  Name{text: String}
  Keyword{text: String}
  Number{text: String}
  StringLiteral{text: String}
  Symbol{code: U32}

def Tokens() -> Data:
  List<&2, Token>

def Checked(-A: Type) -> Type:
  Result<&1, &1, U32 & String, A>

def Checked.pure(-A: Type, value: A) -> Checked(A):
  Done{value}

def Checked.bind(-A: Type, -B: Type, r: Checked(A), f: A -> Checked(B)) -> Checked(B):
  match r:
    case Fail{err}: Fail{err}
    case Done{x}: f(x)

def error(-A: Type, message: String) -> Checked(A):
  Fail{(T.err_inval(), message)}

def keywords() -> List<&2, String>:
  ["CREATE", "INSERT", "INTO", "TABLE", "TEMP", "TEMPORARY", "BEGIN", "COMMIT",
   "ROLLBACK", "GROUP", "ORDER", "BY", "ASC", "DESC", "SELECT", "FROM",
   "WHERE", "AS", "VALUES", "IS", "NOT", "NULL", "OR", "AND",
   "TRUE", "FALSE", "JOIN", "INNER", "LEFT", "OUTER", "ON", "HAVING",
   "WITH", "IN", "EXISTS", "CASE", "WHEN", "THEN", "ELSE", "END",
   "LIKE", "ILIKE", "BETWEEN", "PRIMARY", "UNIQUE", "DEFAULT"]

def command_word(+word: String) -> Bool:
  String.eq(word, "DROP") || String.eq(word, "UPDATE") || String.eq(word, "DELETE") || String.eq(word, "VACUUM")

# Recognize command-specific words only where they introduce syntax. Quoted
# words and existing unquoted identifiers elsewhere keep their names.
def contextual(+word: String, acc: Tokens) -> Bool:
  match acc:
    case Nil{}: command_word(word)
    case Symbol{59} <> _: command_word(word)
    case Name{_} <> Keyword{"UPDATE"} <> _: String.eq(word, "SET")
    case Keyword{+last} <> Keyword{+previous} <> _:
      (String.eq(word, "IF") && String.eq(last, "TABLE") && String.eq(previous, "DROP")) || (String.eq(word, "EXISTS") && String.eq(last, "IF") && String.eq(previous, "TABLE"))
    case _: False{}

def keyword(+upper: String, original: String, +acc: Tokens) -> Tokens:
  reserved = List.contains(~String, ~String.eq, keywords, upper) || contextual(upper, acc)
  Bool.pick(Token, reserved, Keyword{upper}, Name{original}) <> acc

def flush(reversed: String, acc: Tokens) -> Tokens:
  match reversed:
    case SNil{}: acc
    case SCon{h, t}:
      +value = String.reverse(SCon{h, t})
      keyword(String.to_upper(value), value, acc)

type LexState is Data:
  Bare{word: String, acc: Tokens}
  PendingDash{acc: Tokens}
  PendingSlash{acc: Tokens}
  LineComment{acc: Tokens}
  BlockComment{acc: Tokens}
  BlockStar{acc: Tokens}
  NumInt{buf: String, acc: Tokens}
  NumDot{acc: Tokens}
  NumFrac{buf: String, acc: Tokens}
  NumExpSign{buf: String, acc: Tokens}
  NumExpDigit{buf: String, acc: Tokens}
  NumExp{buf: String, acc: Tokens}
  Quoted{quote: U32, text: String, acc: Tokens}
  AfterQuote{quote: U32, text: String, acc: Tokens}

def quoted_token(text: String, quote: U32) -> Token:
  match quote:
    case 39: StringLiteral{text}
    case _: Name{text}

def is_ident_char(+code: U32) -> Bool:
  Char.is_alpha(Chr{code}) || Char.is_digit(Chr{code}) || U32.is_eq(code, 95) || U32.is_ge(code, 128)

def is_exp_char(+code: U32) -> Bool:
  U32.is_eq(code, 101) || U32.is_eq(code, 69)

def bare_delim(+code: U32, out: Tokens) -> Checked(LexState):
  match code:
    case 45: Done{PendingDash{out}}
    case 47: Done{PendingSlash{out}}
    case 39: Done{Quoted{39, "", out}}
    case 34: Done{Quoted{34, "", out}}
    case c: Done{Bare{"", Symbol{c} <> out}}

def bare_empty_ident(ident: Bool, +code: U32, acc: Tokens) -> Checked(LexState):
  match ident:
    case True{}: Done{Bare{SCon{Chr{code}, ""}, acc}}
    case False{}: bare_delim(code, acc)

def bare_empty_dot(is_dot: Bool, +code: U32, acc: Tokens) -> Checked(LexState):
  match is_dot:
    case True{}: Done{NumDot{acc}}
    case False{}: bare_empty_ident(is_ident_char(code), code, acc)

def bare_empty_digit(is_digit: Bool, +code: U32, acc: Tokens) -> Checked(LexState):
  match is_digit:
    case True{}: Done{NumInt{SCon{Chr{code}, ""}, acc}}
    case False{}: bare_empty_dot(U32.is_eq(code, 46), code, acc)

def bare_word_char(ident: Bool, +code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match ident:
    case True{}: Done{Bare{SCon{Chr{code}, buf}, acc}}
    case False{}: bare_delim(code, flush(buf, acc))

def bare_nonspace(+code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match buf:
    case SNil{}: bare_empty_digit(Char.is_digit(Chr{code}), code, acc)
    case SCon{h, t}: bare_word_char(is_ident_char(code), code, SCon{h, t}, acc)

def bare_space(space: Bool, code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match space:
    case True{}: Done{Bare{"", flush(buf, acc)}}
    case False{}: bare_nonspace(code, buf, acc)

def bare(+code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  bare_space(Char.is_space(Chr{code}), code, buf, acc)

def pending_dash(+code: U32, acc: Tokens) -> Checked(LexState):
  match code:
    case 45: Done{LineComment{acc}}
    case c: bare(c, "", Symbol{45} <> acc)

def pending_slash(+code: U32, acc: Tokens) -> Checked(LexState):
  match code:
    case 42: Done{BlockComment{acc}}
    case c: bare(c, "", Symbol{47} <> acc)

def line_comment(code: U32, acc: Tokens) -> Checked(LexState):
  match code:
    case 10: Done{Bare{"", acc}}
    case 13: Done{Bare{"", acc}}
    case _: Done{LineComment{acc}}

def block_comment(code: U32, acc: Tokens) -> Checked(LexState):
  match code:
    case 42: Done{BlockStar{acc}}
    case _: Done{BlockComment{acc}}

def block_star(code: U32, acc: Tokens) -> Checked(LexState):
  match code:
    case 47: Done{Bare{"", acc}}
    case 42: Done{BlockStar{acc}}
    case _: Done{BlockComment{acc}}

def num_int_other(bad: Bool, +code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match bad:
    case True{}: error(LexState, "invalid numeric literal")
    case False{}: bare(code, "", Number{String.reverse(buf)} <> acc)

def num_int_exp(is_exp: Bool, +code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match is_exp:
    case True{}: Done{NumExpSign{SCon{Chr{code}, buf}, acc}}
    case False{}: num_int_other(is_ident_char(code), code, buf, acc)

def num_int_dot(is_dot: Bool, +code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match is_dot:
    case True{}: Done{NumFrac{SCon{Chr{46}, buf}, acc}}
    case False{}: num_int_exp(is_exp_char(code), code, buf, acc)

def num_int_digit(is_digit: Bool, +code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match is_digit:
    case True{}: Done{NumInt{SCon{Chr{code}, buf}, acc}}
    case False{}: num_int_dot(U32.is_eq(code, 46), code, buf, acc)

def num_dot_digit(is_digit: Bool, +code: U32, acc: Tokens) -> Checked(LexState):
  match is_digit:
    case True{}: Done{NumFrac{SCon{Chr{code}, SCon{Chr{46}, ""}}, acc}}
    case False{}: bare(code, "", Symbol{46} <> acc)

def num_frac_other(bad: Bool, +code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match bad:
    case True{}: error(LexState, "invalid numeric literal")
    case False{}: bare(code, "", Number{String.reverse(buf)} <> acc)

def num_frac_exp(is_exp: Bool, +code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match is_exp:
    case True{}: Done{NumExpSign{SCon{Chr{code}, buf}, acc}}
    case False{}: num_frac_other(U32.is_eq(code, 46) || is_ident_char(code), code, buf, acc)

def num_frac_digit(is_digit: Bool, +code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match is_digit:
    case True{}: Done{NumFrac{SCon{Chr{code}, buf}, acc}}
    case False{}: num_frac_exp(is_exp_char(code), code, buf, acc)

def num_exp_sign_digit(is_digit: Bool, +code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match is_digit:
    case True{}: Done{NumExp{SCon{Chr{code}, buf}, acc}}
    case False{}: error(LexState, "invalid numeric literal exponent")

def num_exp_sign(+code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match code:
    case 43: Done{NumExpDigit{SCon{Chr{43}, buf}, acc}}
    case 45: Done{NumExpDigit{SCon{Chr{45}, buf}, acc}}
    case +c: num_exp_sign_digit(Char.is_digit(Chr{c}), c, buf, acc)

def num_exp_digit(is_digit: Bool, +code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match is_digit:
    case True{}: Done{NumExp{SCon{Chr{code}, buf}, acc}}
    case False{}: error(LexState, "invalid numeric literal exponent")

def num_exp_other(bad: Bool, +code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match bad:
    case True{}: error(LexState, "invalid numeric literal")
    case False{}: bare(code, "", Number{String.reverse(buf)} <> acc)

def num_exp_step(is_digit: Bool, +code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match is_digit:
    case True{}: Done{NumExp{SCon{Chr{code}, buf}, acc}}
    case False{}: num_exp_other(U32.is_eq(code, 46) || is_ident_char(code), code, buf, acc)

def quoted_step(closing: Bool, q: U32, code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match closing:
    case True{}: Done{AfterQuote{q, buf, acc}}
    case False{}: Done{Quoted{q, SCon{Chr{code}, buf}, acc}}

def after_quote_step(doubled: Bool, +q: U32, code: U32, buf: String, acc: Tokens) -> Checked(LexState):
  match doubled:
    case True{}: Done{Quoted{q, SCon{Chr{q}, buf}, acc}}
    case False{}: bare(code, "", quoted_token(String.reverse(buf), q) <> acc)

# A doubled quote represents one quote inside an identifier or string.
def advance(state: LexState, +code: U32) -> Checked(LexState):
  match state:
    case Bare{buf, acc}: bare(code, buf, acc)
    case PendingDash{acc}: pending_dash(code, acc)
    case PendingSlash{acc}: pending_slash(code, acc)
    case LineComment{acc}: line_comment(code, acc)
    case BlockComment{acc}: block_comment(code, acc)
    case BlockStar{acc}: block_star(code, acc)
    case NumInt{buf, acc}: num_int_digit(Char.is_digit(Chr{code}), code, buf, acc)
    case NumDot{acc}: num_dot_digit(Char.is_digit(Chr{code}), code, acc)
    case NumFrac{buf, acc}: num_frac_digit(Char.is_digit(Chr{code}), code, buf, acc)
    case NumExpSign{buf, acc}: num_exp_sign(code, buf, acc)
    case NumExpDigit{buf, acc}: num_exp_digit(Char.is_digit(Chr{code}), code, buf, acc)
    case NumExp{buf, acc}: num_exp_step(Char.is_digit(Chr{code}), code, buf, acc)
    case Quoted{+q, buf, acc}: quoted_step(U32.is_eq(q, code), q, code, buf, acc)
    case AfterQuote{+q, buf, acc}: after_quote_step(U32.is_eq(q, code), q, code, buf, acc)

def finish(state: LexState) -> Checked(Tokens):
  match state:
    case Bare{word, acc}: Done{List.reverse(&2, Token, flush(word, acc))}
    case PendingDash{acc}: Done{List.reverse(&2, Token, Symbol{45} <> acc)}
    case PendingSlash{acc}: Done{List.reverse(&2, Token, Symbol{47} <> acc)}
    case LineComment{acc}: Done{List.reverse(&2, Token, acc)}
    case BlockComment{_}: error(Tokens, "unterminated SQL block comment")
    case BlockStar{_}: error(Tokens, "unterminated SQL block comment")
    case NumInt{buf, acc}: Done{List.reverse(&2, Token, Number{String.reverse(buf)} <> acc)}
    case NumDot{acc}: Done{List.reverse(&2, Token, Symbol{46} <> acc)}
    case NumFrac{buf, acc}: Done{List.reverse(&2, Token, Number{String.reverse(buf)} <> acc)}
    case NumExpSign{_, _}: error(Tokens, "invalid numeric literal exponent")
    case NumExpDigit{_, _}: error(Tokens, "invalid numeric literal exponent")
    case NumExp{buf, acc}: Done{List.reverse(&2, Token, Number{String.reverse(buf)} <> acc)}
    case AfterQuote{+q, buf, acc}: Done{List.reverse(&2, Token, quoted_token(String.reverse(buf), q) <> acc)}
    case Quoted{_, _, _}: error(Tokens, "unterminated SQL quote")

def scan(s: String, state: Checked(LexState)) -> Checked(Tokens):
  match s state:
    case _ Fail{err}: Fail{err}
    case SNil{} Done{st}: finish(st)
    case SCon{Chr{0}, _} _: error(Tokens, "NUL in SQL")
    case SCon{Chr{code}, rest} Done{st}: scan(rest, advance(st, code))

def tokenize(sql: String) -> Checked(Tokens):
  scan(sql, Done{Bare{"", Nil{}}})
