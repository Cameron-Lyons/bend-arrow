import Base
import ../src/sql.bend as SQL
import ../src/table.bend as T

def assert(ok: Bool, text: String) -> IO(Unit):
  match ok:
    case True{}: IO.pure(Unit, Unit{})
    case False{}: IO.die(Unit, 1, text)

def checked(sql: String) -> IO(T.Table):
  IO.try(T.Table, IO.pure(Result<&1, &1, U32 & String, T.Table>, SQL.query(sql, Nil{})))

def fails(s: String) -> Bool:
  Result.is_fail(&1, &1, U32 & String, T.Table, SQL.query(s, Nil{}))

def col_types_eq(cols: List<&2, T.Column>, want: List<&2, String>) -> Bool:
  match cols want:
    case Nil{} Nil{}: True{}
    case T.Column{_, k} <> ct w <> wt: String.eq(k, w) && col_types_eq(ct, wt)
    case _ _: False{}

def col_names_eq(cols: List<&2, T.Column>, want: List<&2, String>) -> Bool:
  match cols want:
    case Nil{} Nil{}: True{}
    case T.Column{n, _} <> ct w <> wt: String.eq(n, w) && col_names_eq(ct, wt)
    case _ _: False{}

def signed_eq(c: T.Cell, hi: U32, lo: U32) -> Bool:
  match c:
    case T.Signed{h, l}: U32.is_eq(h, hi) && U32.is_eq(l, lo)
    case _: False{}

def is_null_cell(c: T.Cell) -> Bool:
  match c:
    case T.Null{}: True{}
    case _: False{}

def utf8_eq(c: T.Cell, want: String) -> Bool:
  match c:
    case T.Utf8{s}: String.eq(s, want)
    case _: False{}

def aggregate(t: T.Table) -> Bool:
  match t:
    case T.Table{+cols, (a <> b <> Nil{}) <> Nil{}}:
      col_names_eq(cols, ["total", "count(*)"]) && col_types_eq(cols, ["BIGINT", "BIGINT"])
        && signed_eq(a, 0, 19) && signed_eq(b, 0, 3)
    case _: False{}

def ordered(t: T.Table) -> Bool:
  match t:
    case T.Table{_, (a <> Nil{}) <> (b <> Nil{}) <> (c <> Nil{}) <> Nil{}}:
      utf8_eq(a, "Z'β") && utf8_eq(b, "A") && is_null_cell(c)
    case _: False{}

def limits(t: T.Table) -> Bool:
  match t:
    case T.Table{_, (a <> b <> Nil{}) <> Nil{}}:
      signed_eq(a, 2147483648, 0) && signed_eq(b, 2147483647, 4294967295)
    case _: False{}

def empty_sum(t: T.Table) -> Bool:
  match t:
    case T.Table{_, (a <> b <> Nil{}) <> Nil{}}:
      is_null_cell(a) && signed_eq(b, 0, 0)
    case _: False{}

def ordered_real(t: T.Table) -> Bool:
  match t:
    case T.Table{_, (T.Double{h1, l1} <> Nil{}) <> (T.Double{h2, l2} <> Nil{}) <> Nil{}}:
      U32.is_eq(h1, 3219128320) && U32.is_eq(l1, 0) && U32.is_eq(h2, 1072693248) && U32.is_eq(l2, 0)
    case _: False{}

def numeric(t: T.Table) -> Bool:
  match t:
    case T.Table{_, (T.Unsigned{uh, ul} <> T.Float{f} <> T.Double{h1, l1} <> T.Double{h2, l2} <> Nil{}) <> Nil{}}:
      U32.is_eq(uh, 4294967295) && U32.is_eq(ul, 4294967295) && F32.is_eq(f, 2.5)
        && U32.is_eq(h1, 1069128089) && U32.is_eq(l1, 2576980378)
        && U32.is_eq(h2, 2147483648) && U32.is_eq(l2, 0)
    case _: False{}

def cancelled(t: T.Table) -> Bool:
  match t:
    case T.Table{_, (a <> Nil{}) <> Nil{}}: signed_eq(a, 2147483647, 4294967295)
    case _: False{}

def grouped(t: T.Table) -> Bool:
  match t:
    case T.Table{_, (r1 <> v1 <> Nil{}) <> (r2 <> v2 <> Nil{}) <> Nil{}}:
      utf8_eq(r1, "east") && signed_eq(v1, 0, 12) && is_null_cell(r2) && signed_eq(v2, 0, 8)
    case _: False{}

def counts(t: T.Table, non_null: U32, total: U32) -> Bool:
  match t:
    case T.Table{_ <> T.Column{name, kind} <> _ <> Nil{}, (T.Utf8{label} <> T.Signed{0, n} <> T.Signed{0, rows} <> Nil{}) <> Nil{}}:
      String.eq(name, "count(n)") && String.eq(kind, "BIGINT") && String.eq(label, "total") && U32.is_eq(n, non_null) && U32.is_eq(rows, total)
    case _: False{}

def null_types(t: T.Table) -> Bool:
  match t:
    case T.Table{+cols, (a <> b <> Nil{}) <> Nil{}}:
      col_names_eq(cols, ["n", "s"]) && col_types_eq(cols, ["INTEGER", "VARCHAR"])
        && is_null_cell(a) && is_null_cell(b)
    case _: False{}

def two_rows(result: Result<&1, &1, U32 & String, T.Table>) -> Bool:
  match result:
    case Done{T.Table{_, (a <> Nil{}) <> Nil{}}}: signed_eq(a, 0, 2)
    case _: False{}

def unsigned_predicate() -> Bool:
  table : T.Table = T.Table{[T.Column{"v", "UTINYINT"}], [[T.Unsigned{0, 0}], [T.Unsigned{0, 255}], [T.Null{}]]}
  two_rows(SQL.query("SELECT count(*) FROM bytes WHERE v < 256 AND v > -1", [SQL.Entry{"bytes", table}]))

def check_predicates_and_counts() -> IO(Unit):
  do IO<Unit>:
    paired : T.Table <- checked("select 'total', count(n), count(*) from (values (null), (3), (7), (2)) as t(n) where ((n < 5 or n is null) and (n > 2 or n is null))")
    assert(counts(paired, 1, 2), "grouped WHERE or nullable COUNT returned the wrong rows")
    precedence : T.Table <- checked("select 'total', count(n), count(*) from range(4) t(n) where n = 0 or n >= 2 and n < 3")
    assert(counts(precedence, 2, 2), "AND must bind more tightly than OR")
    none : T.Table <- checked("select 'total', count(n), count(*) from range(0) t(n)")
    assert(counts(none, 0, 0), "COUNT or constant projection failed on empty input")
    nulls : T.Table <- checked("select null as n, null::varchar as s")
    assert(null_types(nulls), "untyped or explicitly typed NULL projection lost its type")
    assert(unsigned_predicate(), "unsigned comparison truncated its literal to the column width")
    assert(fails("select count(missing) from range(0)"), "COUNT accepted an unknown column")
    assert(fails("select range, count(*) from range(0)"), "aggregate mixed with an ungrouped column")
    assert(fails("select * from range(0) where true or missing = 1"), "short-circuited WHERE skipped binding")
    assert(fails("select 1 where (true and)"), "missing WHERE operand accepted")
    assert(fails("select 1 where true)"), "unmatched WHERE ')' accepted")
    assert(fails("select 1 where (true"), "unmatched WHERE '(' accepted")
    assert(fails("select 1 where (true) false"), "missing WHERE operator accepted")

