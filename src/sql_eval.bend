import Base
import ./sql_lexer.bend as L
import ./sql_parse.bend as P
import ./sql_values.bend as V
import ./table.bend as T

# --- Qualified Scope & Column Resolution ---

type ScopeCol is Data:
  ScopeCol{qualifier: Maybe<&2, String>, column: T.Column}

def Scope() -> Data:
  List<&2, ScopeCol>

type ColumnRef is Data:
  Ref{index: Nat, name: String, kind: String}

type ResolvedRef is Data:
  LocalRef{ref: ColumnRef}
  OuterRef{ref: ColumnRef}

def scope_from_cols(cols: List<&2, T.Column>, +qual: Maybe<&2, String>) -> Scope:
  match cols:
    case Nil{}: Nil{}
    case c <> rest: ScopeCol{qual, c} <> scope_from_cols(rest, qual)

def scope_columns(scope: Scope) -> List<&2, T.Column>:
  match scope:
    case Nil{}: Nil{}
    case ScopeCol{_, c} <> rest: c <> scope_columns(rest)

def finish_find(found: Maybe<&2, ColumnRef>, name: String) -> L.Checked(ColumnRef):
  match found:
    case None{}: L.error(ColumnRef, "unknown column " ++ name)
    case Some{ref}: Done{ref}

def find_hit(hit: Bool, prior: Maybe<&2, ColumnRef>, ref: ColumnRef, more: Maybe<&2, ColumnRef> -> L.Checked(ColumnRef)) -> L.Checked(ColumnRef):
  match hit prior:
    case True{} Some{_}:
      Ref{_, name, _} = ref
      L.error(ColumnRef, "ambiguous column " ++ name)
    case True{} None{}: more(Some{ref})
    case False{} found: more(found)

def find_column(cols: List<&2, T.Column>, +upper: String, name: String, +index: Nat, found: Maybe<&2, ColumnRef>) -> L.Checked(ColumnRef):
  match cols:
    case Nil{}: finish_find(found, name)
    case T.Column{+label, kind} <> rest:
      equal = String.eq(String.to_upper(label), upper)
      find_hit(equal, found, Ref{index, label, kind}, next => find_column(rest, upper, name, 1n+index, next))

def find(cols: List<&2, T.Column>, +wanted: String, index: Nat) -> L.Checked(ColumnRef):
  find_column(cols, String.to_upper(wanted), wanted, index, None{})

def qual_matches(q: Maybe<&2, String>, upper_tbl: String) -> Bool:
  match q:
    case None{}: False{}
    case Some{s}: String.eq(String.to_upper(s), upper_tbl)

def scope_col_matches(col: P.ColName, sc: ScopeCol) -> Bool:
  match col sc:
    case P.Unqualified{name} ScopeCol{_, T.Column{label, _}}:
      String.eq(String.to_upper(label), String.to_upper(name))
    case P.Qualified{tbl, name} ScopeCol{qual, T.Column{label, _}}:
      qual_matches(qual, String.to_upper(tbl)) && String.eq(String.to_upper(label), String.to_upper(name))

def col_display(col: P.ColName) -> String:
  match col:
    case P.Unqualified{name}: name
    case P.Qualified{tbl, name}: tbl ++ "." ++ name

def find_in_scope_go(scope: Scope, +col: P.ColName, +index: Nat, found: Maybe<&2, ColumnRef>) -> L.Checked(ColumnRef):
  match scope:
    case Nil{}: finish_find(found, col_display(col))
    case ScopeCol{q, T.Column{+label, +kind}} <> rest:
      equal = scope_col_matches(col, ScopeCol{q, T.Column{label, kind}})
      find_hit(equal, found, Ref{index, label, kind}, next => find_in_scope_go(rest, col, 1n+index, next))

def find_in_scope(scope: Scope, col: P.ColName) -> L.Checked(ColumnRef):
  find_in_scope_go(scope, col, 0n, None{})

def wrap_outer_ref(r: L.Checked(ColumnRef)) -> L.Checked(ResolvedRef):
  match r:
    case Fail{err}: Fail{err}
    case Done{ref}: Done{OuterRef{ref}}

def find_with_outer_fallback(local_res: L.Checked(ColumnRef), outer: Maybe<&2, Scope>, col: P.ColName) -> L.Checked(ResolvedRef):
  match local_res:
    case Done{ref}: Done{LocalRef{ref}}
    case Fail{err}:
      match outer:
        case None{}: Fail{err}
        case Some{os}: wrap_outer_ref(find_in_scope(os, col))

def find_resolved(scope: Scope, outer: Maybe<&2, Scope>, +col: P.ColName) -> L.Checked(ResolvedRef):
  find_with_outer_fallback(find_in_scope(scope, col), outer, col)

def at(row: List<&2, T.Cell>, index: Nat) -> L.Checked(T.Cell):
  match row index:
    case Con{x, _} 0n: Done{x}
    case Con{_, t} 1n+n: at(t, n)
    case Nil{} _: L.error(T.Cell, "row is shorter than its schema")

# --- 3-Valued SQL Truth & Comparisons ---

type Tri is Data:
  TriTrue{}
  TriFalse{}
  TriUnknown{}

def tri_from_bool(b: Bool) -> Tri:
  match b:
    case True{}: TriTrue{}
    case False{}: TriFalse{}

def tri_is_true(t: Tri) -> Bool:
  match t:
    case TriTrue{}: True{}
    case _: False{}

def tri_not(t: Tri) -> Tri:
  match t:
    case TriTrue{}: TriFalse{}
    case TriFalse{}: TriTrue{}
    case TriUnknown{}: TriUnknown{}

def tri_and(a: Tri, b: Tri) -> Tri:
  match a:
    case TriFalse{}: TriFalse{}
    case TriTrue{}: b
    case TriUnknown{}:
      match b:
        case TriFalse{}: TriFalse{}
        case _: TriUnknown{}

def tri_or(a: Tri, b: Tri) -> Tri:
  match a:
    case TriTrue{}: TriTrue{}
    case TriFalse{}: b
    case TriUnknown{}:
      match b:
        case TriTrue{}: TriTrue{}
        case _: TriUnknown{}

def relation(c: Cmp, op: P.Comparison) -> Bool:
  match c op:
    case LT{} P.Less{}: True{}
    case LT{} P.AtMost{}: True{}
    case LT{} P.Unequal{}: True{}
    case GT{} P.Greater{}: True{}
    case GT{} P.AtLeast{}: True{}
    case GT{} P.Unequal{}: True{}
    case EQ{} P.Equal{}: True{}
    case EQ{} P.AtMost{}: True{}
    case EQ{} P.AtLeast{}: True{}
    case _ _: False{}

def cmp_int(+ah: U32, al: U32, +bh: U32, bl: U32) -> Cmp:
  Bool.pick(Cmp, U32.is_eq(ah, bh), U32.cmp(al, bl), U32.cmp(U32.xor(ah, 2147483648), U32.xor(bh, 2147483648)))

def unsigned_cmp(+ah: U32, al: U32, +bh: U32, bl: U32) -> Cmp:
  Bool.pick(Cmp, U32.is_eq(ah, bh), U32.cmp(al, bl), U32.cmp(ah, bh))

def nan(+hi: U32, lo: U32) -> Bool:
  U32.is_eq(U32.and(hi, 2146435072), 2146435072) && (U32.is_ne(U32.and(hi, 1048575), 0) || U32.is_ne(lo, 0))

def nan_order(a: Bool, b: Bool, normal: Cmp) -> Cmp:
  match a b:
    case True{} True{}: EQ{}
    case True{} False{}: GT{}
    case False{} True{}: LT{}
    case _ _: normal

def real_order(+ah: U32, +al: U32, +bh: U32, +bl: U32) -> Cmp:
  an = nan(ah, al)
  bn = nan(bh, bl)
  zeros = U32.is_zero(U32.or(U32.and(U32.or(ah, bh), 2147483647), U32.or(al, bl)))
  +am = Bool.pick(U32, U32.is_ge(ah, 2147483648), 4294967295, 2147483648)
  +bm = Bool.pick(U32, U32.is_ge(bh, 2147483648), 4294967295, 2147483648)
  ordered = unsigned_cmp(U32.xor(ah, am), U32.xor(al, U32.sub(0, U32.shrn(ah, 31n))), U32.xor(bh, bm), U32.xor(bl, U32.sub(0, U32.shrn(bh, 31n))))
  nan_order(an, bn, Bool.pick(Cmp, zeros, EQ{}, ordered))

def float_order(+a: F32, +b: F32) -> Cmp:
  ordinary = Bool.pick(Cmp, F32.is_eq(a, b), EQ{}, Bool.pick(Cmp, F32.is_lt(a, b), LT{}, GT{}))
  nan_order(F32.is_ne(a, a), F32.is_ne(b, b), ordinary)

def cmp_bytes_step(c: Cmp, more: Unit -> Cmp) -> Cmp:
  match c:
    case EQ{}: more(Unit{})
    case other: other

def cmp_bytes(xs: List<&2, U32>, ys: List<&2, U32>) -> Cmp:
  match xs ys:
    case Nil{} Nil{}: EQ{}
    case Nil{} _: LT{}
    case _ Nil{}: GT{}
    case x <> xt y <> yt: cmp_bytes_step(U32.cmp(x, y), _ => cmp_bytes(xt, yt))

def compare3_signed(+ah: U32, al: U32, b: T.Cell, op: P.Comparison) -> L.Checked(Tri):
  match b:
    case T.Null{}: Done{TriUnknown{}}
    case T.Signed{bh, bl}: Done{tri_from_bool(relation(cmp_int(ah, al, bh, bl), op))}
    case T.Unsigned{bh, bl}:
      Done{tri_from_bool(relation(Bool.pick(Cmp, U32.is_ge(ah, 2147483648), LT{}, unsigned_cmp(ah, al, bh, bl)), op))}
    case _: L.error(Tri, "unsupported value in comparison")

def compare3_unsigned(ah: U32, al: U32, b: T.Cell, op: P.Comparison) -> L.Checked(Tri):
  match b:
    case T.Null{}: Done{TriUnknown{}}
    case T.Unsigned{bh, bl}: Done{tri_from_bool(relation(unsigned_cmp(ah, al, bh, bl), op))}
    case T.Signed{+bh, bl}:
      Done{tri_from_bool(relation(Bool.pick(Cmp, U32.is_ge(bh, 2147483648), GT{}, unsigned_cmp(ah, al, bh, bl)), op))}
    case _: L.error(Tri, "unsupported value in comparison")

