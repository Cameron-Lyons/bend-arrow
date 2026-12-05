import Base
import ./table.bend as T
import ./file_bytes.bend as F

# Pure table constraint definitions, constraint validation, and incremental WAL
# delta operations shared by catalog.bend and store_codec.bend.

type TableConstraints is Data:
  TableConstraints{
    not_null: List<&2, Bool>,
    defaults: List<&2, Maybe<&2, T.Cell>>,
    unique_keys: List<&2, List<&2, Nat>>,
    primary_key: Maybe<&2, List<&2, Nat>>
  }

type TableMeta is Data:
  TableMeta{name: String, constraints: TableConstraints}

def MetaList() -> Data:
  List<&2, TableMeta>

type CellPatch is Data:
  CellPatch{col_index: U32, value: T.Cell}

type RowPatch is Data:
  RowPatch{row_index: U32, patches: List<&2, CellPatch>}

type DeltaOp is Data:
  DeltaCreate{name: String, columns: List<&2, T.Column>, constraints: TableConstraints, rows: T.Rows}
  DeltaDrop{name: String}
  DeltaInsert{name: String, rows: T.Rows}
  DeltaDelete{name: String, row_indices: List<&2, U32>}
  DeltaUpdate{name: String, patches: List<&2, RowPatch>}

def Deltas() -> Data:
  List<&2, DeltaOp>

def empty_bools(cols: List<&2, T.Column>) -> List<&2, Bool>:
  match cols:
    case Nil{}: Nil{}
    case _ <> rest: False{} <> empty_bools(rest)

def empty_defaults(cols: List<&2, T.Column>) -> List<&2, Maybe<&2, T.Cell>>:
  match cols:
    case Nil{}: Nil{}
    case _ <> rest: None{} <> empty_defaults(rest)

def empty_constraints(+cols: List<&2, T.Column>) -> TableConstraints:
  TableConstraints{empty_bools(cols), empty_defaults(cols), Nil{}, None{}}

def has_any_bool(bs: List<&2, Bool>) -> Bool:
  match bs:
    case Nil{}: False{}
    case True{} <> _: True{}
    case False{} <> rest: has_any_bool(rest)

def has_any_default(ds: List<&2, Maybe<&2, T.Cell>>) -> Bool:
  match ds:
    case Nil{}: False{}
    case Some{_} <> _: True{}
    case None{} <> rest: has_any_default(rest)

def is_trivial_constraints(c: TableConstraints) -> Bool:
  TableConstraints{nn, ds, uks, pk} = c
  Bool.not(has_any_bool(nn)) && Bool.not(has_any_default(ds))
    && List.is_empty(&2, List<&2, Nat>, uks)
    && Maybe.is_none(&2, List<&2, Nat>, pk)

def find_meta_upper(metas: MetaList, +upper: String) -> Maybe<&2, TableConstraints>:
  match metas:
    case Nil{}: None{}
    case TableMeta{name, c} <> rest:
      Bool.pick(Maybe<&2, TableConstraints>, String.eq(String.to_upper(name), upper), Some{c}, find_meta_upper(rest, upper))

def get_constraints(metas: MetaList, name: String, cols: List<&2, T.Column>) -> TableConstraints:
  Maybe.default(&2, TableConstraints, find_meta_upper(metas, String.to_upper(name)), empty_constraints(cols))

def drop_meta_step(drop: Bool, entry: TableMeta, tail: MetaList) -> MetaList:
  match drop:
    case True{}: tail
    case False{}: entry <> tail

def drop_meta_upper(metas: MetaList, +upper: String) -> MetaList:
  match metas:
    case Nil{}: Nil{}
    case TableMeta{+name, c} <> rest:
      drop_meta_step(String.eq(String.to_upper(name), upper), TableMeta{name, c}, drop_meta_upper(rest, upper))

def set_meta(metas: MetaList, +name: String, c: TableConstraints) -> MetaList:
  TableMeta{name, c} <> drop_meta_upper(metas, String.to_upper(name))

# --- Cell total order for UNIQUE / PRIMARY KEY duplicate detection ---

def then_cmp(first: Cmp, next: Unit -> Cmp) -> Cmp:
  match first:
    case EQ{}: next(Unit{})
    case other: other

def u32_list_cmp(xs: List<&2, U32>, ys: List<&2, U32>) -> Cmp:
  match xs ys:
    case Nil{} Nil{}: EQ{}
    case Nil{} _: LT{}
    case _ Nil{}: GT{}
    case x <> xt y <> yt: then_cmp(U32.cmp(x, y), _ => u32_list_cmp(xt, yt))