def row_ids(rows: T.Rows, expected: List<&2, U32>) -> Bool:
  match rows expected:
    case Nil{} Nil{}: True{}
    case (T.Signed{0, id} <> _) <> tail n <> ns: U32.is_eq(id, n) && row_ids(tail, ns)
    case _ _: False{}

def ordered_ids(table: T.Table, expected: List<&2, U32>) -> Bool:
  T.Table{_, rows} = table
  row_ids(rows, expected)

def ordered_wide(result: Result<&1, &1, U32 & String, T.Table>) -> Bool:
  match result:
    case Done{t}: ordered_ids(t, [4, 3, 1, 2, 5, 6])
    case Fail{_}: False{}

def wide_order() -> Bool:
  +low : T.Cell = T.WideUnsigned{0, 4294967295, 4294967295, 4294967295}
  +high : T.Cell = T.WideUnsigned{2147483648, 0, 0, 0}
  +pos : T.Cell = T.WideSigned{0, 0, 0, 1}
  +neg : T.Cell = T.WideSigned{4294967295, 4294967295, 4294967295, 4294967295}
  cols : List<&2, T.Column> = [T.Column{"id", "INTEGER"}, T.Column{"b", "BLOB"}, T.Column{"s", "HUGEINT"}, T.Column{"u", "UHUGEINT"}]
  rows : T.Rows = [[T.Signed{0, 1}, T.Bytes{[2]}, neg, high],
          [T.Signed{0, 2}, T.Bytes{[2]}, pos, low],
          [T.Signed{0, 3}, T.Bytes{[2]}, neg, low],
          [T.Signed{0, 4}, T.Bytes{[2, 0]}, neg, low],
          [T.Signed{0, 5}, T.Bytes{[]}, pos, high],
          [T.Signed{0, 6}, T.Null{}, neg, high]]
  ordered_wide(SQL.query("select * from w order by b desc, s, u", [SQL.Entry{"w", T.Table{cols, rows}}]))

def projection_cells(actual: List<&2, T.Cell>, expected: List<&2, T.Cell>) -> Bool:
  match actual expected:
    case Nil{} Nil{}: True{}
    case T.Null{} <> xs T.Null{} <> ys: projection_cells(xs, ys)
    case T.Signed{ah, al} <> xs T.Signed{bh, bl} <> ys:
      U32.is_eq(ah, bh) && U32.is_eq(al, bl) && projection_cells(xs, ys)
    case _ _: False{}

def projection_rows(actual: T.Rows, expected: T.Rows) -> Bool:
  match actual expected:
    case Nil{} Nil{}: True{}
    case row <> rows want <> rest: projection_cells(row, want) && projection_rows(rows, rest)
    case _ _: False{}

def grouped_pairs(t: T.Table) -> Bool:
  T.Table{_, rows} = t
  projection_rows(rows,
    [ [T.Signed{0, 1}, T.Null{}, T.Signed{0, 2}],
      [T.Signed{0, 1}, T.Signed{0, 2}, T.Signed{0, 1}],
      [T.Signed{0, 1}, T.Signed{0, 1}, T.Signed{0, 1}],
      [T.Null{}, T.Signed{0, 1}, T.Signed{0, 1}] ])

def check_keys() -> IO(Unit):
  do IO<Unit>:
    ordered : T.Table <- checked("select id, x, y from (values (1,2,null),(2,2,3),(3,null,0),(4,2,3),(5,1,0),(6,2,1)) as t(id,x,y) order by x desc, y asc")
    assert(ordered_ids(ordered, [6, 2, 4, 1, 5, 3]), "ORDER BY tie-breaks, NULL placement or stability failed")
    grouped : T.Table <- checked("select x, y, count(*) as n from (values (1,null),(1,2),(null,1),(1,1),(1,null)) as t(x,y) group by x, y order by x, n desc, y desc")
    assert(grouped_pairs(grouped), "composite GROUP BY lost a key or merged distinct NULL groups")
    assert(wide_order(), "binary or wide integer sort order changed")
    assert(fails("select * from range(0) as t(x) order by x, missing"), "unknown secondary sort key on empty input accepted")
    assert(fails("select x from range(0) as t(x) group by x,"), "trailing comma in GROUP BY accepted")
    assert(fails("select x from range(0) as t(x) group by x desc"), "direction in GROUP BY accepted")
    assert(fails("select c from (values(1,2,3)) as t(a,b,c) group by a,b"), "ungrouped projection accepted")

def check_untyped_values() -> IO(Unit):
  do IO<Unit>:
    result : T.Table <- checked("select n, n::varchar as s from (values (null)) as t(n)")
    assert(null_types(result), "untyped VALUES NULL failed to acquire its output or cast type")
    sums : T.Table <- checked("select sum(n), count(n) from (values (null)) as t(n) where n = 'missing'")
    assert(empty_sum(sums), "all-NULL VALUES column failed comparison or aggregation")

def star_pair(t: T.Table) -> Bool:
  match t:
    case T.Table{_, (a <> b <> Nil{}) <> Nil{}}: signed_eq(a, 0, 1) && signed_eq(b, 0, 2)
    case _: False{}

def int_casts(t: T.Table) -> Bool:
  match t:
    case T.Table{cols, [a, b, c, d] <> Nil{}}:
      col_types_eq(cols, ["BIGINT", "INTEGER", "INTEGER", "INTEGER"])
        && signed_eq(a, 0, 42) && signed_eq(b, 0, 1) && is_null_cell(c) && signed_eq(d, 0, 42)
    case _: False{}

def check_bindings() -> IO(Unit):
  do IO<Unit>:
    assert(fails("select x from (values (1,2)) as t(x,X)"), "ambiguous case-insensitive field accepted")
    assert(fails("select 1 as n, 2 as N order by n"), "ambiguous output alias accepted")
    result : T.Table <- checked("select * from (values(1,2)) as t(x,X)")
    assert(star_pair(result), "star lost positional fields with colliding names")
    grouped : T.Table <- checked("select * from (values (1,2),(1,2)) as t(x,y) group by y,x")
    assert(star_pair(grouped), "grouped star did not expand all positions")
    assert(fails("select * from (values(1,2)) as t(x,y) group by x"), "grouped star accepted an ungrouped column")
    counted : T.Table <- checked("select count(*) from (values(1,2)) as t(x,X)")
    assert(ordered_ids(counted, [1]), "COUNT(*) failed on duplicate field names")
    ages : T.Table = T.Table{[T.Column{"age", "INT"}], [[T.Signed{0, 42}]]}
    cast : T.Table <- IO.try(T.Table, IO.pure(Result<&1, &1, U32 & String, T.Table>, SQL.query("select age::bigint, 1::int, null::int, age::integer from ages", [SQL.Entry{"ages", ages}])))
    assert(int_casts(cast), "INT and INTEGER casts disagree")

def reordered_projection(table: T.Table) -> Bool:
  T.Table{_, rows} = table
  projection_rows(rows,
    [[T.Signed{0, 4}, T.Signed{0, 2}, T.Signed{0, 2}, T.Null{}, T.Signed{0, 1}, T.Signed{0, 3}, T.Signed{0, 4}],
     [T.Signed{0, 8}, T.Null{}, T.Null{}, T.Null{}, T.Signed{0, 5}, T.Signed{0, 7}, T.Signed{0, 8}]])