def compare3_float(a: F32, b: T.Cell, op: P.Comparison) -> L.Checked(Tri):
  match b:
    case T.Null{}: Done{TriUnknown{}}
    case T.Float{y}: Done{tri_from_bool(relation(float_order(a, y), op))}
    case _: L.error(Tri, "unsupported value in comparison")

def compare3_double(ah: U32, al: U32, b: T.Cell, op: P.Comparison) -> L.Checked(Tri):
  match b:
    case T.Null{}: Done{TriUnknown{}}
    case T.Double{bh, bl}: Done{tri_from_bool(relation(real_order(ah, al, bh, bl), op))}
    case _: L.error(Tri, "unsupported value in comparison")

def compare3_utf8(x: String, b: T.Cell, op: P.Comparison) -> L.Checked(Tri):
  match b:
    case T.Null{}: Done{TriUnknown{}}
    case T.Utf8{y}: Done{tri_from_bool(relation(String.order(x, y), op))}
    case _: L.error(Tri, "unsupported value in comparison")

def compare3_bool(x: Bool, b: T.Cell, op: P.Comparison) -> L.Checked(Tri):
  match b:
    case T.Null{}: Done{TriUnknown{}}
    case T.Boolean{y}: Done{tri_from_bool(relation(Bool.cmp(x, y), op))}
    case _: L.error(Tri, "unsupported value in comparison")

def compare3_bytes(x: List<&2, U32>, b: T.Cell, op: P.Comparison) -> L.Checked(Tri):
  match b:
    case T.Null{}: Done{TriUnknown{}}
    case T.Bytes{y}: Done{tri_from_bool(relation(cmp_bytes(x, y), op))}
    case _: L.error(Tri, "unsupported value in comparison")

def compare3_date32(x: U32, b: T.Cell, op: P.Comparison) -> L.Checked(Tri):
  match b:
    case T.Null{}: Done{TriUnknown{}}
    case T.Date32{y}: Done{tri_from_bool(relation(U32.cmp(U32.xor(x, 2147483648), U32.xor(y, 2147483648)), op))}
    case _: L.error(Tri, "unsupported value in comparison")

def compare3_ts(ah: U32, al: U32, b: T.Cell, op: P.Comparison) -> L.Checked(Tri):
  match b:
    case T.Null{}: Done{TriUnknown{}}
    case T.Timestamp{bh, bl}: Done{tri_from_bool(relation(cmp_int(ah, al, bh, bl), op))}
    case _: L.error(Tri, "unsupported value in comparison")

def compare3(a: T.Cell, b: T.Cell, op: P.Comparison) -> L.Checked(Tri):
  match a:
    case T.Null{}: Done{TriUnknown{}}
    case T.Signed{ah, al}: compare3_signed(ah, al, b, op)
    case T.Unsigned{ah, al}: compare3_unsigned(ah, al, b, op)
    case T.Float{x}: compare3_float(x, b, op)
    case T.Double{ah, al}: compare3_double(ah, al, b, op)
    case T.Utf8{x}: compare3_utf8(x, b, op)
    case T.Boolean{x}: compare3_bool(x, b, op)
    case T.Bytes{x}: compare3_bytes(x, b, op)
    case T.Date32{x}: compare3_date32(x, b, op)
    case T.Timestamp{ah, al}: compare3_ts(ah, al, b, op)
    case _: L.error(Tri, "unsupported value in comparison")

def compare(a: T.Cell, b: T.Cell, op: P.Comparison) -> L.Checked(Bool):
  do L.Checked<Bool>:
    t : Tri <- compare3(a, b, op)
    return tri_is_true(t)

# --- Linear-Space O(N*M) SQL LIKE / ILIKE Matcher (no exponential backtracking) ---

type PatChar is Data:
  PLit{code: U32}
  PWild{}

def PatSeg() -> Data:
  List<&2, PatChar>

def is_esc_match(esc: Maybe<&2, U32>, code: U32) -> Bool:
  match esc:
    case None{}: False{}
    case Some{e}: U32.is_eq(e, code)

def parse_like_char(is_esc: Bool, code: U32, cur: PatSeg, segs: List<&2, PatSeg>,
    on_esc: Unit -> L.Checked(List<&2, PatSeg>),
    on_step: PatSeg -> List<&2, PatSeg> -> L.Checked(List<&2, PatSeg>)) -> L.Checked(List<&2, PatSeg>):
  match is_esc:
    case True{}: on_esc(Unit{})
    case False{}:
      match code:
        case 37: on_step(Nil{})(List.reverse(&2, PatChar, cur) <> segs)
        case 95: on_step(PWild{} <> cur)(segs)
        case c: on_step(PLit{c} <> cur)(segs)

def parse_like_go(pat: String, +cur: PatSeg, +segs: List<&2, PatSeg>, +esc: Maybe<&2, U32>, in_esc: Bool) -> L.Checked(List<&2, PatSeg>):
  match pat in_esc:
    case SNil{} True{}: L.error(List<&2, PatSeg>, "LIKE pattern must not end with escape character")
    case SNil{} False{}: Done{List.reverse(&2, PatSeg, List.reverse(&2, PatChar, cur) <> segs)}
    case SCon{Chr{c}, rest1} True{}: parse_like_go(rest1, PLit{c} <> cur, segs, esc, False{})
    case SCon{Chr{+c}, +rest2} False{}:
      parse_like_char(is_esc_match(esc, c), c, cur, segs,
        _ => parse_like_go(rest2, cur, segs, esc, True{}),
        next_cur => next_segs => parse_like_go(rest2, next_cur, next_segs, esc, False{}))

def str_to_codes(s: String, acc: List<&2, U32>) -> List<&2, U32>:
  match s:
    case SNil{}: List.reverse(&2, U32, acc)
    case SCon{Chr{c}, t}: str_to_codes(t, c <> acc)

def match_prefix_eq(eq: Bool, more: Unit -> Maybe<&2, List<&2, U32>>) -> Maybe<&2, List<&2, U32>>:
  match eq:
    case True{}: more(Unit{})
    case False{}: None{}

def match_prefix_codes(seg: PatSeg, cs: List<&2, U32>) -> Maybe<&2, List<&2, U32>>:
  match seg cs:
    case Nil{} rest: Some{rest}
    case _ Nil{}: None{}
    case PWild{} <> st _ <> ct: match_prefix_codes(st, ct)
    case PLit{a} <> st b <> ct:
      match_prefix_eq(U32.is_eq(a, b), _ => match_prefix_codes(st, ct))

def is_some_nil(m: Maybe<&2, List<&2, U32>>) -> Bool:
  match m:
    case Some{Nil{}}: True{}
    case _: False{}

def match_exact_codes(seg: PatSeg, cs: List<&2, U32>) -> Bool:
  is_some_nil(match_prefix_codes(seg, cs))

def find_first_seg_res(hit: Maybe<&2, List<&2, U32>>, more: Unit -> Maybe<&2, List<&2, U32>>) -> Maybe<&2, List<&2, U32>>:
  match hit:
    case Some{rem}: Some{rem}
    case None{}: more(Unit{})

def find_first_seg(cs: List<&2, U32>, +seg: PatSeg) -> Maybe<&2, List<&2, U32>>:
  match cs:
    case Nil{}: match_prefix_codes(seg, Nil{})
    case h <> +t: find_first_seg_res(match_prefix_codes(seg, h <> t), _ => find_first_seg(t, seg))

def match_suffix_codes(+seg: PatSeg, +cs: List<&2, U32>) -> Bool:
  +slen = List.length(&2, PatChar, seg)
  +clen = List.length(&2, U32, cs)
  Nat.is_ge(clen, slen) && match_exact_codes(seg, List.drop(&2, U32, cs, Nat.sub(clen, slen)))

def match_mid_step(found: Maybe<&2, List<&2, U32>>, cont: List<&2, U32> -> Bool) -> Bool:
  match found:
    case None{}: False{}
    case Some{rem}: cont(rem)

def match_mid_and_last(segs: List<&2, PatSeg>, cs: List<&2, U32>) -> Bool:
  match segs:
    case Nil{}: True{}
    case last <> Nil{}: match_suffix_codes(last, cs)
    case seg <> rest:
      match_mid_step(find_first_seg(cs, seg), rem => match_mid_and_last(rest, rem))

def match_first_step(found: Maybe<&2, List<&2, U32>>, rest: List<&2, PatSeg>) -> Bool:
  match found:
    case None{}: False{}
    case Some{rem}: match_mid_and_last(rest, rem)

def match_like_segs(segs: List<&2, PatSeg>, cs: List<&2, U32>) -> Bool:
  match segs:
    case Nil{}: True{}
    case only <> Nil{}: match_exact_codes(only, cs)
    case first <> rest: match_first_step(match_prefix_codes(first, cs), rest)

def parse_escape_folded(folded: String) -> L.Checked(Maybe<&2, U32>):
  match folded:
    case SNil{}: Done{None{}}
    case SCon{Chr{c}, SNil{}}: Done{Some{c}}
    case _: L.error(Maybe<&2, U32>, "ESCAPE string must be a single character")

def parse_escape_char(esc_str: Maybe<&2, String>, ci: Bool) -> L.Checked(Maybe<&2, U32>):
  match esc_str:
    case None{}: Done{None{}}
    case Some{+s}: parse_escape_folded(Bool.pick(String, ci, String.to_upper(s), s))

def sql_like(+text: String, +pattern: String, esc_opt: Maybe<&2, String>, +ci: Bool) -> L.Checked(Bool):
  +t = Bool.pick(String, ci, String.to_upper(text), text)
  +p = Bool.pick(String, ci, String.to_upper(pattern), pattern)
  do L.Checked<Bool>:
    esc : Maybe<&2, U32> <- parse_escape_char(esc_opt, ci)
    segs : List<&2, PatSeg> <- parse_like_go(p, Nil{}, Nil{}, esc, False{})
    return match_like_segs(segs, str_to_codes(t, Nil{}))

# --- Bound Expression, Bound Predicate, and Shared Aggregate Specs ---

type AggSpec is Data:
  AggCountRows{}
  AggCountAt{index: Nat}
  AggSumAt{index: Nat}

def agg_spec_eq(a: AggSpec, b: AggSpec) -> Bool:
  match a b:
    case AggCountRows{} AggCountRows{}: True{}
    case AggCountAt{i} AggCountAt{j}: Nat.is_eq(i, j)
    case AggSumAt{i} AggSumAt{j}: Nat.is_eq(i, j)
    case _ _: False{}