def cmp_u64(+ah: U32, al: U32, +bh: U32, bl: U32) -> Cmp:
  Bool.pick(Cmp, U32.is_eq(ah, bh), U32.cmp(al, bl), U32.cmp(ah, bh))

def cmp_i64(+ah: U32, al: U32, +bh: U32, bl: U32) -> Cmp:
  Bool.pick(Cmp, U32.is_eq(ah, bh), U32.cmp(al, bl), U32.cmp(U32.xor(ah, 2147483648), U32.xor(bh, 2147483648)))

def cmp_u128(a: U32, b: U32, c: U32, d: U32, w: U32, x: U32, y: U32, z: U32) -> Cmp:
  then_cmp(cmp_u64(a, b, w, x), _ => cmp_u64(c, d, y, z))

def f64_is_nan(+hi: U32, lo: U32) -> Bool:
  U32.is_eq(U32.and(hi, 2146435072), 2146435072) && (U32.is_ne(U32.and(hi, 1048575), 0) || U32.is_ne(lo, 0))

def nan_cmp(a: Bool, b: Bool, normal: Cmp) -> Cmp:
  match a b:
    case True{} True{}: EQ{}
    case True{} False{}: GT{}
    case False{} True{}: LT{}
    case _ _: normal

def cmp_f64(+ah: U32, +al: U32, +bh: U32, +bl: U32) -> Cmp:
  an = f64_is_nan(ah, al)
  bn = f64_is_nan(bh, bl)
  zeros = U32.is_zero(U32.or(U32.and(U32.or(ah, bh), 2147483647), U32.or(al, bl)))
  +am = Bool.pick(U32, U32.is_ge(ah, 2147483648), 4294967295, 2147483648)
  +bm = Bool.pick(U32, U32.is_ge(bh, 2147483648), 4294967295, 2147483648)
  ordered = cmp_u64(U32.xor(ah, am), U32.xor(al, U32.sub(0, U32.shrn(ah, 31n))), U32.xor(bh, bm), U32.xor(bl, U32.sub(0, U32.shrn(bh, 31n))))
  nan_cmp(an, bn, Bool.pick(Cmp, zeros, EQ{}, ordered))

def cmp_f32(+a: F32, +b: F32) -> Cmp:
  ordinary = Bool.pick(Cmp, F32.is_eq(a, b), EQ{}, Bool.pick(Cmp, F32.is_lt(a, b), LT{}, GT{}))
  nan_cmp(F32.is_ne(a, a), F32.is_ne(b, b), ordinary)

def cell_tag(c: T.Cell) -> U32:
  match c:
    case T.Null{}: 0
    case T.Boolean{_}: 1
    case T.Signed{_, _}: 2
    case T.Unsigned{_, _}: 3
    case T.WideSigned{_, _, _, _}: 4
    case T.WideUnsigned{_, _, _, _}: 5
    case T.Float{_}: 6
    case T.Double{_, _}: 7
    case T.Utf8{_}: 8
    case T.Bytes{_}: 9
    case T.Date32{_}: 10
    case T.Timestamp{_, _}: 11
    case T.Decimal128{_, _, _, _}: 12
    case T.ListVal{_}: 13
    case T.StructVal{_}: 14
    case T.MapVal{_}: 15

def cmp_bool_b(x: Bool, b: T.Cell) -> Cmp:
  match b:
    case T.Boolean{y}: Bool.cmp(x, y)
    case _: EQ{}

def cmp_signed_b(ah: U32, al: U32, b: T.Cell) -> Cmp:
  match b:
    case T.Signed{bh, bl}: cmp_i64(ah, al, bh, bl)
    case _: EQ{}

def cmp_unsigned_b(ah: U32, al: U32, b: T.Cell) -> Cmp:
  match b:
    case T.Unsigned{bh, bl}: cmp_u64(ah, al, bh, bl)
    case _: EQ{}

def cmp_wsigned_b(a1: U32, a2: U32, a3: U32, a4: U32, b: T.Cell) -> Cmp:
  match b:
    case T.WideSigned{b1, b2, b3, b4}: cmp_u128(U32.xor(a1, 2147483648), a2, a3, a4, U32.xor(b1, 2147483648), b2, b3, b4)
    case _: EQ{}

def cmp_wunsigned_b(a1: U32, a2: U32, a3: U32, a4: U32, b: T.Cell) -> Cmp:
  match b:
    case T.WideUnsigned{b1, b2, b3, b4}: cmp_u128(a1, a2, a3, a4, b1, b2, b3, b4)
    case _: EQ{}