def sparse_projection(table: T.Table) -> Bool:
  match table:
    case T.Table{+cols, rows}:
      col_names_eq(cols, ["first", "third", "fourth"])
        && col_types_eq(cols, ["INTEGER", "BIGINT", "INTEGER"])
        && projection_rows(rows,
          [[T.Signed{0, 1}, T.Signed{0, 3}, T.Signed{0, 4}],
           [T.Signed{0, 5}, T.Signed{0, 7}, T.Signed{0, 8}]])

def check_projection_and_constants() -> IO(Unit):
  do IO<Unit>:
    reordered : T.Table <- checked("select d::bigint, b, b, null::varchar, a, c, d from (values (1,2,3,4),(5,null,7,8)) as t(a,b,c,d)")
    assert(reordered_projection(reordered), "reordered or repeated projection lost its source position")
    sparse : T.Table <- checked("select a as first, c::bigint as third, d as fourth from (values (1,2,3,4),(5,null,7,8)) as t(a,b,c,d) where (a = 1 or true) and (false or true)")
    assert(sparse_projection(sparse), "sparse projection, aliases, casts or constant WHERE changed rows")
    filtered : T.Table <- checked("select 'total', count(n), count(*) from range(4) as t(n) where (n >= 0 or true) and (n = 0 and false)")
    assert(counts(filtered, 0, 0), "constant false WHERE retained rows")
    assert(fails("select * from range(4) where false and missing = 1"), "constant folding skipped WHERE column binding")
    assert(fails("select * from range(4) where true or (range = 'bad')"), "constant folding skipped WHERE type checking")

def blob_null(t: T.Table) -> Bool:
  match t:
    case T.Table{T.Column{n, k} <> Nil{}, (T.Null{} <> Nil{}) <> Nil{}}:
      String.eq(n, "b") && String.eq(k, "BLOB")
    case _: False{}

def narrow_casts(t: T.Table) -> Bool:
  match t:
    case T.Table{cols, [a, b, c, d, e, f] <> Nil{}}:
      col_types_eq(cols, ["TINYINT", "TINYINT", "SMALLINT", "SMALLINT", "TINYINT", "SMALLINT"])
        && signed_eq(a, 4294967295, 4294967168)
        && signed_eq(b, 0, 127)
        && signed_eq(c, 4294967295, 4294934528)
        && signed_eq(d, 0, 32767)
        && is_null_cell(e)
        && is_null_cell(f)
    case _: False{}

def widened_casts(t: T.Table) -> Bool:
  match t:
    case T.Table{cols, [a, b, c, d, e] <> Nil{}}:
      col_types_eq(cols, ["SMALLINT", "INTEGER", "BIGINT", "INTEGER", "BIGINT"])
        && signed_eq(a, 0, 5)
        && signed_eq(b, 0, 5)
        && signed_eq(c, 0, 5)
        && signed_eq(d, 4294967295, 4294967196)
        && signed_eq(e, 4294967295, 4294967196)
    case _: False{}

def typed_values_table(t: T.Table) -> Bool:
  match t:
    case T.Table{+cols, [a, b, c, T.Unsigned{uh, ul}, T.Float{fv}, f] <> Nil{}}:
      col_names_eq(cols, ["a", "b", "c", "d", "e", "f"])
        && col_types_eq(cols, ["TINYINT", "SMALLINT", "BIGINT", "UTINYINT", "FLOAT", "BLOB"])
        && signed_eq(a, 0, 1)
        && signed_eq(b, 0, 2)
        && signed_eq(c, 0, 3)
        && U32.is_eq(uh, 0) && U32.is_eq(ul, 4)
        && F32.is_eq(fv, 1.5)
        && is_null_cell(f)
    case _: False{}

def check_signed_casts() -> IO(Unit):
  do IO<Unit>:
    bn : T.Table <- checked("SELECT NULL::BLOB AS b")
    assert(blob_null(bn), "NULL::BLOB failed")
    assert(fails("SELECT *"), "SELECT * without FROM accepted")
    assert(fails("SELECT * WHERE true"), "SELECT * WHERE without FROM accepted")
    nc : T.Table <- checked("SELECT -128::TINYINT, 127::TINYINT, -32768::SMALLINT, 32767::SMALLINT, NULL::TINYINT, NULL::SMALLINT")
    assert(narrow_casts(nc), "TINYINT/SMALLINT literal casts failed")
    wc : T.Table <- checked("SELECT a::SMALLINT, a::INTEGER, a::BIGINT, b::INTEGER, b::BIGINT FROM (VALUES (5::TINYINT, -100::SMALLINT)) AS t(a, b)")
    assert(widened_casts(wc), "TINYINT/SMALLINT widening casts failed")

def check_values_and_where_casts() -> IO(Unit):
  do IO<Unit>:
    tv : T.Table <- checked("SELECT * FROM (VALUES (1::TINYINT, 2::SMALLINT, 3::BIGINT, 4::UTINYINT, 1.5::FLOAT, NULL::BLOB)) AS t(a, b, c, d, e, f)")
    assert(typed_values_table(tv), "typed VALUES literals failed")
    w1 : T.Table <- checked("SELECT a FROM (VALUES (1::TINYINT), (2::TINYINT), (3::TINYINT)) AS t(a) WHERE a >= 2::TINYINT AND a < 100::SMALLINT ORDER BY a")
    assert(ordered_ids(w1, [2, 3]), "typed WHERE TINYINT/SMALLINT casts failed")
    w2 : T.Table <- checked("SELECT id FROM (VALUES (1, 1.5::FLOAT), (2, 2.5::FLOAT)) AS t(id, x) WHERE x = 2.5::FLOAT")
    assert(ordered_ids(w2, [2]), "typed WHERE FLOAT cast failed")
    w3 : T.Table <- checked("SELECT id FROM (VALUES (1, 10::UTINYINT), (2, 200::UTINYINT)) AS t(id, u) WHERE u > 50::UTINYINT")
    assert(ordered_ids(w3, [2]), "typed WHERE UTINYINT cast failed")

def check_cast_errors_a() -> IO(Unit):
  do IO<Unit>:
    assert(fails("SELECT 128::TINYINT"), "TINYINT upper overflow accepted")
    assert(fails("SELECT -129::TINYINT"), "TINYINT lower overflow accepted")
    assert(fails("SELECT 32768::SMALLINT"), "SMALLINT upper overflow accepted")
    assert(fails("SELECT -32769::SMALLINT"), "SMALLINT lower overflow accepted")
    assert(fails("SELECT 1.5::TINYINT"), "decimal TINYINT cast accepted")
    assert(fails("SELECT x::TINYINT FROM (VALUES (1)) AS t(x)"), "narrowing INTEGER->TINYINT column cast accepted")

def check_cast_errors_b() -> IO(Unit):
  do IO<Unit>:
    assert(fails("SELECT * FROM (VALUES (128::TINYINT)) AS t(a)"), "overflowing VALUES cast accepted")
    assert(fails("SELECT * FROM (VALUES (1::VARCHAR)) AS t(a)"), "invalid VALUES cast accepted")
    assert(fails("SELECT * FROM (VALUES (1::TINYINT)) AS t(a) WHERE a = 128::TINYINT"), "overflowing WHERE cast accepted")
    assert(fails("SELECT * FROM (VALUES (1.5::FLOAT)) AS t(x) WHERE x = 1.5::DOUBLE"), "mismatched FLOAT/DOUBLE WHERE cast accepted")
    assert(fails("SELECT * FROM range(1048577)"), "range exceeding 1048576 cap accepted")