type AggSlotResult is Data:
  AggSlot{slot: Nat, specs: List<&2, AggSpec>}

def find_or_add_hit(hit: Bool, idx: Nat, acc: List<&2, AggSpec>, h: AggSpec, t: List<&2, AggSpec>, more: Unit -> AggSlotResult) -> AggSlotResult:
  match hit:
    case True{}: AggSlot{idx, List.reverse.go(&2, AggSpec, acc, h <> t)}
    case False{}: more(Unit{})

def find_or_add_agg_go(specs: List<&2, AggSpec>, +want: AggSpec, +idx: Nat, +acc: List<&2, AggSpec>) -> AggSlotResult:
  match specs:
    case Nil{}: AggSlot{idx, List.reverse(&2, AggSpec, want <> acc)}
    case +h <> +t:
      find_or_add_hit(agg_spec_eq(h, want), idx, acc, h, t, _ => find_or_add_agg_go(t, want, 1n+idx, h <> acc))

def add_agg_spec(specs: List<&2, AggSpec>, want: AggSpec) -> AggSlotResult:
  find_or_add_agg_go(specs, want, 0n, Nil{})

type BCaseBranch is Data:
  BWhenPred{cond: BPred, result: BExpr}
  BWhenVal{val: BExpr, result: BExpr}

type BExpr is Data:
  BAt{index: Nat}
  BOuter{index: Nat}
  BAgg{slot: Nat}
  BFixed{cell: T.Cell}
  BCaseSearched{branches: List<&2, BCaseBranch>, fallback: Maybe<&2, BExpr>}
  BCaseSimple{subject: BExpr, branches: List<&2, BCaseBranch>, fallback: Maybe<&2, BExpr>}
  BPredVal{pred: BPred}

type BPred is Data:
  BAlways{tri: Tri}
  BNot{inner: BPred}
  BBoth{left: BPred, right: BPred}
  BEither{left: BPred, right: BPred}
  BIsNull{expr: BExpr, invert: Bool}
  BCmp{left: BExpr, op: P.Comparison, right: BExpr}
  BLike{expr: BExpr, pattern: BExpr, escape: Maybe<&2, BExpr>, ci: Bool, invert: Bool}
  BInExprs{expr: BExpr, items: List<&2, BExpr>, invert: Bool}
  BInCells{expr: BExpr, values: List<&2, T.Cell>, invert: Bool}
  BBetween{expr: BExpr, low: BExpr, high: BExpr, invert: Bool}

type BoundExprOut is Data:
  BoundExprOut{expr: BExpr, kind: String, label: String, qualifier: Maybe<&2, String>, specs: List<&2, AggSpec>}

type BoundPredOut is Data:
  BoundPredOut{pred: BPred, specs: List<&2, AggSpec>}

type FBResult is Data:
  FBResult{fb: Maybe<&2, BExpr>, kind: String, specs: List<&2, AggSpec>}

type EscResult is Data:
  EscResult{esc: Maybe<&2, BExpr>, specs: List<&2, AggSpec>}

type BindOut is Data:
  BOExpr{out: BoundExprOut}
  BOPred{out: BoundPredOut}
  BOExprs{exprs: List<&2, BExpr>, kind: String, specs: List<&2, AggSpec>}
  BOBranches{branches: List<&2, BCaseBranch>, kind: String, specs: List<&2, AggSpec>}

def beo_expr(x: BoundExprOut) -> BExpr:
  BoundExprOut{e, _, _, _, _} = x
  e

def beo_kind(x: BoundExprOut) -> String:
  BoundExprOut{_, k, _, _, _} = x
  k

def beo_label(x: BoundExprOut) -> String:
  BoundExprOut{_, _, l, _, _} = x
  l

def beo_qual(x: BoundExprOut) -> Maybe<&2, String>:
  BoundExprOut{_, _, _, q, _} = x
  q

def beo_specs(x: BoundExprOut) -> List<&2, AggSpec>:
  BoundExprOut{_, _, _, _, sp} = x
  sp

def bpo_pred(x: BoundPredOut) -> BPred:
  BoundPredOut{p, _} = x
  p

def bpo_specs(x: BoundPredOut) -> List<&2, AggSpec>:
  BoundPredOut{_, sp} = x
  sp

def fbr_fb(x: FBResult) -> Maybe<&2, BExpr>:
  FBResult{fb, _, _} = x
  fb

def fbr_kind(x: FBResult) -> String:
  FBResult{_, k, _} = x
  k

def fbr_specs(x: FBResult) -> List<&2, AggSpec>:
  FBResult{_, _, sp} = x
  sp

def escr_esc(x: EscResult) -> Maybe<&2, BExpr>:
  EscResult{e, _} = x
  e

def escr_specs(x: EscResult) -> List<&2, AggSpec>:
  EscResult{_, sp} = x
  sp

def bo_expr(o: BindOut) -> L.Checked(BoundExprOut):
  match o:
    case BOExpr{x}: Done{x}
    case _: L.error(BoundExprOut, "internal expression bind error")

def bo_pred(o: BindOut) -> L.Checked(BoundPredOut):
  match o:
    case BOPred{x}: Done{x}
    case _: L.error(BoundPredOut, "internal predicate bind error")

def bo_exprs(o: BindOut) -> L.Checked(List<&2, BExpr>):
  match o:
    case BOExprs{es, _, _}: Done{es}
    case _: L.error(List<&2, BExpr>, "internal expression list bind error")

def bo_exprs_specs(o: BindOut) -> List<&2, AggSpec>:
  match o:
    case BOExprs{_, _, sp}: sp
    case _: Nil{}

def bo_branches(o: BindOut) -> L.Checked(List<&2, BCaseBranch>):
  match o:
    case BOBranches{bs, _, _}: Done{bs}
    case _: L.error(List<&2, BCaseBranch>, "internal CASE bind error")

def bo_branches_kind(o: BindOut) -> String:
  match o:
    case BOBranches{_, k, _}: k
    case _: "NULL"

def bo_branches_specs(o: BindOut) -> List<&2, AggSpec>:
  match o:
    case BOBranches{_, _, sp}: sp
    case _: Nil{}

def types_comparable(+a: String, +b: String) -> Bool:
  signed_a = V.integer_kind(a)
  signed_b = V.integer_kind(b)
  uns_a = P.unsigned_kind(a)
  uns_b = P.unsigned_kind(b)
  ((signed_a || uns_a) && (signed_b || uns_b))
    || String.eq(a, b) || String.eq(a, "NULL") || String.eq(b, "NULL")

def check_comparable(a: String, b: String) -> L.Checked(Unit):
  P.expect(Unit, types_comparable(a, b), Unit{}, "comparison type differs from column")

def check_varchar_or_null(+kind: String, msg: String) -> L.Checked(Unit):
  P.expect(Unit, String.eq(kind, "VARCHAR") || String.eq(kind, "NULL"), Unit{}, msg)

def cast_allowed(+old: String, +typ: String) -> Bool:
  +source = P.canonical_type(old)
  String.eq(source, typ) || P.signed_widens(source, typ) || P.unsigned_widens(source, typ) || (String.eq(source, "NULL") && P.supported_null_cast(typ))

def bind_raw_num_step(conv: Bool, wide_uns: Bool, raw: String, neg: Bool, partner: String) -> L.Checked(P.Literal):
  match conv:
    case False{}: P.number_literal(raw, neg)
    case True{}: P.cast_number_lit(raw, neg, Bool.pick(String, wide_uns, "UBIGINT", partner))

def bind_raw_num_for_partner(+raw: String, +neg: Bool, +partner: String) -> L.Checked(P.Literal):
  +wide_uns = P.unsigned_kind(partner) && Bool.not(neg) && P.is_plain_int(raw)
  conv = String.eq(partner, "FLOAT") || String.eq(partner, "DOUBLE") || wide_uns
  bind_raw_num_step(conv, wide_uns, raw, neg, partner)

def coerce_expr_if_rawnum(e: P.Expr, partner: String) -> L.Checked(P.Expr):
  match e:
    case P.RawNum{raw, neg}:
      do L.Checked<P.Expr>:
        lit : P.Literal <- bind_raw_num_for_partner(raw, neg, partner)
        return P.Constant{lit}
    case other: Done{other}

def is_rawnum(e: P.Expr) -> Bool:
  match e:
    case P.RawNum{_, _}: True{}
    case _: False{}

def col_qual_of(scope: Scope, idx: Nat) -> Maybe<&2, String>:
  match scope idx:
    case ScopeCol{q, _} <> _ 0n: q
    case _ <> rest 1n+k: col_qual_of(rest, k)
    case Nil{} _: None{}

def bind_field_ref(res: ResolvedRef, scope: Scope, specs: List<&2, AggSpec>) -> BoundExprOut:
  match res:
    case LocalRef{Ref{+i, name, kind}}: BoundExprOut{BAt{i}, kind, name, col_qual_of(scope, i), specs}
    case OuterRef{Ref{i, name, kind}}: BoundExprOut{BOuter{i}, kind, name, None{}, specs}

def agg_slot_idx(r: AggSlotResult) -> Nat:
  AggSlot{s, _} = r
  s

def agg_slot_specs(r: AggSlotResult) -> List<&2, AggSpec>:
  AggSlot{_, sp} = r
  sp

def bind_count_ref(res: ResolvedRef, specs: List<&2, AggSpec>) -> L.Checked(BoundExprOut):
  match res:
    case LocalRef{Ref{i, name, _}}:
      +aslot = add_agg_spec(specs, AggCountAt{i})
      Done{BoundExprOut{BAgg{agg_slot_idx(aslot)}, "BIGINT", "count(" ++ name ++ ")", None{}, agg_slot_specs(aslot)}}
    case OuterRef{_}: L.error(BoundExprOut, "aggregate argument must come from the current query")

def bind_sum_ref(res: ResolvedRef, specs: List<&2, AggSpec>) -> L.Checked(BoundExprOut):
  match res:
    case LocalRef{Ref{i, name, +kind}}:
      ok = V.integer_kind(kind) || P.unsigned_kind(kind) || String.eq(kind, "NULL")
      +aslot = add_agg_spec(specs, AggSumAt{i})
      P.expect(BoundExprOut, ok, BoundExprOut{BAgg{agg_slot_idx(aslot)}, "BIGINT", "sum(" ++ name ++ ")", None{}, agg_slot_specs(aslot)}, "SUM expects an integer column")
    case OuterRef{_}: L.error(BoundExprOut, "aggregate argument must come from the current query")