def cmp_float_b(x: F32, b: T.Cell) -> Cmp:
  match b:
    case T.Float{y}: cmp_f32(x, y)
    case _: EQ{}

def cmp_double_b(ah: U32, al: U32, b: T.Cell) -> Cmp:
  match b:
    case T.Double{bh, bl}: cmp_f64(ah, al, bh, bl)
    case _: EQ{}

def cmp_utf8_b(x: String, b: T.Cell) -> Cmp:
  match b:
    case T.Utf8{y}: String.order(x, y)
    case _: EQ{}

def cmp_bytes_b(x: List<&2, U32>, b: T.Cell) -> Cmp:
  match b:
    case T.Bytes{y}: u32_list_cmp(x, y)
    case _: EQ{}

def cmp_date32_b(x: U32, b: T.Cell) -> Cmp:
  match b:
    case T.Date32{y}: U32.cmp(U32.xor(x, 2147483648), U32.xor(y, 2147483648))
    case _: EQ{}

def cmp_ts_b(ah: U32, al: U32, b: T.Cell) -> Cmp:
  match b:
    case T.Timestamp{bh, bl}: cmp_i64(ah, al, bh, bl)
    case _: EQ{}

def cmp_dec128_b(a1: U32, a2: U32, a3: U32, a4: U32, b: T.Cell) -> Cmp:
  match b:
    case T.Decimal128{b1, b2, b3, b4}: cmp_u128(U32.xor(a1, 2147483648), a2, a3, a4, U32.xor(b1, 2147483648), b2, b3, b4)
    case _: EQ{}

def cell_cmp_same(a: T.Cell, b: T.Cell) -> Cmp:
  match a:
    case T.Null{}: EQ{}
    case T.Boolean{x}: cmp_bool_b(x, b)
    case T.Signed{ah, al}: cmp_signed_b(ah, al, b)
    case T.Unsigned{ah, al}: cmp_unsigned_b(ah, al, b)
    case T.WideSigned{a1, a2, a3, a4}: cmp_wsigned_b(a1, a2, a3, a4, b)
    case T.WideUnsigned{a1, a2, a3, a4}: cmp_wunsigned_b(a1, a2, a3, a4, b)
    case T.Float{x}: cmp_float_b(x, b)
    case T.Double{ah, al}: cmp_double_b(ah, al, b)
    case T.Utf8{x}: cmp_utf8_b(x, b)
    case T.Bytes{x}: cmp_bytes_b(x, b)
    case T.Date32{x}: cmp_date32_b(x, b)
    case T.Timestamp{ah, al}: cmp_ts_b(ah, al, b)
    case T.Decimal128{a1, a2, a3, a4}: cmp_dec128_b(a1, a2, a3, a4, b)
    case _: EQ{}

def cell_cmp(+a: T.Cell, +b: T.Cell) -> Cmp:
  then_cmp(U32.cmp(cell_tag(a), cell_tag(b)), _ => cell_cmp_same(a, b))

def tuple_cmp(xs: List<&2, T.Cell>, ys: List<&2, T.Cell>) -> Cmp:
  match xs ys:
    case Nil{} Nil{}: EQ{}
    case Nil{} _: LT{}
    case _ Nil{}: GT{}
    case x <> xt y <> yt: then_cmp(cell_cmp(x, y), _ => tuple_cmp(xt, yt))

def tuple_le(xs: List<&2, T.Cell>, ys: List<&2, T.Cell>) -> Bool:
  Cmp.is_le(tuple_cmp(xs, ys))

# --- Constraint checking ---

def not_null_fail(cols: List<&2, T.Column>) -> F.Outcome(Unit):
  match cols:
    case T.Column{name, _} <> _: Fail{(T.err_inval(), "NOT NULL constraint failed: " ++ name)}
    case Nil{}: Fail{(T.err_inval(), "NOT NULL constraint failed")}

def tail_cols(cols: List<&2, T.Column>) -> List<&2, T.Column>:
  match cols:
    case _ <> ct: ct
    case Nil{}: Nil{}

def check_not_null_cell(req: Bool, cell: T.Cell, cols: List<&2, T.Column>) -> F.Outcome(Unit):
  match req cell:
    case True{} T.Null{}: not_null_fail(cols)
    case _ _: Done{Unit{}}