def check_casts_and_limits() -> IO(Unit):
  do IO<Unit>:
    check_signed_casts()
    check_values_and_where_casts()
    check_cast_errors_a()
    check_cast_errors_b()

def float_from_bits(x: U32) -> F32:
  U32{w} = x
  F32{w}

def query_in(sql: String, env: List<&2, SQL.Entry>) -> IO(T.Table):
  IO.try(T.Table, IO.pure(Result<&1, &1, U32 & String, T.Table>, SQL.query(sql, env)))

def reals_env() -> List<&2, SQL.Entry>:
  # FLOAT bits: -Inf=0xFF800000, +Inf=0x7F800000, qNaN=0x7FC00000.
  # DOUBLE hi/lo: -Inf=(0xFFF00000,0), -0.0=(0x80000000,0), +0.0=(0,0), +Inf=(0x7FF00000,0), qNaN=(0x7FF80000,0).
  f_ninf : T.Cell = T.Float{float_from_bits(4286578688)}
  f_pinf : T.Cell = T.Float{float_from_bits(2139095040)}
  +f_nan : T.Cell = T.Float{float_from_bits(2143289344)}
  d_ninf : T.Cell = T.Double{4293918720, 0}
  d_nzero : T.Cell = T.Double{2147483648, 0}
  d_pzero : T.Cell = T.Double{0, 0}
  d_pinf : T.Cell = T.Double{2146435072, 0}
  +d_nan : T.Cell = T.Double{2146959360, 0}
  cols : List<&2, T.Column> = [T.Column{"id", "INTEGER"}, T.Column{"f", "FLOAT"}, T.Column{"d", "DOUBLE"}]
  rows : T.Rows = [
    [T.Signed{0, 1}, f_nan, d_nan],
    [T.Signed{0, 2}, T.Null{}, T.Null{}],
    [T.Signed{0, 3}, T.Float{1.0}, d_pzero],
    [T.Signed{0, 4}, f_ninf, d_ninf],
    [T.Signed{0, 5}, f_pinf, d_pinf],
    [T.Signed{0, 6}, T.Float{0.0}, d_nzero],
    [T.Signed{0, 7}, f_nan, d_nan]]
  [SQL.Entry{"reals", T.Table{cols, rows}}]

def check_nan_order(+env: List<&2, SQL.Entry>) -> IO(Unit):
  do IO<Unit>:
    f_asc : T.Table <- query_in("SELECT id, f FROM reals ORDER BY f ASC, id ASC", env)
    assert(ordered_ids(f_asc, [4, 6, 3, 5, 1, 7, 2]), "FLOAT NaN ASC ordering changed")
    f_desc : T.Table <- query_in("SELECT id, f FROM reals ORDER BY f DESC, id ASC", env)
    assert(ordered_ids(f_desc, [1, 7, 5, 3, 6, 4, 2]), "FLOAT NaN DESC ordering changed")
    d_asc : T.Table <- query_in("SELECT id, d FROM reals ORDER BY d ASC, id ASC", env)
    assert(ordered_ids(d_asc, [4, 3, 6, 5, 1, 7, 2]), "DOUBLE NaN ASC ordering changed")
    d_desc : T.Table <- query_in("SELECT id, d FROM reals ORDER BY d DESC, id ASC", env)
    assert(ordered_ids(d_desc, [1, 7, 5, 3, 6, 4, 2]), "DOUBLE NaN DESC ordering changed")

def check_nan_filter(+env: List<&2, SQL.Entry>) -> IO(Unit):
  do IO<Unit>:
    # Total-order WHERE: NaN > +Inf > finite; NULL never matches comparison predicates.
    f_gt : T.Table <- query_in("SELECT id FROM reals WHERE f > 1.0 ORDER BY id", env)
    assert(ordered_ids(f_gt, [1, 5, 7]), "FLOAT WHERE > 1.0 did not match +Inf and NaN")
    f_le : T.Table <- query_in("SELECT id FROM reals WHERE f <= 1.0 ORDER BY id", env)
    assert(ordered_ids(f_le, [3, 4, 6]), "FLOAT WHERE <= 1.0 matched +Inf, NaN, or NULL")
    d_gt : T.Table <- query_in("SELECT id FROM reals WHERE d > 0.0 ORDER BY id", env)
    assert(ordered_ids(d_gt, [1, 5, 7]), "DOUBLE WHERE > 0.0 did not match +Inf and NaN")
    d_eq : T.Table <- query_in("SELECT id FROM reals WHERE d = 0.0 ORDER BY id", env)
    assert(ordered_ids(d_eq, [3, 6]), "DOUBLE WHERE = 0.0 did not equate -0.0 and +0.0")
    d_grp : T.Table <- query_in("SELECT count(*) AS n FROM reals GROUP BY d ORDER BY n DESC", env)
    assert(ordered_ids(d_grp, [2, 2, 1, 1, 1]), "DOUBLE GROUP BY did not merge NaN or +-0.0 groups")

def check_nan_order_and_filter() -> IO(Unit):
  +env = reals_env()
  do IO<Unit>:
    check_nan_order(env)
    check_nan_filter(env)

def check_core_queries() -> IO(Unit):
  do IO<Unit>:
    a : T.Table <- checked("select sum(n)::bigint AS total, count(*) from (values (12), (7), (NULL), (2)) as t(n) where n >= 7 OR n is null;")
    assert(aggregate(a), "aggregate or WHERE result changed")
    b : T.Table <- checked("select v AS label from (values ('A'),(NULL),('Z''β')) AS t(v) order by label desc")
    assert(ordered(b), "ORDER BY or SQL string escaping failed")
    c : T.Table <- checked("select -9223372036854775808, 9223372036854775807")
    assert(limits(c), "BIGINT endpoints changed")
    d : T.Table <- checked("select sum(i), count(*) from range(12) t(i) where i < 0")
    assert(empty_sum(d), "aggregates over empty input changed")
    g : T.Table <- checked("select region, sum(n) as amount from (values ('east', 9), (NULL, 8), ('east', 3)) as t(region, n) group by region order by amount desc")
    assert(grouped(g), "grouped aggregates changed")

def check_numeric_and_errors() -> IO(Unit):
  do IO<Unit>:
    r : T.Table <- checked("select r from (values (-0.5), (1.0), (-3.0)) as t(r) where r >= -0.5 order by r")
    assert(ordered_real(r), "DOUBLE comparison or ordering changed")
    n : T.Table <- checked("select 18446744073709551615::ubigint, 2.5::float, 0.1::double, -0.0")
    assert(numeric(n), "numeric literal precision changed")
    assert(fails("select 65536::usmallint"), "unsigned cast overflow accepted")
    z : T.Table <- checked("select sum(n) from (values (9223372036854775807), (1), (-1)) AS t(n)")
    assert(cancelled(z), "SUM overflowed before cancellation")
    assert(fails("select 9223372036854775808"), "out-of-range BIGINT accepted")
    assert(fails("select sum(n) from (values (9223372036854775807),(1)) as t(n)"), "overflowing SUM accepted")
    assert(fails("select missing from range(0) as t(i)"), "unknown column on empty input accepted")
    assert(fails("select * from (values ('a'), (2)) as t(v)"), "incompatible VALUES types accepted")
    assert(fails("select 'unterminated"), "unterminated SQL string accepted")