def bind_fallback_opt(fb_opt: Maybe<&2, P.Expr>, on_some: P.Expr -> L.Checked(BoundExprOut), cur_kind: String, specs: List<&2, AggSpec>) -> L.Checked(FBResult):
  match fb_opt:
    case None{}: Done{FBResult{None{}, cur_kind, specs}}
    case Some{fb}:
      do L.Checked<FBResult>:
        +bo : BoundExprOut <- on_some(fb)
        merged : String <- V.merge(cur_kind, beo_kind(bo))
        return FBResult{Some{beo_expr(bo)}, merged, beo_specs(bo)}

def bind_opt_esc(esc_opt: Maybe<&2, P.Expr>, on_some: P.Expr -> L.Checked(BoundExprOut), specs: List<&2, AggSpec>) -> L.Checked(EscResult):
  match esc_opt:
    case None{}: Done{EscResult{None{}, specs}}
    case Some{e}:
      do L.Checked<EscResult>:
        +bo : BoundExprOut <- on_some(e)
        _ : Unit <- check_varchar_or_null(beo_kind(bo), "ESCAPE expects a VARCHAR expression")
        return EscResult{Some{beo_expr(bo)}, beo_specs(bo)}

def bpred_not(p: BPred) -> BPred:
  match p:
    case BAlways{t}: BAlways{tri_not(t)}
    case other: BNot{other}

def bpred_and(a: BPred, b: BPred) -> BPred:
  match a b:
    case BAlways{TriFalse{}} _: BAlways{TriFalse{}}
    case _ BAlways{TriFalse{}}: BAlways{TriFalse{}}
    case BAlways{TriTrue{}} q: q
    case p BAlways{TriTrue{}}: p
    case p q: BBoth{p, q}

def bpred_or(a: BPred, b: BPred) -> BPred:
  match a b:
    case BAlways{TriTrue{}} _: BAlways{TriTrue{}}
    case _ BAlways{TriTrue{}}: BAlways{TriTrue{}}
    case BAlways{TriFalse{}} q: q
    case p BAlways{TriFalse{}}: p
    case p q: BEither{p, q}

def bind_pick(cond: Bool, on_t: Unit -> L.Checked(BindOut), on_f: Unit -> L.Checked(BindOut)) -> L.Checked(BindOut):
  match cond:
    case True{}: on_t(Unit{})
    case False{}: on_f(Unit{})

def lit_to_bo(lit: P.Literal, specs: List<&2, AggSpec>) -> BindOut:
  P.Lit{cell, kind, label} = lit
  BOExpr{BoundExprOut{BFixed{cell}, kind, label, None{}, specs}}

type BindMode is Data:
  BMExpr{}
  BMPred{}
  BMCaseSearched{}
  BMCaseSimple{}
  BMInList{}