def check_not_null_row(nn: List<&2, Bool>, row: List<&2, T.Cell>, +cols: List<&2, T.Column>) -> F.Outcome(Unit):
  match nn row:
    case Nil{} Nil{}: Done{Unit{}}
    case req <> nnt c <> rt:
      do Result<&1, &1, U32 & String, Unit>:
        _ : Unit <- check_not_null_cell(req, c, cols)
        check_not_null_row(nnt, rt, tail_cols(cols))
    case _ _: Fail{(T.err_inval(), "row width disagrees with table constraints")}

def check_not_null_rows(rows: T.Rows, +nn: List<&2, Bool>, +cols: List<&2, T.Column>) -> F.Outcome(Unit):
  match rows:
    case Nil{}: Done{Unit{}}
    case r <> rest:
      do Result<&1, &1, U32 & String, Unit>:
        _ : Unit <- check_not_null_row(nn, r, cols)
        check_not_null_rows(rest, nn, cols)

def cell_at(row: List<&2, T.Cell>, idx: Nat) -> Maybe<&2, T.Cell>:
  match row idx:
    case c <> _ 0n: Some{c}
    case _ <> rest 1n+k: cell_at(rest, k)
    case Nil{} _: None{}

def prepend_key_cell(c: T.Cell, rest: Maybe<&2, List<&2, T.Cell>>) -> Maybe<&2, List<&2, T.Cell>>:
  match rest:
    case None{}: None{}
    case Some{tail}: Some{c <> tail}

def extract_key_cell(got: Maybe<&2, T.Cell>, more: Unit -> Maybe<&2, List<&2, T.Cell>>) -> Maybe<&2, List<&2, T.Cell>>:
  match got:
    case None{}: None{}
    case Some{T.Null{}}: None{}
    case Some{c}: prepend_key_cell(c, more(Unit{}))

# Returns None if any column in the key is NULL (SQL UNIQUE treats NULLs as distinct).
def extract_key(key_cols: List<&2, Nat>, +row: List<&2, T.Cell>) -> Maybe<&2, List<&2, T.Cell>>:
  match key_cols:
    case Nil{}: Some{Nil{}}
    case idx <> rest: extract_key_cell(cell_at(row, idx), _ => extract_key(rest, row))

def cons_maybe_key(m: Maybe<&2, List<&2, T.Cell>>, acc: List<&2, List<&2, T.Cell>>) -> List<&2, List<&2, T.Cell>>:
  match m:
    case None{}: acc
    case Some{k}: k <> acc

def collect_keys(rows: T.Rows, +key_cols: List<&2, Nat>, acc: List<&2, List<&2, T.Cell>>) -> List<&2, List<&2, T.Cell>>:
  match rows:
    case Nil{}: acc
    case r <> rest: collect_keys(rest, key_cols, cons_maybe_key(extract_key(key_cols, r), acc))

def has_dup_sorted(sorted: List<&2, List<&2, T.Cell>>) -> Bool:
  match sorted:
    case Nil{}: False{}
    case _ <> Nil{}: False{}
    case a <> +b <> rest:
      Cmp.is_eq(tuple_cmp(a, b)) || has_dup_sorted(b <> rest)

def dup_outcome(has_dup: Bool, msg: String) -> F.Outcome(Unit):
  match has_dup:
    case True{}: Fail{(T.err_inval(), msg)}
    case False{}: Done{Unit{}}

def check_unique_one(key_cols: List<&2, Nat>, rows: T.Rows, msg: String) -> F.Outcome(Unit):
  sorted = List.sort(~List<&2, T.Cell>, ~tuple_le, collect_keys(rows, key_cols, Nil{}))
  dup_outcome(has_dup_sorted(sorted), msg)

def check_unique_all(keys: List<&2, List<&2, Nat>>, +rows: T.Rows) -> F.Outcome(Unit):
  match keys:
    case Nil{}: Done{Unit{}}
    case k <> rest:
      do Result<&1, &1, U32 & String, Unit>:
        _ : Unit <- check_unique_one(k, rows, "UNIQUE or PRIMARY KEY constraint failed")
        check_unique_all(rest, rows)

def check_pk(pk: Maybe<&2, List<&2, Nat>>, rows: T.Rows) -> F.Outcome(Unit):
  match pk:
    case None{}: Done{Unit{}}
    case Some{pk_cols}: check_unique_one(pk_cols, rows, "PRIMARY KEY constraint failed: duplicate key")

def check_constraints(c: TableConstraints, cols: List<&2, T.Column>, +rows: T.Rows) -> F.Outcome(Unit):
  TableConstraints{+nn, _, +uks, pk} = c
  do Result<&1, &1, U32 & String, Unit>:
    _ : Unit <- Bool.pick(F.Outcome(Unit), has_any_bool(nn), check_not_null_rows(rows, nn, cols), Done{Unit{}})
    _ : Unit <- check_pk(pk, rows)
    check_unique_all(uks, rows)