def double_eq(c: T.Cell, hi: U32, lo: U32) -> Bool:
  match c:
    case T.Double{h, l}: U32.is_eq(h, hi) && U32.is_eq(l, lo)
    case _: False{}

def float_bits_eq(c: T.Cell, want: U32) -> Bool:
  match c:
    case T.Float{f}: U32.is_eq(F32.bits(f), want)
    case _: False{}

def comment_strings(t: T.Table) -> Bool:
  match t:
    case T.Table{_, (a <> b <> Nil{}) <> Nil{}}:
      utf8_eq(a, "-- not a comment") && utf8_eq(b, "/* also not */")
    case _: False{}

def check_comments() -> IO(Unit):
  do IO<Unit>:
    c1 : T.Table <- checked("-- leading line comment\nSELECT 1 -- trailing to EOF")
    assert(ordered_ids(c1, [1]), "line comment failed")
    c2 : T.Table <- checked("/* lead */ SELECT /* mid */ 42 /* tail */")
    assert(ordered_ids(c2, [42]), "block comment failed")
    c3 : T.Table <- checked("SELECT/*adj*/7/**/FROM (VALUES (7)) AS t(x)--eof")
    assert(ordered_ids(c3, [7]), "adjacent block/line comments failed")
    c4 : T.Table <- checked("SELECT /* ** */ 5")
    assert(ordered_ids(c4, [5]), "multi-star block comment failed")
    c5 : T.Table <- checked("SELECT '-- not a comment', '/* also not */'")
    assert(comment_strings(c5), "comments inside string literals were stripped")
    c6 : T.Table <- checked("SELECT \"a--b\" FROM (VALUES (9)) AS t(\"a--b\")")
    assert(ordered_ids(c6, [9]), "comment inside quoted identifier was stripped")
    assert(fails("SELECT /* unterminated"), "unterminated block comment accepted")
    assert(fails("SELECT /* star *"), "unterminated block comment ending with star accepted")
    assert(fails("/* only open"), "bare unterminated block comment accepted")

def sci_row_a(t: T.Table) -> Bool:
  match t:
    case T.Table{cols, [a, b, c, d, e, f] <> Nil{}}:
      col_types_eq(cols, ["DOUBLE", "DOUBLE", "DOUBLE", "DOUBLE", "DOUBLE", "DOUBLE"])
        && double_eq(a, 1090021888, 0)
        && double_eq(b, 1090021888, 0)
        && double_eq(c, 1062769524, 3161095930)
        && double_eq(d, 1087924736, 0)
        && double_eq(e, 1071644672, 0)
        && double_eq(f, 1072693248, 0)
    case _: False{}

def sci_row_b(t: T.Table) -> Bool:
  match t:
    case T.Table{cols, [a, b, c, d, e, f] <> Nil{}}:
      col_types_eq(cols, ["INTEGER", "DOUBLE", "DOUBLE", "DOUBLE", "DOUBLE", "DOUBLE"])
        && signed_eq(a, 0, 1)
        && double_eq(b, 1073217536, 0)
        && double_eq(c, 1083129856, 0)
        && double_eq(d, 3219128320, 0)
        && double_eq(e, 3220176896, 0)
        && double_eq(f, 3210253172, 3161095930)
    case _: False{}

def sci_extremes(t: T.Table) -> Bool:
  match t:
    case T.Table{_, [a, b, c, d, e, f] <> Nil{}}:
      double_eq(a, 0, 1)
        && double_eq(b, 2146435071, 4294967295)
        && double_eq(c, 0, 0)
        && double_eq(d, 2147483648, 0)
        && double_eq(e, 0, 0)
        && double_eq(f, 2147483648, 0)
    case _: False{}

def sci_floats(t: T.Table) -> Bool:
  match t:
    case T.Table{cols, [a, b, c, d, e, f] <> Nil{}}:
      col_types_eq(cols, ["FLOAT", "FLOAT", "FLOAT", "FLOAT", "FLOAT", "FLOAT"])
        && float_bits_eq(a, 1203982336)
        && float_bits_eq(b, 985963430)
        && float_bits_eq(c, 1056964608)
        && float_bits_eq(d, 1065353216)
        && float_bits_eq(e, 1)
        && float_bits_eq(f, 2139095039)
    case _: False{}

def check_scientific_values() -> IO(Unit):
  do IO<Unit>:
    a : T.Table <- checked("SELECT 1e5, 1E5, 1.5e-3, 2.5E+4, .5, 1.")
    assert(sci_row_a(a), "scientific or dot-edge DOUBLE literals mismatch")
    b : T.Table <- checked("SELECT +1, +1.5, +1e3, -.5, -1., -1.5e-3")
    assert(sci_row_b(b), "unary + or negative scientific/dot literals mismatch")
    ex : T.Table <- checked("SELECT 5e-324, 1.7976931348623157e308, 0e99999, -0e5, 1e-400, -1e-400")
    assert(sci_extremes(ex), "extreme subnormal/max/underflow DOUBLE literals mismatch")
    fl : T.Table <- checked("SELECT 1e5::FLOAT, 1.5e-3::FLOAT, .5::FLOAT, 1.::FLOAT, 1.4e-45::FLOAT, 3.4028235e38::FLOAT")
    assert(sci_floats(fl), "scientific or dot-edge FLOAT literals mismatch")

def check_scientific_where() -> IO(Unit):
  do IO<Unit>:
    w1 : T.Table <- checked("SELECT id FROM (VALUES (1, .5), (2, 1.5e-3), (3, 1.), (4, 1e5), (5, +2.5E+4)) AS t(id, x) WHERE x >= 1.5e-3 AND x <= +2.5E+4 ORDER BY id")
    assert(ordered_ids(w1, [1, 2, 3, 5]), "scientific/dot WHERE/VALUES filtering failed")
    w2 : T.Table <- checked("SELECT id FROM (VALUES (1, +1), (2, +2)) AS t(id, n) WHERE n = +2")
    assert(ordered_ids(w2, [2]), "unary + integer WHERE/VALUES failed")
    w3 : T.Table <- checked("SELECT id FROM (VALUES (1, 1.5e-3::FLOAT), (2, 2.5E+4::FLOAT)) AS t(id, x) WHERE x = 1.5e-3")
    assert(ordered_ids(w3, [1]), "scientific FLOAT WHERE comparison failed")
    w4 : T.Table <- checked("SELECT count(*) FROM (VALUES (10::UTINYINT), (200::UTINYINT)) AS t(u) WHERE u < +256 AND u > +50")
    assert(ordered_ids(w4, [1]), "unary + unsigned WHERE comparison failed")

def check_scientific_errors_a() -> IO(Unit):
  do IO<Unit>:
    assert(fails("SELECT 1e"), "malformed 1e accepted")
    assert(fails("SELECT 1E"), "malformed 1E accepted")
    assert(fails("SELECT 1e+"), "malformed 1e+ accepted")
    assert(fails("SELECT 1e-"), "malformed 1e- accepted")
    assert(fails("SELECT 1.5e+"), "malformed 1.5e+ accepted")
    assert(fails("SELECT .5e"), "malformed .5e accepted")
    assert(fails("SELECT 1.e"), "malformed 1.e accepted")
    assert(fails("SELECT 1e--3"), "malformed 1e--3 accepted")