# Unified fuel-bounded binder for Expr, Pred, CaseBranches, and InList.
def bind_node(fuel: Nat, mode: BindMode, +expr: P.Expr, pred: P.Pred, brs: List<&2, P.CaseBranch>, es: List<&2, P.Expr>,
    +scope: Scope, +outer: Maybe<&2, Scope>, +specs: List<&2, AggSpec>, +kind_hint: String, +kind_hint2: String,
    b_acc: List<&2, BCaseBranch>, e_acc: List<&2, BExpr>) -> L.Checked(BindOut):
  match fuel:
    case 0n: L.error(BindOut, "SQL expression exceeds binding depth limit")
    case Succ{+f}:
      match mode:
        case BMExpr{}:
          match expr:
            case P.Field{col}:
              do L.Checked<BindOut>:
                ref : ResolvedRef <- find_resolved(scope, outer, col)
                return BOExpr{bind_field_ref(ref, scope, specs)}
            case P.Constant{P.Lit{cell, kind, label}}:
              Done{BOExpr{BoundExprOut{BFixed{cell}, kind, label, None{}, specs}}}
            case P.RawNum{raw, neg}:
              do L.Checked<BindOut>:
                lit : P.Literal <- P.number_literal(raw, neg)
                return lit_to_bo(lit, specs)
            case P.RowCount{}:
              +aslot = add_agg_spec(specs, AggCountRows{})
              Done{BOExpr{BoundExprOut{BAgg{agg_slot_idx(aslot)}, "BIGINT", "count(*)", None{}, agg_slot_specs(aslot)}}}
            case P.ColumnCount{col}:
              do L.Checked<BindOut>:
                ref : ResolvedRef <- find_resolved(scope, outer, col)
                bo : BoundExprOut <- bind_count_ref(ref, specs)
                return BOExpr{bo}
            case P.ColumnSum{col}:
              do L.Checked<BindOut>:
                ref : ResolvedRef <- find_resolved(scope, outer, col)
                bo : BoundExprOut <- bind_sum_ref(ref, specs)
                return BOExpr{bo}
            case P.CastExpr{inner, +target}:
              do L.Checked<BindOut>:
                o : BindOut <- bind_node(f, BMExpr{}, inner, P.Always{True{}}, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                +bo : BoundExprOut <- bo_expr(o)
                P.expect(BindOut, cast_allowed(beo_kind(bo), target), BOExpr{BoundExprOut{beo_expr(bo), target, beo_label(bo), None{}, beo_specs(bo)}}, "unsupported SQL cast")
            case P.CaseSearched{branches, fb_opt}:
              do L.Checked<BindOut>:
                +bo_bs : BindOut <- bind_node(f, BMCaseSearched{}, P.dummy_expr(), P.Always{True{}}, branches, Nil{}, scope, outer, specs, "NULL", "", Nil{}, Nil{})
                bs : List<&2, BCaseBranch> <- bo_branches(bo_bs)
                +fbr : FBResult <- bind_fallback_opt(fb_opt,
                  fe => do L.Checked<BoundExprOut>:
                    o : BindOut <- bind_node(f, BMExpr{}, fe, P.Always{True{}}, Nil{}, Nil{}, scope, outer, bo_branches_specs(bo_bs), "", "", Nil{}, Nil{})
                    bo_expr(o),
                  bo_branches_kind(bo_bs), bo_branches_specs(bo_bs))
                return BOExpr{BoundExprOut{BCaseSearched{bs, fbr_fb(fbr)}, fbr_kind(fbr), "case", None{}, fbr_specs(fbr)}}
            case P.CaseSimple{subj, branches, fb_opt}:
              do L.Checked<BindOut>:
                os : BindOut <- bind_node(f, BMExpr{}, subj, P.Always{True{}}, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                +bos : BoundExprOut <- bo_expr(os)
                +bo_bs : BindOut <- bind_node(f, BMCaseSimple{}, P.dummy_expr(), P.Always{True{}}, branches, Nil{}, scope, outer, beo_specs(bos), beo_kind(bos), "NULL", Nil{}, Nil{})
                bs : List<&2, BCaseBranch> <- bo_branches(bo_bs)
                +fbr : FBResult <- bind_fallback_opt(fb_opt,
                  fe => do L.Checked<BoundExprOut>:
                    o : BindOut <- bind_node(f, BMExpr{}, fe, P.Always{True{}}, Nil{}, Nil{}, scope, outer, bo_branches_specs(bo_bs), "", "", Nil{}, Nil{})
                    bo_expr(o),
                  bo_branches_kind(bo_bs), bo_branches_specs(bo_bs))
                return BOExpr{BoundExprOut{BCaseSimple{beo_expr(bos), bs, fbr_fb(fbr)}, fbr_kind(fbr), "case", None{}, fbr_specs(fbr)}}
            case P.PredExpr{p}:
              do L.Checked<BindOut>:
                op : BindOut <- bind_node(f, BMPred{}, P.dummy_expr(), p, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                +bp : BoundPredOut <- bo_pred(op)
                return BOExpr{BoundExprOut{BPredVal{bpo_pred(bp)}, "BOOLEAN", "expr", None{}, bpo_specs(bp)}}
            case P.SubqueryCell{cell, kind}:
              Done{BOExpr{BoundExprOut{BFixed{cell}, kind, "subquery", None{}, specs}}}
            case P.SubqueryScalar{_}:
              L.error(BindOut, "unresolved scalar subquery")
        case BMPred{}:
          match pred:
            case P.Always{b}: Done{BOPred{BoundPredOut{BAlways{tri_from_bool(b)}, specs}}}
            case P.NotPred{inner}:
              do L.Checked<BindOut>:
                o : BindOut <- bind_node(f, BMPred{}, P.dummy_expr(), inner, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                +bp : BoundPredOut <- bo_pred(o)
                return BOPred{BoundPredOut{bpred_not(bpo_pred(bp)), bpo_specs(bp)}}
            case P.Both{l, r}:
              do L.Checked<BindOut>:
                o1 : BindOut <- bind_node(f, BMPred{}, P.dummy_expr(), l, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                +bp1 : BoundPredOut <- bo_pred(o1)
                o2 : BindOut <- bind_node(f, BMPred{}, P.dummy_expr(), r, Nil{}, Nil{}, scope, outer, bpo_specs(bp1), "", "", Nil{}, Nil{})
                +bp2 : BoundPredOut <- bo_pred(o2)
                return BOPred{BoundPredOut{bpred_and(bpo_pred(bp1), bpo_pred(bp2)), bpo_specs(bp2)}}
            case P.EitherTrue{l, r}:
              do L.Checked<BindOut>:
                o1 : BindOut <- bind_node(f, BMPred{}, P.dummy_expr(), l, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                +bp1 : BoundPredOut <- bo_pred(o1)
                o2 : BindOut <- bind_node(f, BMPred{}, P.dummy_expr(), r, Nil{}, Nil{}, scope, outer, bpo_specs(bp1), "", "", Nil{}, Nil{})
                +bp2 : BoundPredOut <- bo_pred(o2)
                return BOPred{BoundPredOut{bpred_or(bpo_pred(bp1), bpo_pred(bp2)), bpo_specs(bp2)}}
            case P.IsNull{e, inv}:
              do L.Checked<BindOut>:
                o : BindOut <- bind_node(f, BMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                +bo : BoundExprOut <- bo_expr(o)
                return BOPred{BoundPredOut{BIsNull{beo_expr(bo), inv}, beo_specs(bo)}}
            case P.CmpExpr{+l, +op, +r}:
              bind_pick(is_rawnum(l),
                _ => do L.Checked<BindOut>:
                  o2 : BindOut <- bind_node(f, BMExpr{}, r, P.Always{True{}}, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                  +bo2 : BoundExprOut <- bo_expr(o2)
                  l2 : P.Expr <- coerce_expr_if_rawnum(l, beo_kind(bo2))
                  o1 : BindOut <- bind_node(f, BMExpr{}, l2, P.Always{True{}}, Nil{}, Nil{}, scope, outer, beo_specs(bo2), "", "", Nil{}, Nil{})
                  +bo1 : BoundExprOut <- bo_expr(o1)
                  _ : Unit <- check_comparable(beo_kind(bo1), beo_kind(bo2))
                  return BOPred{BoundPredOut{BCmp{beo_expr(bo1), op, beo_expr(bo2)}, beo_specs(bo1)}},
                _ => do L.Checked<BindOut>:
                  o1 : BindOut <- bind_node(f, BMExpr{}, l, P.Always{True{}}, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                  +bo1 : BoundExprOut <- bo_expr(o1)
                  r2 : P.Expr <- coerce_expr_if_rawnum(r, beo_kind(bo1))
                  o2 : BindOut <- bind_node(f, BMExpr{}, r2, P.Always{True{}}, Nil{}, Nil{}, scope, outer, beo_specs(bo1), "", "", Nil{}, Nil{})
                  +bo2 : BoundExprOut <- bo_expr(o2)
                  _ : Unit <- check_comparable(beo_kind(bo1), beo_kind(bo2))
                  return BOPred{BoundPredOut{BCmp{beo_expr(bo1), op, beo_expr(bo2)}, beo_specs(bo2)}})
            case P.LikePred{e, pat, esc_opt, ci, inv}:
              do L.Checked<BindOut>:
                o1 : BindOut <- bind_node(f, BMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                +bo1 : BoundExprOut <- bo_expr(o1)
                _ : Unit <- check_varchar_or_null(beo_kind(bo1), "LIKE expects a VARCHAR expression")
                o2 : BindOut <- bind_node(f, BMExpr{}, pat, P.Always{True{}}, Nil{}, Nil{}, scope, outer, beo_specs(bo1), "", "", Nil{}, Nil{})
                +bo2 : BoundExprOut <- bo_expr(o2)
                _ : Unit <- check_varchar_or_null(beo_kind(bo2), "LIKE pattern must be VARCHAR")
                +er : EscResult <- bind_opt_esc(esc_opt,
                  ee => do L.Checked<BoundExprOut>:
                    oe : BindOut <- bind_node(f, BMExpr{}, ee, P.Always{True{}}, Nil{}, Nil{}, scope, outer, beo_specs(bo2), "", "", Nil{}, Nil{})
                    bo_expr(oe), beo_specs(bo2))
                return BOPred{BoundPredOut{BLike{beo_expr(bo1), beo_expr(bo2), escr_esc(er), ci, inv}, escr_specs(er)}}
            case P.InList{e, items, inv}:
              do L.Checked<BindOut>:
                o1 : BindOut <- bind_node(f, BMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                +bo1 : BoundExprOut <- bo_expr(o1)
                +o2 : BindOut <- bind_node(f, BMInList{}, P.dummy_expr(), P.Always{True{}}, Nil{}, items, scope, outer, beo_specs(bo1), beo_kind(bo1), "", Nil{}, Nil{})
                bes : List<&2, BExpr> <- bo_exprs(o2)
                return BOPred{BoundPredOut{BInExprs{beo_expr(bo1), bes, inv}, bo_exprs_specs(o2)}}
            case P.InValues{e, vals, ek, inv}:
              do L.Checked<BindOut>:
                o1 : BindOut <- bind_node(f, BMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                +bo1 : BoundExprOut <- bo_expr(o1)
                _ : Unit <- check_comparable(beo_kind(bo1), ek)
                return BOPred{BoundPredOut{BInCells{beo_expr(bo1), vals, inv}, beo_specs(bo1)}}
            case P.BetweenPred{e, lo, hi, inv}:
              do L.Checked<BindOut>:
                o1 : BindOut <- bind_node(f, BMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                +bo1 : BoundExprOut <- bo_expr(o1)
                lo2 : P.Expr <- coerce_expr_if_rawnum(lo, beo_kind(bo1))
                o2 : BindOut <- bind_node(f, BMExpr{}, lo2, P.Always{True{}}, Nil{}, Nil{}, scope, outer, beo_specs(bo1), "", "", Nil{}, Nil{})
                +bo2 : BoundExprOut <- bo_expr(o2)
                _ : Unit <- check_comparable(beo_kind(bo1), beo_kind(bo2))
                hi2 : P.Expr <- coerce_expr_if_rawnum(hi, beo_kind(bo1))
                o3 : BindOut <- bind_node(f, BMExpr{}, hi2, P.Always{True{}}, Nil{}, Nil{}, scope, outer, beo_specs(bo2), "", "", Nil{}, Nil{})
                +bo3 : BoundExprOut <- bo_expr(o3)
                _ : Unit <- check_comparable(beo_kind(bo1), beo_kind(bo3))
                return BOPred{BoundPredOut{BBetween{beo_expr(bo1), beo_expr(bo2), beo_expr(bo3), inv}, beo_specs(bo3)}}
            case P.InSubquery{_, _, _}: L.error(BindOut, "unresolved IN subquery")
            case P.ExistsSubquery{_, _}: L.error(BindOut, "unresolved EXISTS subquery")
        case BMCaseSearched{}:
          match brs:
            case Nil{}: Done{BOBranches{List.reverse(&2, BCaseBranch, b_acc), kind_hint, specs}}
            case P.WhenPred{cond, res} <> rest:
              do L.Checked<BindOut>:
                o1 : BindOut <- bind_node(f, BMPred{}, P.dummy_expr(), cond, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                +bp : BoundPredOut <- bo_pred(o1)
                o2 : BindOut <- bind_node(f, BMExpr{}, res, P.Always{True{}}, Nil{}, Nil{}, scope, outer, bpo_specs(bp), "", "", Nil{}, Nil{})
                +br : BoundExprOut <- bo_expr(o2)
                mk : String <- V.merge(kind_hint, beo_kind(br))
                bind_node(f, BMCaseSearched{}, P.dummy_expr(), P.Always{True{}}, rest, Nil{}, scope, outer, beo_specs(br), mk, "", BWhenPred{bpo_pred(bp), beo_expr(br)} <> b_acc, Nil{})
            case _: L.error(BindOut, "unexpected branch in searched CASE")
        case BMCaseSimple{}:
          match brs:
            case Nil{}: Done{BOBranches{List.reverse(&2, BCaseBranch, b_acc), kind_hint2, specs}}
            case P.WhenVal{val, res} <> rest:
              do L.Checked<BindOut>:
                v2 : P.Expr <- coerce_expr_if_rawnum(val, kind_hint)
                o1 : BindOut <- bind_node(f, BMExpr{}, v2, P.Always{True{}}, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                +bv : BoundExprOut <- bo_expr(o1)
                _ : Unit <- check_comparable(kind_hint, beo_kind(bv))
                o2 : BindOut <- bind_node(f, BMExpr{}, res, P.Always{True{}}, Nil{}, Nil{}, scope, outer, beo_specs(bv), "", "", Nil{}, Nil{})
                +br : BoundExprOut <- bo_expr(o2)
                mk : String <- V.merge(kind_hint2, beo_kind(br))
                bind_node(f, BMCaseSimple{}, P.dummy_expr(), P.Always{True{}}, rest, Nil{}, scope, outer, beo_specs(br), kind_hint, mk, BWhenVal{beo_expr(bv), beo_expr(br)} <> b_acc, Nil{})
            case _: L.error(BindOut, "unexpected branch in simple CASE")
        case BMInList{}:
          match es:
            case Nil{}: Done{BOExprs{List.reverse(&2, BExpr, e_acc), kind_hint, specs}}
            case h <> t:
              do L.Checked<BindOut>:
                h2 : P.Expr <- coerce_expr_if_rawnum(h, kind_hint)
                o : BindOut <- bind_node(f, BMExpr{}, h2, P.Always{True{}}, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
                +bo : BoundExprOut <- bo_expr(o)
                _ : Unit <- check_comparable(kind_hint, beo_kind(bo))
                bind_node(f, BMInList{}, P.dummy_expr(), P.Always{True{}}, Nil{}, t, scope, outer, beo_specs(bo), kind_hint, "", Nil{}, beo_expr(bo) <> e_acc)

def bind_expr_scoped(e: P.Expr, scope: Scope, outer: Maybe<&2, Scope>, specs: List<&2, AggSpec>) -> L.Checked(BoundExprOut):
  do L.Checked<BoundExprOut>:
    o : BindOut <- bind_node(512n, BMExpr{}, e, P.Always{True{}}, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
    bo_expr(o)

def bind_pred_scoped(p: P.Pred, scope: Scope, outer: Maybe<&2, Scope>, specs: List<&2, AggSpec>) -> L.Checked(BoundPredOut):
  do L.Checked<BoundPredOut>:
    o : BindOut <- bind_node(512n, BMPred{}, P.dummy_expr(), p, Nil{}, Nil{}, scope, outer, specs, "", "", Nil{}, Nil{})
    bo_pred(o)

# --- Unified Fuel-Bounded Evaluator for BExpr & BPred ---

type EvalOut is Data:
  EOCell{cell: T.Cell}
  EOTri{tri: Tri}

def eo_cell(o: EvalOut) -> L.Checked(T.Cell):
  match o:
    case EOCell{c}: Done{c}
    case _: L.error(T.Cell, "internal expression eval error")

def eo_tri(o: EvalOut) -> L.Checked(Tri):
  match o:
    case EOTri{t}: Done{t}
    case _: L.error(Tri, "internal predicate eval error")

def eval_like_with_esc(t: String, p: String, esc_cell: Maybe<&2, T.Cell>, ci: Bool, inv: Bool) -> L.Checked(Tri):
  match esc_cell:
    case None{}:
      do L.Checked<Tri>:
        hit : Bool <- sql_like(t, p, None{}, ci)
        return tri_from_bool(Bool.xor(hit, inv))
    case Some{T.Null{}}: Done{TriUnknown{}}
    case Some{T.Utf8{es}}:
      do L.Checked<Tri>:
        hit : Bool <- sql_like(t, p, Some{es}, ci)
        return tri_from_bool(Bool.xor(hit, inv))
    case _: L.error(Tri, "ESCAPE must evaluate to VARCHAR")

def eval_like_cells(tc: T.Cell, pc: T.Cell, esc_cell: Maybe<&2, T.Cell>, ci: Bool, inv: Bool) -> L.Checked(Tri):
  match tc pc:
    case T.Null{} _: Done{TriUnknown{}}
    case _ T.Null{}: Done{TriUnknown{}}
    case T.Utf8{t} T.Utf8{p}: eval_like_with_esc(t, p, esc_cell, ci, inv)
    case _ _: L.error(Tri, "LIKE expects VARCHAR operands")

def in_cells_step(next: Tri, more: Tri -> L.Checked(Tri)) -> L.Checked(Tri):
  match next:
    case TriTrue{}: Done{TriTrue{}}
    case other: more(other)

def eval_in_cells_go(vals: List<&2, T.Cell>, +lhs: T.Cell, acc: Tri) -> L.Checked(Tri):
  match vals:
    case Nil{}: Done{acc}
    case v <> rest:
      do L.Checked<Tri>:
        t : Tri <- compare3(lhs, v, P.Equal{})
        in_cells_step(tri_or(acc, t), next => eval_in_cells_go(rest, lhs, next))

def eval_in_cells(lhs: T.Cell, vals: List<&2, T.Cell>, inv: Bool) -> L.Checked(Tri):
  do L.Checked<Tri>:
    +t : Tri <- eval_in_cells_go(vals, lhs, TriFalse{})
    return Bool.pick(Tri, inv, tri_not(t), t)

def eval_is_null_cell(c: T.Cell, inv: Bool) -> Tri:
  match c:
    case T.Null{}: tri_from_bool(Bool.not(inv))
    case _: tri_from_bool(inv)

def eval_and_step(t1: Tri, more: Tri -> L.Checked(EvalOut)) -> L.Checked(EvalOut):
  match t1:
    case TriFalse{}: Done{EOTri{TriFalse{}}}
    case other: more(other)

def eval_or_step(t1: Tri, more: Tri -> L.Checked(EvalOut)) -> L.Checked(EvalOut):
  match t1:
    case TriTrue{}: Done{EOTri{TriTrue{}}}
    case other: more(other)

def eval_like_esc_opt(esc_opt: Maybe<&2, BExpr>, c1: T.Cell, c2: T.Cell, ci: Bool, inv: Bool, eval_e: BExpr -> L.Checked(EvalOut)) -> L.Checked(EvalOut):
  match esc_opt:
    case None{}:
      do L.Checked<EvalOut>:
        t : Tri <- eval_like_cells(c1, c2, None{}, ci, inv)
        return EOTri{t}
    case Some{ee}:
      do L.Checked<EvalOut>:
        o3 : EvalOut <- eval_e(ee)
        c3 : T.Cell <- eo_cell(o3)
        t : Tri <- eval_like_cells(c1, c2, Some{c3}, ci, inv)
        return EOTri{t}

def eval_case_hit(tc: Tri, on_hit: Unit -> L.Checked(EvalOut), on_miss: Unit -> L.Checked(EvalOut)) -> L.Checked(EvalOut):
  match tc:
    case TriTrue{}: on_hit(Unit{})
    case _: on_miss(Unit{})

def eval_fb_opt(fb: Maybe<&2, BExpr>, eval_e: BExpr -> L.Checked(EvalOut)) -> L.Checked(EvalOut):
  match fb:
    case None{}: Done{EOCell{T.Null{}}}
    case Some{fe}: eval_e(fe)

def eval_in_step(next: Tri, more: Tri -> L.Checked(EvalOut)) -> L.Checked(EvalOut):
  match next:
    case TriTrue{}: Done{EOTri{TriTrue{}}}
    case other: more(other)

def tri_to_cell(t: Tri) -> T.Cell:
  match t:
    case TriTrue{}: T.Boolean{True{}}
    case TriFalse{}: T.Boolean{False{}}
    case TriUnknown{}: T.Null{}

type EvalMode is Data:
  EMExpr{}
  EMPred{}
  EMCaseSearched{}
  EMCaseSimple{}
  EMInExprs{}

def eval_node(fuel: Nat, mode: EvalMode, be: BExpr, bp: BPred, brs: List<&2, BCaseBranch>, fb: Maybe<&2, BExpr>,
    es: List<&2, BExpr>, +cell_arg: T.Cell, tri_arg: Tri, +row: List<&2, T.Cell>, +outer_row: List<&2, T.Cell>, +aggs: List<&2, T.Cell>) -> L.Checked(EvalOut):
  match fuel:
    case 0n: L.error(EvalOut, "SQL expression exceeds evaluation depth limit")
    case Succ{+f}:
      match mode:
        case EMExpr{}:
          match be:
            case BAt{i}:
              do L.Checked<EvalOut>:
                c : T.Cell <- at(row, i)
                return EOCell{c}
            case BOuter{i}:
              do L.Checked<EvalOut>:
                c : T.Cell <- at(outer_row, i)
                return EOCell{c}
            case BAgg{s}:
              do L.Checked<EvalOut>:
                c : T.Cell <- at(aggs, s)
                return EOCell{c}
            case BFixed{c}: Done{EOCell{c}}
            case BCaseSearched{branches, fallback}:
              eval_node(f, EMCaseSearched{}, BFixed{T.Null{}}, BAlways{TriTrue{}}, branches, fallback, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
            case BCaseSimple{subj, branches, fallback}:
              do L.Checked<EvalOut>:
                os : EvalOut <- eval_node(f, EMExpr{}, subj, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                sc : T.Cell <- eo_cell(os)
                eval_node(f, EMCaseSimple{}, BFixed{T.Null{}}, BAlways{TriTrue{}}, branches, fallback, Nil{}, sc, TriFalse{}, row, outer_row, aggs)
            case BPredVal{p}:
              do L.Checked<EvalOut>:
                op : EvalOut <- eval_node(f, EMPred{}, BFixed{T.Null{}}, p, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                t : Tri <- eo_tri(op)
                return EOCell{tri_to_cell(t)}
        case EMPred{}:
          match bp:
            case BAlways{t}: Done{EOTri{t}}
            case BNot{inner}:
              do L.Checked<EvalOut>:
                o : EvalOut <- eval_node(f, EMPred{}, BFixed{T.Null{}}, inner, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                t : Tri <- eo_tri(o)
                return EOTri{tri_not(t)}
            case BBoth{l, r}:
              do L.Checked<EvalOut>:
                o1 : EvalOut <- eval_node(f, EMPred{}, BFixed{T.Null{}}, l, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                t1 : Tri <- eo_tri(o1)
                eval_and_step(t1, other => do L.Checked<EvalOut>:
                  o2 : EvalOut <- eval_node(f, EMPred{}, BFixed{T.Null{}}, r, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                  t2 : Tri <- eo_tri(o2)
                  return EOTri{tri_and(other, t2)})
            case BEither{l, r}:
              do L.Checked<EvalOut>:
                o1 : EvalOut <- eval_node(f, EMPred{}, BFixed{T.Null{}}, l, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                t1 : Tri <- eo_tri(o1)
                eval_or_step(t1, other => do L.Checked<EvalOut>:
                  o2 : EvalOut <- eval_node(f, EMPred{}, BFixed{T.Null{}}, r, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                  t2 : Tri <- eo_tri(o2)
                  return EOTri{tri_or(other, t2)})
            case BIsNull{e, inv}:
              do L.Checked<EvalOut>:
                o : EvalOut <- eval_node(f, EMExpr{}, e, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                c : T.Cell <- eo_cell(o)
                return EOTri{eval_is_null_cell(c, inv)}
            case BCmp{l, op, r}:
              do L.Checked<EvalOut>:
                o1 : EvalOut <- eval_node(f, EMExpr{}, l, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                c1 : T.Cell <- eo_cell(o1)
                o2 : EvalOut <- eval_node(f, EMExpr{}, r, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                c2 : T.Cell <- eo_cell(o2)
                t : Tri <- compare3(c1, c2, op)
                return EOTri{t}
            case BLike{e, pat, esc_opt, ci, inv}:
              do L.Checked<EvalOut>:
                o1 : EvalOut <- eval_node(f, EMExpr{}, e, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                c1 : T.Cell <- eo_cell(o1)
                o2 : EvalOut <- eval_node(f, EMExpr{}, pat, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                c2 : T.Cell <- eo_cell(o2)
                eval_like_esc_opt(esc_opt, c1, c2, ci, inv, ee => eval_node(f, EMExpr{}, ee, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs))
            case BInExprs{e, items, inv}:
              do L.Checked<EvalOut>:
                o1 : EvalOut <- eval_node(f, EMExpr{}, e, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                c1 : T.Cell <- eo_cell(o1)
                o2 : EvalOut <- eval_node(f, EMInExprs{}, BFixed{T.Null{}}, BAlways{TriTrue{}}, Nil{}, None{}, items, c1, TriFalse{}, row, outer_row, aggs)
                +t : Tri <- eo_tri(o2)
                return EOTri{Bool.pick(Tri, inv, tri_not(t), t)}
            case BInCells{e, vals, inv}:
              do L.Checked<EvalOut>:
                o1 : EvalOut <- eval_node(f, EMExpr{}, e, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                c1 : T.Cell <- eo_cell(o1)
                t : Tri <- eval_in_cells(c1, vals, inv)
                return EOTri{t}
            case BBetween{e, lo, hi, inv}:
              do L.Checked<EvalOut>:
                o1 : EvalOut <- eval_node(f, EMExpr{}, e, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                +c1 : T.Cell <- eo_cell(o1)
                o2 : EvalOut <- eval_node(f, EMExpr{}, lo, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                c2 : T.Cell <- eo_cell(o2)
                o3 : EvalOut <- eval_node(f, EMExpr{}, hi, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                c3 : T.Cell <- eo_cell(o3)
                t1 : Tri <- compare3(c1, c2, P.AtLeast{})
                t2 : Tri <- compare3(c1, c3, P.AtMost{})
                +both : Tri = tri_and(t1, t2)
                return EOTri{Bool.pick(Tri, inv, tri_not(both), both)}
        case EMCaseSearched{}:
          match brs:
            case Nil{}: eval_fb_opt(fb, fe => eval_node(f, EMExpr{}, fe, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs))
            case BWhenPred{cond, res} <> rest:
              do L.Checked<EvalOut>:
                oc : EvalOut <- eval_node(f, EMPred{}, BFixed{T.Null{}}, cond, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                tc : Tri <- eo_tri(oc)
                eval_case_hit(tc,
                  _ => eval_node(f, EMExpr{}, res, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs),
                  _ => eval_node(f, EMCaseSearched{}, BFixed{T.Null{}}, BAlways{TriTrue{}}, rest, fb, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs))
            case _: L.error(EvalOut, "unexpected branch in searched CASE")
        case EMCaseSimple{}:
          match brs:
            case Nil{}: eval_fb_opt(fb, fe => eval_node(f, EMExpr{}, fe, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs))
            case BWhenVal{val, res} <> rest:
              do L.Checked<EvalOut>:
                ov : EvalOut <- eval_node(f, EMExpr{}, val, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                vc : T.Cell <- eo_cell(ov)
                tc : Tri <- compare3(cell_arg, vc, P.Equal{})
                eval_case_hit(tc,
                  _ => eval_node(f, EMExpr{}, res, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs),
                  _ => eval_node(f, EMCaseSimple{}, BFixed{T.Null{}}, BAlways{TriTrue{}}, rest, fb, Nil{}, cell_arg, TriFalse{}, row, outer_row, aggs))
            case _: L.error(EvalOut, "unexpected branch in simple CASE")
        case EMInExprs{}:
          match es:
            case Nil{}: Done{EOTri{tri_arg}}
            case h <> t:
              do L.Checked<EvalOut>:
                oh : EvalOut <- eval_node(f, EMExpr{}, h, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
                vc : T.Cell <- eo_cell(oh)
                tc : Tri <- compare3(cell_arg, vc, P.Equal{})
                eval_in_step(tri_or(tri_arg, tc), other => eval_node(f, EMInExprs{}, BFixed{T.Null{}}, BAlways{TriTrue{}}, Nil{}, None{}, t, cell_arg, other, row, outer_row, aggs))

def eval_bexpr(be: BExpr, row: List<&2, T.Cell>, outer_row: List<&2, T.Cell>, aggs: List<&2, T.Cell>) -> L.Checked(T.Cell):
  do L.Checked<T.Cell>:
    o : EvalOut <- eval_node(512n, EMExpr{}, be, BAlways{TriTrue{}}, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
    eo_cell(o)

def eval_bpred_tri(bp: BPred, row: List<&2, T.Cell>, outer_row: List<&2, T.Cell>, aggs: List<&2, T.Cell>) -> L.Checked(Tri):
  do L.Checked<Tri>:
    o : EvalOut <- eval_node(512n, EMPred{}, BFixed{T.Null{}}, bp, Nil{}, None{}, Nil{}, T.Null{}, TriFalse{}, row, outer_row, aggs)
    eo_tri(o)

def eval_bpred(bp: BPred, row: List<&2, T.Cell>, outer_row: List<&2, T.Cell>, aggs: List<&2, T.Cell>) -> L.Checked(Bool):
  do L.Checked<Bool>:
    t : Tri <- eval_bpred_tri(bp, row, outer_row, aggs)
    return tri_is_true(t)

# --- 128-bit Aggregate Accumulators (shared across ungrouped & grouped + HAVING) ---

type SumState is Data:
  EmptySum{}
  Accum{a: U32, b: U32, c: U32, d: U32}

type Carry is Data:
  Carry{word: U32, carry: U32}

def add_word(+left: U32, right: U32, carry: U32) -> Carry:
  +pair = U32.add(left, right)
  +sum = U32.add(pair, carry)
  Carry{sum, Bool.to_u32(U32.is_lt(pair, left) || U32.is_lt(sum, pair))}

def sum_high(upper: Carry, a: U32, +sign: U32, c: U32, d: U32) -> SumState:
  Carry{b, carry} = upper
  Accum{U32.add(U32.add(a, sign), carry), b, c, d}

def sum_middle(middle: Carry, a: U32, b: U32, +sign: U32, d: U32) -> SumState:
  Carry{c, carry} = middle
  sum_high(add_word(b, sign, carry), a, sign, c, d)

def sum_low(low: Carry, a: U32, b: U32, c: U32, hi: U32, sign: U32) -> SumState:
  Carry{d, carry} = low
  sum_middle(add_word(c, hi, carry), a, b, sign, d)

def add(old: SumState, value: T.Cell) -> L.Checked(SumState):
  match old value:
    case acc T.Null{}: Done{acc}
    case EmptySum{} T.Signed{+hi, lo}:
      +sign = U32.sub(0, U32.shrn(hi, 31n))
      Done{Accum{sign, sign, hi, lo}}
    case Accum{a, b, c, d} T.Signed{+hi, lo}:
      Done{sum_low(add_word(d, lo, 0), a, b, c, hi, U32.sub(0, U32.shrn(hi, 31n)))}
    case EmptySum{} T.Unsigned{hi, lo}: Done{Accum{0, 0, hi, lo}}
    case Accum{a, b, c, d} T.Unsigned{hi, lo}: Done{sum_low(add_word(d, lo, 0), a, b, c, hi, 0)}
    case _ _: L.error(SumState, "non-integer value in SUM")

def finish(sum: SumState) -> L.Checked(T.Cell):
  match sum:
    case EmptySum{}: Done{T.Null{}}
    case Accum{a, b, +c, d}:
      +sign = U32.sub(0, U32.shrn(c, 31n))
      P.expect(T.Cell, U32.is_eq(a, sign) && U32.is_eq(b, sign), T.Signed{c, d}, "SUM exceeds BIGINT")

def present(value: T.Cell) -> U32:
  match value:
    case T.Null{}: 0
    case _: 1

type AggAcc is Data:
  AccCountRows{hi: U32, lo: U32}
  AccCountAt{index: Nat, hi: U32, lo: U32}
  AccSumAt{index: Nat, state: SumState}

def init_spec_one(spec: AggSpec) -> AggAcc:
  match spec:
    case AggCountRows{}: AccCountRows{0, 0}
    case AggCountAt{i}: AccCountAt{i, 0, 0}
    case AggSumAt{i}: AccSumAt{i, EmptySum{}}

def init_agg_specs(specs: List<&2, AggSpec>) -> List<&2, AggAcc>:
  match specs:
    case Nil{}: Nil{}
    case s <> rest: init_spec_one(s) <> init_agg_specs(rest)

def step_count_at(index: Nat, hi: U32, +lo: U32, value: T.Cell) -> AggAcc:
  +next = U32.add(lo, present(value))
  AccCountAt{index, U32.add(hi, Bool.to_u32(U32.is_lt(next, lo))), next}

def step_count_rows(hi: U32, +lo: U32) -> AggAcc:
  +next = U32.add(lo, 1)
  AccCountRows{U32.add(hi, Bool.to_u32(U32.is_lt(next, lo))), next}

def step_agg_one(acc: AggAcc, row: List<&2, T.Cell>) -> L.Checked(AggAcc):
  match acc:
    case AccCountRows{hi, lo}: Done{step_count_rows(hi, lo)}
    case AccCountAt{+i, hi, lo}:
      do L.Checked<AggAcc>:
        value : T.Cell <- at(row, i)
        return step_count_at(i, hi, lo, value)
    case AccSumAt{+i, state}:
      do L.Checked<AggAcc>:
        value : T.Cell <- at(row, i)
        next : SumState <- add(state, value)
        return AccSumAt{i, next}

def step_aggs(accs: List<&2, AggAcc>, +row: List<&2, T.Cell>) -> L.Checked(List<&2, AggAcc>):
  match accs:
    case Nil{}: Done{Nil{}}
    case a <> rest:
      do L.Checked<List<&2, AggAcc>>:
        next : AggAcc <- step_agg_one(a, row)
        more : List<&2, AggAcc> <- step_aggs(rest, row)
        return next <> more

def finish_agg_one(acc: AggAcc) -> L.Checked(T.Cell):
  match acc:
    case AccCountRows{hi, lo}: Done{T.Signed{hi, lo}}
    case AccCountAt{_, hi, lo}: Done{T.Signed{hi, lo}}
    case AccSumAt{_, state}: finish(state)

def finish_aggs(accs: List<&2, AggAcc>) -> L.Checked(List<&2, T.Cell>):
  match accs:
    case Nil{}: Done{Nil{}}
    case a <> rest:
      do L.Checked<List<&2, T.Cell>>:
        c : T.Cell <- finish_agg_one(a)
        more : List<&2, T.Cell> <- finish_aggs(rest)
        return c <> more

def fold_aggs(rows: T.Rows, accs: List<&2, AggAcc>) -> L.Checked(List<&2, T.Cell>):
  match rows:
    case Nil{}: finish_aggs(accs)
    case row <> rest:
      do L.Checked<List<&2, T.Cell>>:
        next : List<&2, AggAcc> <- step_aggs(accs, row)
        fold_aggs(rest, next)

# --- GROUP BY / Aggregate Validation ---

def nat_in_list(xs: List<&2, Nat>, +target: Nat) -> Bool:
  match xs:
    case Nil{}: False{}
    case h <> t: Nat.is_eq(h, target) || nat_in_list(t, target)

def check_opt_bexpr(opt: Maybe<&2, BExpr>, check: BExpr -> Bool) -> Bool:
  match opt:
    case None{}: True{}
    case Some{e}: check(e)

# Validate that every BAt{i} inside a bound expr/pred is in allowed_keys.
type KeyMode is Data:
  KMExpr{}
  KMPred{}
  KMBranches{}
  KMExprs{}

def check_keys_node(fuel: Nat, mode: KeyMode, be: BExpr, bp: BPred, brs: List<&2, BCaseBranch>, es: List<&2, BExpr>, +allowed: List<&2, Nat>) -> Bool:
  match fuel:
    case 0n: False{}
    case Succ{+f}:
      match mode:
        case KMExpr{}:
          match be:
            case BAt{i}: nat_in_list(allowed, i)
            case BOuter{_}: True{}
            case BAgg{_}: True{}
            case BFixed{_}: True{}
            case BCaseSearched{branches, fb}:
              check_keys_node(f, KMBranches{}, BFixed{T.Null{}}, BAlways{TriTrue{}}, branches, Nil{}, allowed)
                && check_opt_bexpr(fb, fe => check_keys_node(f, KMExpr{}, fe, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed))
            case BCaseSimple{subj, branches, fb}:
              check_keys_node(f, KMExpr{}, subj, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)
                && check_keys_node(f, KMBranches{}, BFixed{T.Null{}}, BAlways{TriTrue{}}, branches, Nil{}, allowed)
                && check_opt_bexpr(fb, fe => check_keys_node(f, KMExpr{}, fe, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed))
            case BPredVal{p}: check_keys_node(f, KMPred{}, BFixed{T.Null{}}, p, Nil{}, Nil{}, allowed)
        case KMPred{}:
          match bp:
            case BAlways{_}: True{}
            case BNot{p}: check_keys_node(f, KMPred{}, BFixed{T.Null{}}, p, Nil{}, Nil{}, allowed)
            case BBoth{l, r}:
              check_keys_node(f, KMPred{}, BFixed{T.Null{}}, l, Nil{}, Nil{}, allowed)
                && check_keys_node(f, KMPred{}, BFixed{T.Null{}}, r, Nil{}, Nil{}, allowed)
            case BEither{l, r}:
              check_keys_node(f, KMPred{}, BFixed{T.Null{}}, l, Nil{}, Nil{}, allowed)
                && check_keys_node(f, KMPred{}, BFixed{T.Null{}}, r, Nil{}, Nil{}, allowed)
            case BIsNull{e, _}: check_keys_node(f, KMExpr{}, e, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)
            case BCmp{l, _, r}:
              check_keys_node(f, KMExpr{}, l, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)
                && check_keys_node(f, KMExpr{}, r, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)
            case BLike{e, pat, esc_opt, _, _}:
              check_keys_node(f, KMExpr{}, e, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)
                && check_keys_node(f, KMExpr{}, pat, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)
                && check_opt_bexpr(esc_opt, ee => check_keys_node(f, KMExpr{}, ee, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed))
            case BInExprs{e, items, _}:
              check_keys_node(f, KMExpr{}, e, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)
                && check_keys_node(f, KMExprs{}, BFixed{T.Null{}}, BAlways{TriTrue{}}, Nil{}, items, allowed)
            case BInCells{e, _, _}: check_keys_node(f, KMExpr{}, e, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)
            case BBetween{e, lo, hi, _}:
              check_keys_node(f, KMExpr{}, e, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)
                && check_keys_node(f, KMExpr{}, lo, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)
                && check_keys_node(f, KMExpr{}, hi, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)
        case KMBranches{}:
          match brs:
            case Nil{}: True{}
            case BWhenPred{c, r} <> rest:
              check_keys_node(f, KMPred{}, BFixed{T.Null{}}, c, Nil{}, Nil{}, allowed)
                && check_keys_node(f, KMExpr{}, r, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)
                && check_keys_node(f, KMBranches{}, BFixed{T.Null{}}, BAlways{TriTrue{}}, rest, Nil{}, allowed)
            case BWhenVal{v, r} <> rest:
              check_keys_node(f, KMExpr{}, v, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)
                && check_keys_node(f, KMExpr{}, r, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)
                && check_keys_node(f, KMBranches{}, BFixed{T.Null{}}, BAlways{TriTrue{}}, rest, Nil{}, allowed)
        case KMExprs{}:
          match es:
            case Nil{}: True{}
            case h <> t:
              check_keys_node(f, KMExpr{}, h, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)
                && check_keys_node(f, KMExprs{}, BFixed{T.Null{}}, BAlways{TriTrue{}}, Nil{}, t, allowed)

def valid_bexpr_keys(be: BExpr, allowed: List<&2, Nat>) -> Bool:
  check_keys_node(512n, KMExpr{}, be, BAlways{TriTrue{}}, Nil{}, Nil{}, allowed)

def valid_bpred_keys(bp: BPred, allowed: List<&2, Nat>) -> Bool:
  check_keys_node(512n, KMPred{}, BFixed{T.Null{}}, bp, Nil{}, Nil{}, allowed)

# --- Select Projection & Binding ---

type Output is Data:
  Out{source: BExpr, col: ScopeCol}

type ProjResult is Data:
  ProjResult{out: Output, specs: List<&2, AggSpec>}

type SelectPlan is Data:
  SelectPlan{outputs: List<&2, Output>, specs: List<&2, AggSpec>}

def output_scope(outputs: List<&2, Output>) -> Scope:
  match outputs:
    case Nil{}: Nil{}
    case Out{_, sc} <> rest: sc <> output_scope(rest)

def output_columns(outputs: List<&2, Output>) -> List<&2, T.Column>:
  match outputs:
    case Nil{}: Nil{}
    case Out{_, ScopeCol{_, c}} <> rest: c <> output_columns(rest)

def valid_outputs_keys(outputs: List<&2, Output>, +allowed: List<&2, Nat>) -> Bool:
  match outputs:
    case Nil{}: True{}
    case Out{be, _} <> rest: valid_bexpr_keys(be, allowed) && valid_outputs_keys(rest, allowed)

def expand_all_scope(scope: Scope, +index: Nat) -> List<&2, Output>:
  match scope:
    case Nil{}: Nil{}
    case sc <> rest: Out{BAt{index}, sc} <> expand_all_scope(rest, 1n+index)

def expand_table_scope(scope: Scope, +upper_tbl: String, +index: Nat, +acc: List<&2, Output>) -> L.Checked(List<&2, Output>):
  match scope:
    case Nil{}:
      match acc:
        case Nil{}: L.error(List<&2, Output>, "unknown table qualifier in table.*")
        case xs: Done{List.reverse(&2, Output, xs)}
    case ScopeCol{+q, +c} <> rest:
      hit = qual_matches(q, upper_tbl)
      next_acc = Bool.pick(List<&2, Output>, hit, Out{BAt{index}, ScopeCol{q, c}} <> acc, acc)
      expand_table_scope(rest, upper_tbl, 1n+index, next_acc)

def qual_for_alias(alias_opt: Maybe<&2, String>, old_qual: Maybe<&2, String>) -> Maybe<&2, String>:
  match alias_opt:
    case Some{_}: None{}
    case None{}: old_qual

def finish_proj_cast(cast_opt: Maybe<&2, String>, be: BExpr, old_kind: String, final_name: String, final_qual: Maybe<&2, String>, specs: List<&2, AggSpec>) -> L.Checked(ProjResult):
  match cast_opt:
    case None{}: Done{ProjResult{Out{be, ScopeCol{final_qual, T.Column{final_name, old_kind}}}, specs}}
    case Some{+typ}:
      P.expect(ProjResult, cast_allowed(old_kind, typ),
        ProjResult{Out{be, ScopeCol{final_qual, T.Column{final_name, typ}}}, specs}, "unsupported SQL cast")

def bind_proj_item(it: P.Item, scope: Scope, outer: Maybe<&2, Scope>, specs: List<&2, AggSpec>) -> L.Checked(ProjResult):
  P.Item{e, +alias_opt, cast_opt} = it
  do L.Checked<ProjResult>:
    +bo : BoundExprOut <- bind_expr_scoped(e, scope, outer, specs)
    final_name : String = Maybe.default(&2, String, alias_opt, beo_label(bo))
    final_qual : Maybe<&2, String> = qual_for_alias(alias_opt, beo_qual(bo))
    finish_proj_cast(cast_opt, beo_expr(bo), beo_kind(bo), final_name, final_qual, beo_specs(bo))

def pr_out(pr: ProjResult) -> Output:
  ProjResult{o, _} = pr
  o

def pr_specs(pr: ProjResult) -> List<&2, AggSpec>:
  ProjResult{_, sp} = pr
  sp

def bind_select_items_go(sitems: List<&2, P.SelectItem>, +scope: Scope, +outer: Maybe<&2, Scope>, specs: List<&2, AggSpec>, acc: List<&2, Output>) -> L.Checked(SelectPlan):
  match sitems:
    case Nil{}: Done{SelectPlan{List.reverse(&2, Output, acc), specs}}
    case P.SelectStar{} <> rest:
      bind_select_items_go(rest, scope, outer, specs, List.reverse.go(&2, Output, expand_all_scope(scope, 0n), acc))
    case P.SelectTableStar{tbl} <> rest:
      do L.Checked<SelectPlan>:
        cols : List<&2, Output> <- expand_table_scope(scope, String.to_upper(tbl), 0n, Nil{})
        bind_select_items_go(rest, scope, outer, specs, List.reverse.go(&2, Output, cols, acc))
    case P.SelectProj{it} <> rest:
      do L.Checked<SelectPlan>:
        +pr : ProjResult <- bind_proj_item(it, scope, outer, specs)
        bind_select_items_go(rest, scope, outer, pr_specs(pr), pr_out(pr) <> acc)

def bind_select_items(sitems: List<&2, P.SelectItem>, scope: Scope, outer: Maybe<&2, Scope>) -> L.Checked(SelectPlan):
  bind_select_items_go(sitems, scope, outer, Nil{}, Nil{})

def eval_outputs_row(outputs: List<&2, Output>, +row: List<&2, T.Cell>, +outer_row: List<&2, T.Cell>, +aggs: List<&2, T.Cell>) -> L.Checked(List<&2, T.Cell>):
  match outputs:
    case Nil{}: Done{Nil{}}
    case Out{be, _} <> rest:
      do L.Checked<List<&2, T.Cell>>:
        c : T.Cell <- eval_bexpr(be, row, outer_row, aggs)
        tail : List<&2, T.Cell> <- eval_outputs_row(rest, row, outer_row, aggs)
        return c <> tail

def project_rows_scoped(rows: T.Rows, +outputs: List<&2, Output>, +outer_row: List<&2, T.Cell>, acc: T.Rows) -> L.Checked(T.Rows):
  match rows:
    case Nil{}: Done{List.reverse(&2, List<&2, T.Cell>, acc)}
    case row <> rest:
      do L.Checked<T.Rows>:
        r : List<&2, T.Cell> <- eval_outputs_row(outputs, row, outer_row, Nil{})
        project_rows_scoped(rest, outputs, outer_row, r <> acc)

def has_agg_specs(specs: List<&2, AggSpec>) -> Bool:
  Bool.not(List.is_empty(&2, AggSpec, specs))

# --- Catalog Compatibility Helpers (used by catalog_rows.bend) ---

def bind_item_scalar(it: P.Item, cols: List<&2, T.Column>) -> L.Checked(Output):
  do L.Checked<Output>:
    +pr : ProjResult <- bind_proj_item(it, scope_from_cols(cols, None{}), None{}, Nil{})
    P.expect(Output, Bool.not(has_agg_specs(pr_specs(pr))), pr_out(pr), "SET requires a scalar value")

def eval_scalar_out(out: Output, row: List<&2, T.Cell>) -> L.Checked(T.Cell):
  Out{be, _} = out
  eval_bexpr(be, row, Nil{}, Nil{})