# --- Pure WAL Delta Replay Helpers ---

def patch_row_cell_step(hit: Bool, c: T.Cell, rest: List<&2, T.Cell>, value: T.Cell, more: Unit -> F.Outcome(List<&2, T.Cell>)) -> F.Outcome(List<&2, T.Cell>):
  match hit:
    case True{}: Done{value <> rest}
    case False{}:
      do Result<&1, &1, U32 & String, List<&2, T.Cell>>:
        tail : List<&2, T.Cell> <- more(Unit{})
        return c <> tail

def patch_row_cell(row: List<&2, T.Cell>, +target_col: U32, +cur_col: U32, +value: T.Cell) -> F.Outcome(List<&2, T.Cell>):
  match row:
    case Nil{}: Fail{(T.err_inval(), "WAL update column index out of range")}
    case c <> +rest:
      patch_row_cell_step(U32.is_eq(cur_col, target_col), c, rest, value, _ => patch_row_cell(rest, target_col, U32.inc(cur_col), value))

def apply_cell_patches(patches: List<&2, CellPatch>, row: List<&2, T.Cell>) -> F.Outcome(List<&2, T.Cell>):
  match patches:
    case Nil{}: Done{row}
    case CellPatch{col, val} <> rest:
      do Result<&1, &1, U32 & String, List<&2, T.Cell>>:
        next : List<&2, T.Cell> <- patch_row_cell(row, col, 0, val)
        apply_cell_patches(rest, next)

def patch_cmp_step(cmp: Cmp, r: List<&2, T.Cell>, cps: List<&2, CellPatch>, on_eq: List<&2, T.Cell> -> F.Outcome(T.Rows), on_lt: List<&2, T.Cell> -> F.Outcome(T.Rows)) -> F.Outcome(T.Rows):
  match cmp:
    case EQ{}:
      do Result<&1, &1, U32 & String, T.Rows>:
        updated : List<&2, T.Cell> <- apply_cell_patches(cps, r)
        on_eq(updated)
    case LT{}: on_lt(r)
    case GT{}: Fail{(T.err_inval(), "WAL update row indices out of order")}

# Row patches are sorted by strictly increasing row_index.
# Recursion shrinks on `rows` (every branch consumes one row or terminates).
def apply_row_patches_go(rows: T.Rows, patches: List<&2, RowPatch>, +cur: U32, +acc: T.Rows) -> F.Outcome(T.Rows):
  match rows patches:
    case rest Nil{}: Done{List.reverse.go(&2, List<&2, T.Cell>, acc, rest)}
    case Nil{} _: Fail{(T.err_inval(), "WAL update row index out of range")}
    case r <> +rrest RowPatch{+idx, +cps} <> +prest:
      patch_cmp_step(U32.cmp(cur, idx), r, cps,
        updated => apply_row_patches_go(rrest, prest, U32.inc(cur), updated <> acc),
        kept => apply_row_patches_go(rrest, RowPatch{idx, cps} <> prest, U32.inc(cur), kept <> acc))

def delete_cmp_step(cmp: Cmp, on_eq: Unit -> F.Outcome(T.Rows), on_lt: Unit -> F.Outcome(T.Rows)) -> F.Outcome(T.Rows):
  match cmp:
    case EQ{}: on_eq(Unit{})
    case LT{}: on_lt(Unit{})
    case GT{}: Fail{(T.err_inval(), "WAL delete row indices out of order")}

# Deleted indices are sorted strictly increasing.
# Recursion shrinks on `rows`.
def delete_indices_go(rows: T.Rows, indices: List<&2, U32>, +cur: U32, +acc: T.Rows) -> F.Outcome(T.Rows):
  match rows indices:
    case rest Nil{}: Done{List.reverse.go(&2, List<&2, T.Cell>, acc, rest)}
    case Nil{} _: Fail{(T.err_inval(), "WAL delete row index out of range")}
    case r <> +rrest +idx <> +irest:
      delete_cmp_step(U32.cmp(cur, idx),
        _ => delete_indices_go(rrest, irest, U32.inc(cur), acc),
        _ => delete_indices_go(rrest, idx <> irest, U32.inc(cur), r <> acc))

def append_rows(rows: T.Rows, added: T.Rows) -> T.Rows:
  match added:
    case Nil{}: rows
    case extra: List.reverse.go(&2, List<&2, T.Cell>, List.reverse(&2, List<&2, T.Cell>, rows), extra)