def check_scientific_errors_b() -> IO(Unit):
  do IO<Unit>:
    assert(fails("SELECT 1e400"), "overflowing 1e400 accepted")
    assert(fails("SELECT 1.8e308"), "overflowing 1.8e308 accepted")
    assert(fails("SELECT 1e40::FLOAT"), "overflowing FLOAT 1e40 accepted")
    assert(fails("SELECT 3.5e38::FLOAT"), "overflowing FLOAT 3.5e38 accepted")
    assert(fails("SELECT 1e5::INTEGER"), "scientific INTEGER cast accepted")
    assert(fails("SELECT +. "), "standalone +. accepted")
    assert(fails("SELECT ++1"), "double unary ++ accepted")
    assert(fails("SELECT +'abc'"), "unary + on string accepted")

def check_scientific() -> IO(Unit):
  do IO<Unit>:
    check_scientific_values()
    check_scientific_where()
    check_scientific_errors_a()
    check_scientific_errors_b()

def fails_in(s: String, env: List<&2, SQL.Entry>) -> Bool:
  Result.is_fail(&1, &1, U32 & String, T.Table, SQL.query(s, env))

def sql_env() -> List<&2, SQL.Entry>:
  users : T.Table = T.Table{
    [T.Column{"id", "INTEGER"}, T.Column{"name", "VARCHAR"}, T.Column{"dept", "VARCHAR"}, T.Column{"mgr", "INTEGER"}],
    [
      [T.Signed{0, 1}, T.Utf8{"Alice"}, T.Utf8{"eng"}, T.Null{}],
      [T.Signed{0, 2}, T.Utf8{"Bob"}, T.Utf8{"eng"}, T.Signed{0, 1}],
      [T.Signed{0, 3}, T.Utf8{"Carol"}, T.Utf8{"sales"}, T.Signed{0, 1}],
      [T.Signed{0, 4}, T.Utf8{"Dave"}, T.Utf8{"ops"}, T.Signed{0, 2}]
    ]
  }
  orders : T.Table = T.Table{
    [T.Column{"id", "INTEGER"}, T.Column{"uid", "INTEGER"}, T.Column{"amt", "INTEGER"}, T.Column{"cid", "INTEGER"}],
    [
      [T.Signed{0, 10}, T.Signed{0, 1}, T.Signed{0, 100}, T.Signed{0, 1}],
      [T.Signed{0, 11}, T.Signed{0, 1}, T.Signed{0, 50}, T.Null{}],
      [T.Signed{0, 12}, T.Signed{0, 2}, T.Signed{0, 200}, T.Signed{0, 2}],
      [T.Signed{0, 13}, T.Signed{0, 3}, T.Signed{0, 25}, T.Null{}]
    ]
  }
  coupons : T.Table = T.Table{
    [T.Column{"id", "INTEGER"}, T.Column{"code", "VARCHAR"}],
    [
      [T.Signed{0, 1}, T.Utf8{"SAVE10"}],
      [T.Signed{0, 2}, T.Utf8{"VIP_20%"}]
    ]
  }
  empty_t : T.Table = T.Table{[T.Column{"x", "INTEGER"}], Nil{}}
  [SQL.Entry{"users", users}, SQL.Entry{"orders", orders}, SQL.Entry{"coupons", coupons}, SQL.Entry{"empty_t", empty_t}]

type PairU32 is Data:
  PairU32{a: U32, b: U32}

type PairIdStr is Data:
  PairIdStr{id: U32, text: Maybe<&2, String>}

def pair_rows_eq(rows: T.Rows, want: List<&2, PairU32>) -> Bool:
  match rows want:
    case Nil{} Nil{}: True{}
    case (a <> b <> Nil{}) <> rt PairU32{wa, wb} <> wt:
      signed_eq(a, 0, wa) && signed_eq(b, 0, wb) && pair_rows_eq(rt, wt)
    case _ _: False{}

def str_rows_eq(rows: T.Rows, want: List<&2, Maybe<&2, String>>) -> Bool:
  match rows want:
    case Nil{} Nil{}: True{}
    case (c <> Nil{}) <> rt None{} <> wt: is_null_cell(c) && str_rows_eq(rt, wt)
    case (c <> Nil{}) <> rt Some{s} <> wt: utf8_eq(c, s) && str_rows_eq(rt, wt)
    case _ _: False{}

def table_rows(t: T.Table) -> T.Rows:
  T.Table{_, rs} = t
  rs

def id_str_rows_eq(rows: T.Rows, want: List<&2, PairIdStr>) -> Bool:
  match rows want:
    case Nil{} Nil{}: True{}
    case (a <> b <> Nil{}) <> rt PairIdStr{wa, None{}} <> wt:
      signed_eq(a, 0, wa) && is_null_cell(b) && id_str_rows_eq(rt, wt)
    case (a <> b <> Nil{}) <> rt PairIdStr{wa, Some{s}} <> wt:
      signed_eq(a, 0, wa) && utf8_eq(b, s) && id_str_rows_eq(rt, wt)
    case _ _: False{}

def single_str_null(t: T.Table, want: String) -> Bool:
  match t:
    case T.Table{_, (a <> b <> Nil{}) <> Nil{}}: utf8_eq(a, want) && is_null_cell(b)
    case _: False{}

def single_str_u32(t: T.Table, want_s: String, want_n: U32) -> Bool:
  match t:
    case T.Table{_, (a <> b <> Nil{}) <> Nil{}}: utf8_eq(a, want_s) && signed_eq(b, 0, want_n)
    case _: False{}

def single_null_cell(t: T.Table) -> Bool:
  match t:
    case T.Table{_, (c <> Nil{}) <> Nil{}}: is_null_cell(c)
    case _: False{}

def two_coupons_eq(t: T.Table) -> Bool:
  match t:
    case T.Table{_, (_ <> a <> Nil{}) <> (_ <> b <> Nil{}) <> Nil{}}: utf8_eq(a, "SAVE10") && utf8_eq(b, "VIP_20%")
    case _: False{}

def check_joins() -> IO(Unit):
  +env = sql_env()
  do IO<Unit>:
    # INNER JOIN & bare JOIN + qualified columns + alias
    j1 : T.Table <- query_in("SELECT u.id, o.amt FROM users u INNER JOIN orders o ON u.id = o.uid ORDER BY u.id ASC, o.amt ASC", env)
    assert(pair_rows_eq(table_rows(j1), [PairU32{1, 50}, PairU32{1, 100}, PairU32{2, 200}, PairU32{3, 25}]), "INNER JOIN result mismatch")
    j2 : T.Table <- query_in("SELECT users.id, orders.amt FROM users JOIN orders ON users.id = orders.uid WHERE orders.amt >= 100 ORDER BY users.id ASC", env)
    assert(pair_rows_eq(table_rows(j2), [PairU32{1, 100}, PairU32{2, 200}]), "bare JOIN + WHERE result mismatch")
    # LEFT [OUTER] JOIN with NULL-padding for Dave (id=4, no orders)
    l1 : T.Table <- query_in("SELECT u.name, o.amt FROM users u LEFT JOIN orders o ON u.id = o.uid WHERE u.id = 4", env)
    assert(single_str_null(l1, "Dave"), "LEFT JOIN NULL-padding failed")
    l2 : T.Table <- query_in("SELECT u.id FROM users u LEFT OUTER JOIN orders o ON u.id = o.uid WHERE o.id IS NULL ORDER BY u.id", env)
    assert(ordered_ids(l2, [4]), "LEFT OUTER JOIN anti-join failed")
    # Chained 3-way JOIN (INNER + LEFT)
    c3 : T.Table <- query_in("SELECT o.id, c.code FROM users u INNER JOIN orders o ON u.id = o.uid LEFT JOIN coupons c ON o.cid = c.id WHERE u.id = 1 ORDER BY o.id ASC", env)
    assert(id_str_rows_eq(table_rows(c3), [PairIdStr{10, Some{"SAVE10"}}, PairIdStr{11, None{}}]), "chained 3-way JOIN failed")
    # Self-join with aliases
    sj : T.Table <- query_in("SELECT e.id, m.name FROM users e LEFT JOIN users m ON e.mgr = m.id ORDER BY e.id ASC", env)
    assert(id_str_rows_eq(table_rows(sj), [PairIdStr{1, None{}}, PairIdStr{2, Some{"Alice"}}, PairIdStr{3, Some{"Alice"}}, PairIdStr{4, Some{"Bob"}}]), "self-join with aliases failed")
    # Table-qualified wildcard alias.*
    ws : T.Table <- query_in("SELECT c.* FROM coupons c ORDER BY c.id ASC", env)
    assert(two_coupons_eq(ws), "table.* projection failed")
    # Ambiguity rejection & missing ON rejection
    assert(fails_in("SELECT id FROM users JOIN orders ON users.id = orders.uid", env), "ambiguous unqualified column in JOIN was accepted")
    assert(fails_in("SELECT * FROM users JOIN orders", env), "JOIN without ON was accepted")
    assert(fails_in("SELECT * FROM users u JOIN orders u ON u.id = u.uid", env), "duplicate table alias ambiguity was accepted")

def check_having() -> IO(Unit):
  +env = sql_env()
  do IO<Unit>:
    # GROUP BY + HAVING aggregate
    h1 : T.Table <- query_in("SELECT u.dept, sum(o.amt) AS total FROM users u JOIN orders o ON u.id = o.uid GROUP BY u.dept HAVING sum(o.amt) >= 100", env)
    assert(single_str_u32(h1, "eng", 350), "JOIN + GROUP BY + HAVING SUM failed")
    # HAVING COUNT(*) > 1
    h2 : T.Table <- query_in("SELECT o.uid, count(*) AS cnt FROM orders o GROUP BY o.uid HAVING count(*) > 1", env)
    assert(pair_rows_eq(table_rows(h2), [PairU32{1, 2}]), "HAVING COUNT(*) > 1 failed")
    # HAVING referencing SELECT alias
    h3 : T.Table <- query_in("SELECT o.uid, count(*) AS cnt FROM orders o GROUP BY o.uid HAVING cnt = 2", env)
    assert(pair_rows_eq(table_rows(h3), [PairU32{1, 2}]), "HAVING with SELECT alias failed")
    # Ungrouped aggregate HAVING
    h4 : T.Table <- query_in("SELECT count(*) FROM orders HAVING count(*) > 10", env)
    assert(List.is_empty(&2, List<&2, T.Cell>, table_rows(h4)), "ungrouped HAVING false should yield 0 rows")
    h5 : T.Table <- query_in("SELECT count(*) FROM orders HAVING count(*) = 4", env)
    assert(ordered_ids(h5, [4]), "ungrouped HAVING true failed")
    # Invalid HAVING referencing ungrouped column
    assert(fails_in("SELECT dept, count(*) FROM users GROUP BY dept HAVING id > 1", env), "ungrouped column in HAVING was accepted")

def check_ctes_and_subqueries() -> IO(Unit):
  +env = sql_env()
  do IO<Unit>:
    # Single & chained CTEs + CTE column list + shadowing
    c1 : T.Table <- query_in("WITH big_orders AS (SELECT uid, amt FROM orders WHERE amt >= 100), eng_big AS (SELECT u.id, b.amt FROM users u JOIN big_orders b ON u.id = b.uid WHERE u.dept = 'eng') SELECT id, amt FROM eng_big ORDER BY id ASC", env)
    assert(pair_rows_eq(table_rows(c1), [PairU32{1, 100}, PairU32{2, 200}]), "chained CTEs failed")
    c2 : T.Table <- query_in("WITH renamed(k, label) AS (SELECT id, code FROM coupons) SELECT label FROM renamed WHERE k = 1", env)
    assert(str_rows_eq(table_rows(c2), [Some{"SAVE10"}]), "CTE column renaming failed")
    c3 : T.Table <- query_in("WITH users AS (SELECT 99 AS id) SELECT id FROM users", env)
    assert(ordered_ids(c3, [99]), "CTE shadowing base table failed")
    assert(fails_in("WITH a AS (SELECT 1), a AS (SELECT 2) SELECT * FROM a", env), "duplicate CTE name accepted")
    assert(fails_in("WITH a(x, y) AS (SELECT 1) SELECT * FROM a", env), "CTE column count mismatch accepted")
    # Derived tables
    dt : T.Table <- query_in("SELECT s.uid, s.tot FROM (SELECT uid, sum(amt) AS tot FROM orders GROUP BY uid) AS s WHERE s.tot >= 150 ORDER BY s.uid ASC", env)
    assert(pair_rows_eq(table_rows(dt), [PairU32{1, 150}, PairU32{2, 200}]), "derived table in FROM failed")
    # [NOT] IN (SELECT ...)
    in1 : T.Table <- query_in("SELECT id FROM users WHERE id IN (SELECT uid FROM orders WHERE amt >= 100) ORDER BY id ASC", env)
    assert(ordered_ids(in1, [1, 2]), "IN (SELECT ...) failed")
    in2 : T.Table <- query_in("SELECT id FROM users WHERE id NOT IN (SELECT uid FROM orders) ORDER BY id ASC", env)
    assert(ordered_ids(in2, [4]), "NOT IN (SELECT ...) failed")
    in3 : T.Table <- query_in("SELECT id FROM users WHERE id IN (SELECT x FROM empty_t)", env)
    assert(List.is_empty(&2, List<&2, T.Cell>, table_rows(in3)), "IN (empty subquery) should be empty")
    in4 : T.Table <- query_in("SELECT id FROM users WHERE id NOT IN (SELECT x FROM empty_t) ORDER BY id ASC", env)
    assert(ordered_ids(in4, [1, 2, 3, 4]), "NOT IN (empty subquery) should keep all rows")
    # [NOT] EXISTS (SELECT ...) — uncorrelated & correlated
    ex1 : T.Table <- query_in("SELECT id FROM users WHERE EXISTS (SELECT 1 FROM coupons) ORDER BY id ASC", env)
    assert(ordered_ids(ex1, [1, 2, 3, 4]), "uncorrelated EXISTS failed")
    ex2 : T.Table <- query_in("SELECT id FROM users WHERE EXISTS (SELECT 1 FROM empty_t)", env)
    assert(List.is_empty(&2, List<&2, T.Cell>, table_rows(ex2)), "uncorrelated EXISTS empty failed")
    ex3 : T.Table <- query_in("SELECT u.id FROM users u WHERE EXISTS (SELECT 1 FROM orders o WHERE o.uid = u.id AND o.amt >= 100) ORDER BY u.id ASC", env)
    assert(ordered_ids(ex3, [1, 2]), "correlated EXISTS failed")
    ex4 : T.Table <- query_in("SELECT u.id FROM users u WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.uid = u.id) ORDER BY u.id ASC", env)
    assert(ordered_ids(ex4, [4]), "correlated NOT EXISTS failed")
    # Scalar subqueries in WHERE, SELECT, HAVING (uncorrelated + correlated + 0-row NULL + errors)
    sc1 : T.Table <- query_in("SELECT id FROM orders WHERE amt > (SELECT sum(amt) FROM orders WHERE uid = 3) ORDER BY id ASC", env)
    assert(ordered_ids(sc1, [10, 11, 12]), "scalar subquery in WHERE failed")
    sc2 : T.Table <- query_in("SELECT (SELECT x FROM empty_t) AS v", env)
    assert(single_null_cell(sc2), "0-row scalar subquery should return NULL")
    sc3 : T.Table <- query_in("SELECT u.id, (SELECT count(*) FROM orders o WHERE o.uid = u.id) AS cnt FROM users u ORDER BY u.id ASC", env)
    assert(pair_rows_eq(table_rows(sc3), [PairU32{1, 2}, PairU32{2, 1}, PairU32{3, 1}, PairU32{4, 0}]), "correlated scalar subquery in SELECT failed")
    sc4 : T.Table <- query_in("SELECT uid FROM orders GROUP BY uid HAVING sum(amt) > (SELECT amt FROM orders WHERE id = 10) ORDER BY uid ASC", env)
    assert(ordered_ids(sc4, [1, 2]), "scalar subquery in HAVING failed")
    assert(fails_in("SELECT (SELECT id FROM users)", env), "multi-row scalar subquery accepted")
    assert(fails_in("SELECT (SELECT id, name FROM users WHERE id = 1)", env), "multi-column scalar subquery accepted")

def check_expressions_and_predicates() -> IO(Unit):
  +env = sql_env()
  do IO<Unit>:
    # Searched & simple CASE WHEN ... THEN ... [ELSE ...] END
    cs1 : T.Table <- query_in("SELECT id, CASE WHEN amt >= 150 THEN 'hi' WHEN amt >= 50 THEN 'mid' ELSE 'lo' END AS tier FROM orders ORDER BY id ASC", env)
    assert(id_str_rows_eq(table_rows(cs1), [PairIdStr{10, Some{"mid"}}, PairIdStr{11, Some{"mid"}}, PairIdStr{12, Some{"hi"}}, PairIdStr{13, Some{"lo"}}]), "searched CASE failed")
    cs2 : T.Table <- query_in("SELECT id, CASE dept WHEN 'eng' THEN 'E' WHEN 'sales' THEN 'S' END AS d FROM users ORDER BY id ASC", env)
    assert(id_str_rows_eq(table_rows(cs2), [PairIdStr{1, Some{"E"}}, PairIdStr{2, Some{"E"}}, PairIdStr{3, Some{"S"}}, PairIdStr{4, None{}}]), "simple CASE without ELSE failed")
    cs3 : T.Table <- query_in("SELECT id FROM users WHERE CASE WHEN mgr IS NULL THEN true ELSE mgr = 1 END ORDER BY id ASC", env)
    assert(ordered_ids(cs3, [1, 2, 3]), "CASE inside WHERE failed")
    # LIKE / NOT LIKE / ILIKE / NOT ILIKE + ESCAPE + NULL 3-valued logic
    lk1 : T.Table <- query_in("SELECT id FROM users WHERE name LIKE 'A%' OR name LIKE '_ob' ORDER BY id ASC", env)
    assert(ordered_ids(lk1, [1, 2]), "LIKE with % and _ failed")
    lk2 : T.Table <- query_in("SELECT id FROM users WHERE name ILIKE 'a%' OR name ILIKE '%OL' ORDER BY id ASC", env)
    assert(ordered_ids(lk2, [1, 3]), "ILIKE case-insensitive match failed")
    lk3 : T.Table <- query_in("SELECT id FROM users WHERE name NOT ILIKE '%a%' ORDER BY id ASC", env)
    assert(ordered_ids(lk3, [2]), "NOT ILIKE failed")
    lk4 : T.Table <- query_in("SELECT id FROM coupons WHERE code LIKE 'VIP!_20!%' ESCAPE '!'", env)
    assert(ordered_ids(lk4, [2]), "LIKE with ESCAPE failed")
    assert(fails_in("SELECT id FROM coupons WHERE code LIKE 'a!' ESCAPE '!'", env), "trailing ESCAPE char accepted")
    assert(fails_in("SELECT id FROM coupons WHERE code LIKE 'a' ESCAPE '!!'", env), "2-char ESCAPE accepted")
    assert(fails_in("SELECT id FROM users WHERE id LIKE '1%'", env), "LIKE on INTEGER accepted")
    # IN (v1, v2, ...) / NOT IN (v1, v2, ...) including 3-valued NULL logic
    il1 : T.Table <- query_in("SELECT id FROM users WHERE id IN (1, 3) ORDER BY id ASC", env)
    assert(ordered_ids(il1, [1, 3]), "IN list failed")
    il2 : T.Table <- query_in("SELECT id FROM users WHERE id NOT IN (1, 3) ORDER BY id ASC", env)
    assert(ordered_ids(il2, [2, 4]), "NOT IN list failed")
    il3 : T.Table <- query_in("SELECT id FROM users WHERE id IN (1, NULL) ORDER BY id ASC", env)
    assert(ordered_ids(il3, [1]), "1 IN (1, NULL) should match 1 only")
    il4 : T.Table <- query_in("SELECT id FROM users WHERE id NOT IN (1, NULL)", env)
    assert(List.is_empty(&2, List<&2, T.Cell>, table_rows(il4)), "NOT IN (1, NULL) must yield UNKNOWN/empty for all rows")
    # BETWEEN / NOT BETWEEN + prefix NOT
    bt1 : T.Table <- query_in("SELECT id FROM orders WHERE amt BETWEEN 50 AND 150 ORDER BY id ASC", env)
    assert(ordered_ids(bt1, [10, 11]), "BETWEEN inclusive bounds failed")
    bt2 : T.Table <- query_in("SELECT id FROM orders WHERE amt NOT BETWEEN 50 AND 150 ORDER BY id ASC", env)
    assert(ordered_ids(bt2, [12, 13]), "NOT BETWEEN failed")
    nt1 : T.Table <- query_in("SELECT id FROM users WHERE NOT (dept = 'eng' OR dept = 'ops') ORDER BY id ASC", env)
    assert(ordered_ids(nt1, [3]), "prefix NOT failed")

def main() -> IO(Unit):
  do IO<Unit>:
    check_core_queries()
    check_numeric_and_errors()
    check_predicates_and_counts()
    check_keys()
    check_bindings()
    check_untyped_values()
    check_projection_and_constants()
    check_casts_and_limits()
    check_nan_order_and_filter()
    check_comments()
    check_scientific()
    check_joins()
    check_having()
    check_ctes_and_subqueries()
    check_expressions_and_predicates()
    IO.print("SQL queries passed")
