import Base
import ./table.bend as T
import ./arrow_layout.bend as A
import ./parquet_wire.bend as W

# Shared Parquet Dremel schema tree, level bit-width, big-endian Decimal128,
# shredding (write) and reassembly (read) for flat, logical, and nested types.

def bit_width(max_level: U32) -> U32:
  match max_level:
    case 0: 0
    case +m: U32.inc(U32.from_nat(U32.log2(m)))

type LeafSpec is Data:
  LeafSpec{
    path: List<&2, String>,
    dtype: T.DataType,
    physical: U32,
    annotation: U32,
    type_length: U32,
    max_def: U32,
    max_rep: U32
  }

type SchemaNode is Data:
  SLeaf{spec: LeafSpec}
  SList{
    name: String,
    def_level: U32,
    rep_level: U32,
    elem_def: U32,
    elem_nullable: Bool,
    elem: SchemaNode,
    leaves: U32
  }
  SStruct{
    name: String,
    def_level: U32,
    rep_level: U32,
    fields: List<&2, Sigma<&2, &2, String, _ => Sigma<&2, &2, Bool, _ => SchemaNode>>>,
    leaves: U32
  }
  SMap{
    name: String,
    def_level: U32,
    rep_level: U32,
    entry_def: U32,
    val_nullable: Bool,
    key_node: SchemaNode,
    val_node: SchemaNode,
    leaves: U32
  }

def SchemaField() -> Data:
  Sigma<&2, &2, String, _ => Sigma<&2, &2, Bool, _ => SchemaNode>>

def schema_field(name: String, nullable: Bool, node: SchemaNode) -> SchemaField:
  (name, (nullable, node))

def leaf_count(node: SchemaNode) -> U32:
  match node:
    case SLeaf{_}: 1
    case SList{_, _, _, _, _, _, n}: n
    case SStruct{_, _, _, _, n}: n
    case SMap{_, _, _, _, _, _, _, n}: n

def path_last(path: List<&2, String>, fallback: String) -> String:
  match path:
    case Nil{}: fallback
    case h <> Nil{}: h
    case _ <> t: path_last(t, fallback)

def node_name(node: SchemaNode) -> String:
  match node:
    case SLeaf{LeafSpec{path, _, _, _, _, _, _}}: path_last(path, "")
    case SList{name, _, _, _, _, _, _}: name
    case SStruct{name, _, _, _, _}: name
    case SMap{name, _, _, _, _, _, _, _}: name

def wrap_list_dt(nl: Bool, r: List<&2, T.StructField> & Maybe<&2, T.DataType>) -> List<&2, T.StructField> & Maybe<&2, T.DataType>:
  (_, edt) = r
  match edt:
    case Some{et}: (Nil{}, Some{T.TList{et, nl}})
    case None{}: (Nil{}, None{})

def wrap_struct_dt(r: List<&2, T.StructField> & Maybe<&2, T.DataType>) -> List<&2, T.StructField> & Maybe<&2, T.DataType>:
  (out_fs, _) = r
  (Nil{}, Some{T.TStruct{out_fs}})

def wrap_map_dt(vnl: Bool, kr: List<&2, T.StructField> & Maybe<&2, T.DataType>, vr: List<&2, T.StructField> & Maybe<&2, T.DataType>) -> List<&2, T.StructField> & Maybe<&2, T.DataType>:
  match kr vr:
    case Tuple{_, Some{kt}} Tuple{_, Some{vt}}: (Nil{}, Some{T.TMap{kt, vt, vnl}})
    case _ _: (Nil{}, None{})

def wrap_field_dt(name: String, nl: Bool, sr: List<&2, T.StructField> & Maybe<&2, T.DataType>, rr: List<&2, T.StructField> & Maybe<&2, T.DataType>) -> List<&2, T.StructField> & Maybe<&2, T.DataType>:
  match sr rr:
    case Tuple{_, Some{dt}} Tuple{rest_fs, _}: (T.struct_field(name, dt, nl) <> rest_fs, None{})
    case _ Tuple{rest_fs, _}: (rest_fs, None{})

def node_dtype_go(+depth: Nat, fs: List<&2, SchemaField>, node: Maybe<&2, SchemaNode>) -> List<&2, T.StructField> & Maybe<&2, T.DataType>:
  match depth fs node:
    case 0n _ _: (Nil{}, None{})
    case 1n+ _ _ Some{SLeaf{LeafSpec{_, dt, _, _, _, _, _}}}: (Nil{}, Some{dt})
    case 1n+ +d _ Some{SList{_, _, _, _, nl, elem, _}}:
      wrap_list_dt(nl, node_dtype_go(d, Nil{}, Some{elem}))
    case 1n+ +d _ Some{SStruct{_, _, _, sfs, _}}:
      wrap_struct_dt(node_dtype_go(d, sfs, None{}))
    case 1n+ +d _ Some{SMap{_, _, _, _, vnl, kn, vn, _}}:
      wrap_map_dt(vnl, node_dtype_go(d, Nil{}, Some{kn}), node_dtype_go(d, Nil{}, Some{vn}))
    case 1n+ _ Nil{} None{}: (Nil{}, None{})
    case 1n+ +d Con{Tuple{name, Tuple{nl, sub}}, tail} None{}:
      wrap_field_dt(name, nl, node_dtype_go(d, Nil{}, Some{sub}), node_dtype_go(depth, tail, None{}))

def node_dtype_unwrap(r: List<&2, T.StructField> & Maybe<&2, T.DataType>) -> W.R(T.DataType):
  (_, m) = r
  match m:
    case Some{dt}: Done{dt}
    case None{}: W.fail(T.DataType, "Parquet schema nesting depth exceeded")

def node_dtype(node: SchemaNode) -> W.R(T.DataType):
  node_dtype_unwrap(node_dtype_go(64n, Nil{}, Some{node}))

def collect_leaves_go(+depth: Nat, fs: List<&2, SchemaField>, node: Maybe<&2, SchemaNode>, acc: List<&2, LeafSpec>) -> List<&2, LeafSpec>:
  match depth fs node:
    case 0n _ _: acc
    case 1n+ _ _ Some{SLeaf{spec}}: spec <> acc
    case 1n+ +d _ Some{SList{_, _, _, _, _, elem, _}}: collect_leaves_go(d, Nil{}, Some{elem}, acc)
    case 1n+ +d _ Some{SStruct{_, _, _, sfs, _}}: collect_leaves_go(d, sfs, None{}, acc)
    case 1n+ +d _ Some{SMap{_, _, _, _, _, kn, vn, _}}:
      acc1 = collect_leaves_go(d, Nil{}, Some{kn}, acc)
      collect_leaves_go(d, Nil{}, Some{vn}, acc1)
    case 1n+ _ Nil{} None{}: acc
    case 1n+ +d Con{Tuple{_, Tuple{_, sub}}, tail} None{}:
      acc1 = collect_leaves_go(d, Nil{}, Some{sub}, acc)
      collect_leaves_go(depth, tail, None{}, acc1)

def collect_leaves(node: SchemaNode) -> List<&2, LeafSpec>:
  List.reverse(&2, LeafSpec, collect_leaves_go(64n, Nil{}, Some{node}, Nil{}))

# Build SchemaNode from T.DataType for Parquet writing.
def physical_of(dt: T.DataType) -> U32:
  match dt:
    case T.TBoolean{}: 0
    case T.TInt{64, _}: 2
    case T.TInt{_, _}: 1
    case T.TFloat{}: 4
    case T.TDouble{}: 5
    case T.TUtf8{}: 6
    case T.TBinary{}: 6
    case T.TDate32{}: 1
    case T.TTimestamp{_, _}: 2
    case T.TDecimal128{_, _}: 7
    case _: 6

def type_length_of(dt: T.DataType) -> U32:
  match dt:
    case T.TDecimal128{_, _}: 16
    case _: 0

def push_path(prefix: List<&2, String>, seg: String) -> List<&2, String>:
  List.append(&2, String, prefix, [seg])

type BuildFieldsRes is Data:
  BuildFieldsRes{fields: List<&2, SchemaField>, leaves: U32}

def bf_fields(r: BuildFieldsRes) -> List<&2, SchemaField>:
  BuildFieldsRes{fs, _} = r
  fs

def bf_leaves(r: BuildFieldsRes) -> U32:
  BuildFieldsRes{_, n} = r
  n

type BuildOut is Data:
  BONode{node: SchemaNode}
  BOFields{res: BuildFieldsRes}

def unwrap_bo_node(o: BuildOut) -> W.R(SchemaNode):
  match o:
    case BONode{n}: Done{n}
    case _: W.fail(SchemaNode, "internal schema build error")

def unwrap_bo_fields(o: BuildOut) -> W.R(BuildFieldsRes):
  match o:
    case BOFields{r}: Done{r}
    case _: W.fail(BuildFieldsRes, "internal schema build error")

def build_node_go(+depth: Nat, sfs: List<&2, T.StructField>, dt_opt: Maybe<&2, T.DataType>, +name: String, +nullable: Bool, +path: List<&2, String>, +cur_def: U32, +cur_rep: U32, acc: List<&2, SchemaField>, leaf_acc: U32) -> W.R(BuildOut):
  match depth sfs dt_opt:
    case 0n _ _: W.fail(BuildOut, "Parquet schema nesting depth exceeded")
    case 1n+ +d _ Some{T.TList{et, +enl}}:
      +my_def = Bool.pick(U32, nullable, U32.inc(cur_def), cur_def)
      +next_rep = U32.inc(cur_rep)
      +elem_def = U32.inc(my_def)
      elem_path = push_path(push_path(path, "list"), "element")
      do W.R<BuildOut>:
        o : BuildOut <- build_node_go(d, Nil{}, Some{et}, "element", enl, elem_path, elem_def, next_rep, Nil{}, 0)
        +en : SchemaNode <- unwrap_bo_node(o)
        return BONode{SList{name, my_def, next_rep, elem_def, enl, en, leaf_count(en)}}
    case 1n+ +d _ Some{T.TStruct{Nil{}}}:
      W.fail(BuildOut, "Parquet STRUCT requires at least one field")
    case 1n+ +d _ Some{T.TStruct{cfs}}:
      +my_def = Bool.pick(U32, nullable, U32.inc(cur_def), cur_def)
      do W.R<BuildOut>:
        o : BuildOut <- build_node_go(d, cfs, None{}, "", True{}, path, my_def, cur_rep, Nil{}, 0)
        +bf : BuildFieldsRes <- unwrap_bo_fields(o)
        return BONode{SStruct{name, my_def, cur_rep, bf_fields(bf), bf_leaves(bf)}}
    case 1n+ +d _ Some{T.TMap{kt, vt, +vnl}}:
      +my_def = Bool.pick(U32, nullable, U32.inc(cur_def), cur_def)
      +next_rep = U32.inc(cur_rep)
      +entry_def = U32.inc(my_def)
      +kv_path = push_path(path, "key_value")
      do W.R<BuildOut>:
        ko : BuildOut <- build_node_go(d, Nil{}, Some{kt}, "key", False{}, push_path(kv_path, "key"), entry_def, next_rep, Nil{}, 0)
        +kn : SchemaNode <- unwrap_bo_node(ko)
        vo : BuildOut <- build_node_go(d, Nil{}, Some{vt}, "value", vnl, push_path(kv_path, "value"), entry_def, next_rep, Nil{}, 0)
        +vn : SchemaNode <- unwrap_bo_node(vo)
        return BONode{SMap{name, my_def, next_rep, entry_def, vnl, kn, vn, (leaf_count(kn) + leaf_count(vn) : U32)}}
    case 1n+ _ _ Some{T.TDecimal128{+p, +s}}:
      +my_def = Bool.pick(U32, nullable, U32.inc(cur_def), cur_def)
      do W.R<BuildOut>:
        W.check(U32.is_ge(p, 1) && U32.is_le(p, 38) && U32.is_le(s, p), "Parquet Decimal128 requires 1 <= precision <= 38 and 0 <= scale <= precision")
        return BONode{SLeaf{LeafSpec{path, T.TDecimal128{p, s}, 7, 5, 16, my_def, cur_rep}}}
    case 1n+ _ _ Some{+scalar}:
      +my_def = Bool.pick(U32, nullable, U32.inc(cur_def), cur_def)
      Done{BONode{SLeaf{LeafSpec{path, scalar, physical_of(scalar), 4294967295, type_length_of(scalar), my_def, cur_rep}}}}
    case 1n+ _ Nil{} None{}:
      Done{BOFields{BuildFieldsRes{List.reverse(&2, SchemaField, acc), leaf_acc}}}
    case 1n+ +d Con{Tuple{+fn, Tuple{ft, +fnl}}, tail} None{}:
      do W.R<BuildOut>:
        fo : BuildOut <- build_node_go(d, Nil{}, Some{ft}, fn, fnl, push_path(path, fn), cur_def, cur_rep, Nil{}, 0)
        +fnode : SchemaNode <- unwrap_bo_node(fo)
        build_node_go(depth, tail, None{}, "", True{}, path, cur_def, cur_rep, schema_field(fn, fnl, fnode) <> acc, (leaf_acc + leaf_count(fnode) : U32))

def schema_from_dtype(+name: String, dt: T.DataType, nullable: Bool) -> W.R(SchemaNode):
  do W.R<SchemaNode>:
    o : BuildOut <- build_node_go(64n, Nil{}, Some{dt}, name, nullable, [name], 0, 0, Nil{}, 0)
    unwrap_bo_node(o)

# 128-bit big-endian two's-complement Decimal conversions for Parquet.
def sign_ext_byte(b: U32) -> U32:
  Bool.pick(U32, U32.is_ge(b, 128), 4294967295, 0)

def be_shift_in(a: U32, +b: U32, +c: U32, +d: U32, byte: U32) -> T.Cell:
  na = ((a << 8n) .|. (b >> 24n) : U32)
  nb = ((b << 8n) .|. (c >> 24n) : U32)
  nc = ((c << 8n) .|. (d >> 24n) : U32)
  nd = ((d << 8n) .|. (byte .&. 255) : U32)
  T.Decimal128{na, nb, nc, nd}

def be_bytes_go(bs: W.Bytes, cell: T.Cell) -> T.Cell:
  match bs cell:
    case Nil{} c: c
    case h <> t T.Decimal128{a, b, c, d}: be_bytes_go(t, be_shift_in(a, b, c, d, h))
    case _ c: c

def dec128_from_be_checked(ok: Bool, bs: W.Bytes) -> W.R(T.Cell):
  match ok bs:
    case False{} _: W.fail(T.Cell, "Parquet Decimal byte length must be 1..16")
    case True{} +first <> rest:
      +ext = sign_ext_byte(first)
      Done{be_bytes_go(first <> rest, T.Decimal128{ext, ext, ext, ext})}
    case True{} Nil{}: W.fail(T.Cell, "Parquet Decimal byte length must be 1..16")

def dec128_from_be_bytes(+bs: W.Bytes) -> W.R(T.Cell):
  +n = W.count(U32, bs)
  dec128_from_be_checked(U32.is_ge(n, 1) && U32.is_le(n, 16), bs)

def dec128_from_i32(+lo: U32) -> T.Cell:
  +ext = (0 - (lo >> 31n) : U32)
  T.Decimal128{ext, ext, ext, lo}

def dec128_from_i64(+hi: U32, lo: U32) -> T.Cell:
  +ext = (0 - (hi >> 31n) : U32)
  T.Decimal128{ext, ext, hi, lo}

def push_be32(+w: U32, acc: W.Bytes) -> W.Bytes:
  (w .&. 255 : U32) <> ((w >> 8n : U32) .&. 255 : U32) <> ((w >> 16n : U32) .&. 255 : U32) <> (w >> 24n : U32) <> acc

def dec128_to_be16_push(a: U32, b: U32, c: U32, d: U32, acc: W.Bytes) -> W.Bytes:
  push_be32(d, push_be32(c, push_be32(b, push_be32(a, acc))))

# Exact signed 64-bit multiplication by 1000 (for Timestamp Second -> Millisecond in Parquet).
def add64_carry(+a: U32, +b: U32) -> U32 & U32:
  +s = (a + b : U32)
  (s, Bool.pick(U32, U32.is_lt(s, a), 1, 0))

def mul_u32_1000(+x: U32) -> U32 & U32:
  # Split 32-bit x into 16-bit hi/lo so 16-bit * 1000 never overflows 32 bits.
  +lo16 = (x .&. 65535 : U32)
  +hi16 = (x >> 16n : U32)
  +p0 = (lo16 * 1000 : U32)
  +p1 = (hi16 * 1000 : U32)
  +mid = (p1 + (p0 >> 16n) : U32)
  lo = (((mid .&. 65535) << 16n) .|. (p0 .&. 65535) : U32)
  hi = (mid >> 16n : U32)
  (hi, lo)

def ts_sec_finish(overflow: Bool, neg: Bool, +res_hi: U32, +res_lo: U32) -> W.R(U32 & U32):
  match overflow neg:
    case True{} _: W.fail(U32 & U32, "Timestamp(Second) overflows Parquet Millisecond range")
    case False{} False{}: Done{(res_hi, res_lo)}
    case False{} True{}:
      +neg_lo = (0 - res_lo : U32)
      borrow = Bool.pick(U32, U32.is_zero(res_lo), 0, 1)
      Done{((0 - res_hi - borrow : U32), neg_lo)}

def ts_sec_to_ms_carry(ov_hi: U32, carry_pair: U32 & U32, +res_lo: U32, +neg: Bool) -> W.R(U32 & U32):
  (+res_hi, c2) = carry_pair
  overflow = U32.is_ne(ov_hi, 0) || U32.is_ne(c2, 0)
    || (Bool.not(neg) && U32.is_ge(res_hi, 2147483648))
    || (neg && U32.is_gt(res_hi, 2147483648))
    || (neg && U32.is_eq(res_hi, 2147483648) && U32.is_ne(res_lo, 0))
  ts_sec_finish(overflow, neg, res_hi, res_lo)

def ts_sec_to_ms_mul(lo_pair: U32 & U32, hi_pair: U32 & U32, neg: Bool) -> W.R(U32 & U32):
  (c_lo, res_lo) = lo_pair
  (ov_hi, res_hi0) = hi_pair
  ts_sec_to_ms_carry(ov_hi, add64_carry(res_hi0, c_lo), res_lo, neg)

def ts_sec_to_ms_unsigned(uh: U32, ul: U32, neg: Bool) -> W.R(U32 & U32):
  ts_sec_to_ms_mul(mul_u32_1000(ul), mul_u32_1000(uh), neg)

def ts_sec_to_ms(+hi: U32, +lo: U32) -> W.R(U32 & U32):
  +neg = U32.is_ge(hi, 2147483648)
  +abs_lo = Bool.pick(U32, neg, (0 - lo : U32), lo)
  borrow = Bool.pick(U32, neg && U32.is_ne(lo, 0), 1, 0)
  +abs_hi = Bool.pick(U32, neg, (0 - hi - borrow : U32), hi)
  ts_sec_to_ms_unsigned(abs_hi, abs_lo, neg)

# ============================================================================
# DREMEL SHREDDING (WRITE)
# ============================================================================

type LeafAcc is Data:
  LeafAcc{reps_rev: W.Bytes, defs_rev: W.Bytes, vals_rev: List<&2, T.Cell>}

type LeafStream is Data:
  LeafStream{reps: W.Bytes, defs: W.Bytes, values: List<&2, T.Cell>}

def empty_leaf_accs(n: Nat, acc: List<&2, LeafAcc>) -> List<&2, LeafAcc>:
  match n:
    case 0n: acc
    case 1n+k: empty_leaf_accs(k, LeafAcc{Nil{}, Nil{}, Nil{}} <> acc)

def push_null_to_all(accs: List<&2, LeafAcc>, +r: U32, +d: U32, out: List<&2, LeafAcc>) -> List<&2, LeafAcc>:
  match accs:
    case Nil{}: List.reverse(&2, LeafAcc, out)
    case LeafAcc{rs, ds, vs} <> rest: push_null_to_all(rest, r, d, LeafAcc{r <> rs, d <> ds, vs} <> out)

type AccSplit is Data:
  AccSplit{taken: List<&2, LeafAcc>, rest: List<&2, LeafAcc>}

def split_accs_go(xs: List<&2, LeafAcc>, n: U32, acc: List<&2, LeafAcc>) -> W.R(AccSplit):
  match xs n:
    case rest 0: Done{AccSplit{List.reverse(&2, LeafAcc, acc), rest}}
    case h <> t k: split_accs_go(t, (k - 1 : U32), h <> acc)
    case Nil{} _: W.fail(AccSplit, "internal shred leaf count mismatch")

def split_accs(xs: List<&2, LeafAcc>, n: U32) -> W.R(AccSplit):
  split_accs_go(xs, n, Nil{})

def acc_taken(s: AccSplit) -> List<&2, LeafAcc>:
  AccSplit{a, _} = s
  a

def acc_rest(s: AccSplit) -> List<&2, LeafAcc>:
  AccSplit{_, b} = s
  b

def append_accs(xs: List<&2, LeafAcc>, ys: List<&2, LeafAcc>) -> List<&2, LeafAcc>:
  List.append(&2, LeafAcc, xs, ys)

def check_nonnull_cell(nullable: Bool, cell: T.Cell) -> W.R(Unit):
  match nullable cell:
    case False{} T.Null{}: W.fail(Unit, "null in a non-nullable nested Parquet field")
    case _ _: Done{Unit{}}

type ShredMode is Data:
  ShredOne{cell: T.Cell, node: SchemaNode, rep: U32, def_lvl: U32, nullable: Bool}
  ShredListItems{items: List<&2, T.Cell>, elem: SchemaNode, first_rep: U32, next_rep: U32, elem_def: U32, elem_nl: Bool, is_first: Bool}
  ShredStructFields{vals: List<&2, T.Cell>, sfs: List<&2, SchemaField>, rep: U32, struct_def: U32}
  ShredMapEntries{entries: List<&2, T.MapEntry>, kn: SchemaNode, vn: SchemaNode, first_rep: U32, next_rep: U32, entry_def: U32, vnl: Bool, is_first: Bool}

def shred_leaf(max_def: U32, cell: T.Cell, r: U32, accs: List<&2, LeafAcc>) -> W.R(List<&2, LeafAcc>):
  match accs:
    case LeafAcc{rs, ds, vs} <> Nil{}: Done{[LeafAcc{r <> rs, max_def <> ds, cell <> vs}]}
    case _: W.fail(List<&2, LeafAcc>, "internal leaf accumulator mismatch")

def shred_null(nl: Bool, accs: List<&2, LeafAcc>, r: U32, df: U32) -> W.R(List<&2, LeafAcc>):
  do W.R<List<&2, LeafAcc>>:
    check_nonnull_cell(nl, T.Null{})
    return push_null_to_all(accs, r, df, Nil{})

def shred_go(+depth: Nat, step: Nat, mode: ShredMode, accs: List<&2, LeafAcc>) -> W.R(List<&2, LeafAcc>):
  match depth:
    case 0n: W.fail(List<&2, LeafAcc>, "Parquet nesting depth exceeded")
    case 1n+ +d:
      match step:
        case 0n: W.fail(List<&2, LeafAcc>, "Parquet shred step limit exceeded")
        case 1n+s:
          match mode:
            case ShredOne{cell, node, r, df, nl}:
              match cell:
                case T.Null{}: shred_null(nl, accs, r, df)
                case T.ListVal{Nil{}}:
                  match node:
                    case SList{_, def_lvl, _, _, _, _, _}: Done{push_null_to_all(accs, r, def_lvl, Nil{})}
                    case _: W.fail(List<&2, LeafAcc>, "unexpected ListVal for non-LIST Parquet column")
                case T.ListVal{+xs}:
                  match node:
                    case SList{_, _, rep_lvl, elem_def, enl, elem, _}:
                      shred_go(d, Nat.add(1n, List.length(&2, T.Cell, xs)), ShredListItems{xs, elem, r, rep_lvl, elem_def, enl, True{}}, accs)
                    case _: W.fail(List<&2, LeafAcc>, "unexpected ListVal for non-LIST Parquet column")
                case T.StructVal{vals}:
                  match node:
                    case SStruct{_, def_lvl, _, +cfs, _}:
                      shred_go(d, Nat.add(1n, List.length(&2, SchemaField, cfs)), ShredStructFields{vals, cfs, r, def_lvl}, accs)
                    case _: W.fail(List<&2, LeafAcc>, "unexpected StructVal for non-STRUCT Parquet column")
                case T.MapVal{Nil{}}:
                  match node:
                    case SMap{_, def_lvl, _, _, _, _, _, _}: Done{push_null_to_all(accs, r, def_lvl, Nil{})}
                    case _: W.fail(List<&2, LeafAcc>, "unexpected MapVal for non-MAP Parquet column")
                case T.MapVal{+es}:
                  match node:
                    case SMap{_, _, rep_lvl, entry_def, vnl, kn, vn, _}:
                      shred_go(d, Nat.add(1n, List.length(&2, T.MapEntry, es)), ShredMapEntries{es, kn, vn, r, rep_lvl, entry_def, vnl, True{}}, accs)
                    case _: W.fail(List<&2, LeafAcc>, "unexpected MapVal for non-MAP Parquet column")
                case val:
                  match node:
                    case SLeaf{LeafSpec{_, _, _, _, _, max_def, _}}: shred_leaf(max_def, val, r, accs)
                    case _: W.fail(List<&2, LeafAcc>, "scalar cell in a nested Parquet column")
            case ShredListItems{items, +elem, first_rep, +next_rep, +elem_def, +enl, is_first}:
              match items:
                case Nil{}: Done{accs}
                case x <> xt:
                  r = Bool.pick(U32, is_first, first_rep, next_rep)
                  do W.R<List<&2, LeafAcc>>:
                    next_accs : List<&2, LeafAcc> <- shred_go(d, 1n, ShredOne{x, elem, r, elem_def, enl}, accs)
                    shred_go(depth, s, ShredListItems{xt, elem, next_rep, next_rep, elem_def, enl, False{}}, next_accs)
            case ShredStructFields{vals, sfs, +r, +sdef}:
              match vals sfs:
                case Nil{} Nil{}:
                  match accs:
                    case Nil{}: Done{Nil{}}
                    case _: W.fail(List<&2, LeafAcc>, "internal struct leaf count mismatch")
                case v <> vt Tuple{_, Tuple{fnl, +fnode}} <> ft:
                  do W.R<List<&2, LeafAcc>>:
                    +sp : AccSplit <- split_accs(accs, leaf_count(fnode))
                    head_out : List<&2, LeafAcc> <- shred_go(d, 1n, ShredOne{v, fnode, r, sdef, fnl}, acc_taken(sp))
                    tail_out : List<&2, LeafAcc> <- shred_go(depth, s, ShredStructFields{vt, ft, r, sdef}, acc_rest(sp))
                    return append_accs(head_out, tail_out)
                case _ _: W.fail(List<&2, LeafAcc>, "StructVal field count differs from Parquet schema")
            case ShredMapEntries{entries, +kn, +vn, first_rep, +next_rep, +edef, +vnl, is_first}:
              match entries:
                case Nil{}: Done{accs}
                case Tuple{k, v} <> et:
                  +r = Bool.pick(U32, is_first, first_rep, next_rep)
                  do W.R<List<&2, LeafAcc>>:
                    +sp : AccSplit <- split_accs(accs, leaf_count(kn))
                    k_out : List<&2, LeafAcc> <- shred_go(d, 1n, ShredOne{k, kn, r, edef, False{}}, acc_taken(sp))
                    v_out : List<&2, LeafAcc> <- shred_go(d, 1n, ShredOne{v, vn, r, edef, vnl}, acc_rest(sp))
                    shred_go(depth, s, ShredMapEntries{et, kn, vn, next_rep, next_rep, edef, vnl, False{}}, append_accs(k_out, v_out))

def finalize_accs(accs: List<&2, LeafAcc>, out: List<&2, LeafStream>) -> List<&2, LeafStream>:
  match accs:
    case Nil{}: List.reverse(&2, LeafStream, out)
    case LeafAcc{rs, ds, vs} <> rest:
      finalize_accs(rest, LeafStream{List.reverse(&2, U32, rs), List.reverse(&2, U32, ds), List.reverse(&2, T.Cell, vs)} <> out)

def shred_rows_go(rows: List<&2, T.Cell>, +node: SchemaNode, state: W.R(List<&2, LeafAcc>)) -> W.R(List<&2, LeafStream>):
  match rows state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{accs}: Done{finalize_accs(accs, Nil{})}
    case c <> ct Done{accs}:
      shred_rows_go(ct, node, shred_go(64n, 1n, ShredOne{c, node, 0, 0, True{}}, accs))

def shred_column(+node: SchemaNode, cells: List<&2, T.Cell>) -> W.R(List<&2, LeafStream>):
  shred_rows_go(cells, node, Done{empty_leaf_accs(U32.to_nat(leaf_count(node)), Nil{})})

# ============================================================================
# DREMEL REASSEMBLY (READ)
# ============================================================================

type LeafItem is Data:
  LeafItem{rep: U32, def_lvl: U32, val: T.Cell}

def ItemStream() -> Data:
  List<&2, LeafItem>

def ItemStreams() -> Data:
  List<&2, ItemStream>

def peek_first_item(streams: ItemStreams) -> Maybe<&2, LeafItem>:
  match streams:
    case (item <> _) <> _: Some{item}
    case _: None{}

def first_stream_len(streams: ItemStreams) -> U32:
  match streams:
    case s <> _: W.count(LeafItem, s)
    case Nil{}: 0

def pop_all_one_go(streams: ItemStreams, acc: ItemStreams) -> W.R(ItemStreams):
  match streams:
    case Nil{}: Done{List.reverse(&2, ItemStream, acc)}
    case (_ <> tail) <> rest: pop_all_one_go(rest, tail <> acc)
    case Nil{} <> _: W.fail(ItemStreams, "truncated Dremel leaf stream")

def pop_all_one(streams: ItemStreams) -> W.R(ItemStreams):
  pop_all_one_go(streams, Nil{})

type StreamSplit is Data:
  StreamSplit{taken: ItemStreams, rest: ItemStreams}

def split_streams_go(xs: ItemStreams, n: U32, acc: ItemStreams) -> W.R(StreamSplit):
  match xs n:
    case rest 0: Done{StreamSplit{List.reverse(&2, ItemStream, acc), rest}}
    case h <> t k: split_streams_go(t, (k - 1 : U32), h <> acc)
    case Nil{} _: W.fail(StreamSplit, "internal reassemble leaf count mismatch")

def split_streams(xs: ItemStreams, n: U32) -> W.R(StreamSplit):
  split_streams_go(xs, n, Nil{})

def ss_taken(s: StreamSplit) -> ItemStreams:
  StreamSplit{a, _} = s
  a

def ss_rest(s: StreamSplit) -> ItemStreams:
  StreamSplit{_, b} = s
  b

type ReasmRes is Data:
  ReasmCell{cell: T.Cell, streams: ItemStreams}
  ReasmFields{cells: List<&2, T.Cell>, streams: ItemStreams}

def rc_cell(r: ReasmRes) -> W.R(T.Cell):
  match r:
    case ReasmCell{c, _}: Done{c}
    case _: W.fail(T.Cell, "internal reassemble error")

def rc_streams(r: ReasmRes) -> ItemStreams:
  match r:
    case ReasmCell{_, s}: s
    case ReasmFields{_, s}: s

def rf_cells(r: ReasmRes) -> W.R(List<&2, T.Cell>):
  match r:
    case ReasmFields{cs, _}: Done{cs}
    case _: W.fail(List<&2, T.Cell>, "internal reassemble error")

def has_rep_ge(m: Maybe<&2, LeafItem>, rep_lvl: U32) -> Bool:
  match m:
    case Some{LeafItem{r, _, _}}: U32.is_ge(r, rep_lvl)
    case None{}: False{}

type ReasmMode is Data:
  ROne{node: SchemaNode}
  RListClass{cls: Maybe<&2, U32>, elem: SchemaNode, rep_lvl: U32}
  RStructClass{is_null: Maybe<&2, Bool>, cfs: List<&2, SchemaField>}
  RMapClass{cls: Maybe<&2, U32>, kn: SchemaNode, vn: SchemaNode, rep_lvl: U32}
  RListCont{elem: SchemaNode, rep_lvl: U32, acc: List<&2, T.Cell>}
  RListCheck{go: Bool, elem: SchemaNode, rep_lvl: U32, acc: List<&2, T.Cell>}
  RStructFields{sfs: List<&2, SchemaField>, acc: List<&2, T.Cell>}
  RMapCont{kn: SchemaNode, vn: SchemaNode, rep_lvl: U32, acc: List<&2, T.MapEntry>}
  RMapCheck{go: Bool, kn: SchemaNode, vn: SchemaNode, rep_lvl: U32, acc: List<&2, T.MapEntry>}

def classify_container(def_lvl: U32, inner_def: U32, m: Maybe<&2, LeafItem>) -> Maybe<&2, U32>:
  match m:
    case None{}: None{}
    case Some{LeafItem{_, +d0, _}}:
      Some{Bool.pick(U32, U32.is_lt(d0, def_lvl), 0, Bool.pick(U32, U32.is_lt(d0, inner_def), 1, 2))}

def classify_struct(def_lvl: U32, m: Maybe<&2, LeafItem>) -> Maybe<&2, Bool>:
  match m:
    case None{}: None{}
    case Some{LeafItem{_, d0, _}}: Some{U32.is_lt(d0, def_lvl)}

def reasm_leaf(max_def: U32, streams: ItemStreams) -> W.R(ReasmRes):
  match streams:
    case (LeafItem{_, d0, v} <> tail) <> Nil{}:
      Done{ReasmCell{Bool.pick(T.Cell, U32.is_eq(d0, max_def), v, T.Null{}), [tail]}}
    case _: W.fail(ReasmRes, "truncated Dremel leaf stream")

def pop_as_cell(cell: T.Cell, streams: ItemStreams) -> W.R(ReasmRes):
  do W.R<ReasmRes>:
    s1 : ItemStreams <- pop_all_one(streams)
    return ReasmCell{cell, s1}

def reasm_go(+depth: Nat, step: Nat, mode: ReasmMode, +streams: ItemStreams) -> W.R(ReasmRes):
  match depth:
    case 0n: W.fail(ReasmRes, "Parquet nesting depth exceeded")
    case 1n+ +d:
      match step:
        case 0n: W.fail(ReasmRes, "Parquet reassemble step limit exceeded")
        case 1n+s:
          match mode:
            case ROne{node}:
              match node:
                case SLeaf{LeafSpec{_, _, _, _, _, max_def, _}}:
                  reasm_leaf(max_def, streams)
                case SList{_, def_lvl, rep_lvl, elem_def, _, elem, _}:
                  reasm_go(d, 1n, RListClass{classify_container(def_lvl, elem_def, peek_first_item(streams)), elem, rep_lvl}, streams)
                case SStruct{_, def_lvl, _, cfs, _}:
                  reasm_go(d, 1n, RStructClass{classify_struct(def_lvl, peek_first_item(streams)), cfs}, streams)
                case SMap{_, def_lvl, rep_lvl, entry_def, _, kn, vn, _}:
                  reasm_go(d, 1n, RMapClass{classify_container(def_lvl, entry_def, peek_first_item(streams)), kn, vn, rep_lvl}, streams)
            case RListClass{cls, +elem, rep_lvl}:
              match cls:
                case None{}: W.fail(ReasmRes, "truncated Dremel leaf stream")
                case Some{0}: pop_as_cell(T.Null{}, streams)
                case Some{1}: pop_as_cell(T.ListVal{Nil{}}, streams)
                case Some{_}:
                  +f = U32.to_nat((first_stream_len(streams) * 2 + 3 : U32))
                  do W.R<ReasmRes>:
                    +first : ReasmRes <- reasm_go(d, 1n, ROne{elem}, streams)
                    c0 : T.Cell <- rc_cell(first)
                    reasm_go(d, f, RListCont{elem, rep_lvl, [c0]}, rc_streams(first))
            case RStructClass{is_null, +cfs}:
              match is_null:
                case None{}: W.fail(ReasmRes, "truncated Dremel leaf stream")
                case Some{True{}}: pop_as_cell(T.Null{}, streams)
                case Some{False{}}:
                  do W.R<ReasmRes>:
                    +res : ReasmRes <- reasm_go(d, Nat.add(1n, List.length(&2, SchemaField, cfs)), RStructFields{cfs, Nil{}}, streams)
                    cs : List<&2, T.Cell> <- rf_cells(res)
                    return ReasmCell{T.StructVal{cs}, rc_streams(res)}
            case RMapClass{cls, +kn, +vn, rep_lvl}:
              match cls:
                case None{}: W.fail(ReasmRes, "truncated Dremel leaf stream")
                case Some{0}: pop_as_cell(T.Null{}, streams)
                case Some{1}: pop_as_cell(T.MapVal{Nil{}}, streams)
                case Some{_}:
                  +f = U32.to_nat((first_stream_len(streams) * 2 + 3 : U32))
                  do W.R<ReasmRes>:
                    +sp : StreamSplit <- split_streams(streams, leaf_count(kn))
                    +kr : ReasmRes <- reasm_go(d, 1n, ROne{kn}, ss_taken(sp))
                    k0 : T.Cell <- rc_cell(kr)
                    +vr : ReasmRes <- reasm_go(d, 1n, ROne{vn}, ss_rest(sp))
                    v0 : T.Cell <- rc_cell(vr)
                    reasm_go(d, f, RMapCont{kn, vn, rep_lvl, [(k0, v0)]}, List.append(&2, ItemStream, rc_streams(kr), rc_streams(vr)))
            case RListCont{elem, +rep_lvl, acc}:
              reasm_go(depth, s, RListCheck{has_rep_ge(peek_first_item(streams), rep_lvl), elem, rep_lvl, acc}, streams)
            case RListCheck{go, +elem, rep_lvl, acc}:
              match go:
                case False{}: Done{ReasmCell{T.ListVal{List.reverse(&2, T.Cell, acc)}, streams}}
                case True{}:
                  do W.R<ReasmRes>:
                    +next : ReasmRes <- reasm_go(d, 1n, ROne{elem}, streams)
                    c : T.Cell <- rc_cell(next)
                    reasm_go(depth, s, RListCont{elem, rep_lvl, c <> acc}, rc_streams(next))
            case RStructFields{sfs, acc}:
              match sfs:
                case Nil{}: Done{ReasmFields{List.reverse(&2, T.Cell, acc), streams}}
                case Tuple{_, Tuple{_, +fnode}} <> ft:
                  do W.R<ReasmRes>:
                    +sp : StreamSplit <- split_streams(streams, leaf_count(fnode))
                    +head : ReasmRes <- reasm_go(d, 1n, ROne{fnode}, ss_taken(sp))
                    c : T.Cell <- rc_cell(head)
                    +tail : ReasmRes <- reasm_go(depth, s, RStructFields{ft, c <> acc}, ss_rest(sp))
                    cs : List<&2, T.Cell> <- rf_cells(tail)
                    return ReasmFields{cs, List.append(&2, ItemStream, rc_streams(head), rc_streams(tail))}
            case RMapCont{kn, vn, +rep_lvl, acc}:
              reasm_go(depth, s, RMapCheck{has_rep_ge(peek_first_item(streams), rep_lvl), kn, vn, rep_lvl, acc}, streams)
            case RMapCheck{go, +kn, +vn, rep_lvl, acc}:
              match go:
                case False{}: Done{ReasmCell{T.MapVal{List.reverse(&2, T.MapEntry, acc)}, streams}}
                case True{}:
                  do W.R<ReasmRes>:
                    +sp : StreamSplit <- split_streams(streams, leaf_count(kn))
                    +kr : ReasmRes <- reasm_go(d, 1n, ROne{kn}, ss_taken(sp))
                    k : T.Cell <- rc_cell(kr)
                    +vr : ReasmRes <- reasm_go(d, 1n, ROne{vn}, ss_rest(sp))
                    v : T.Cell <- rc_cell(vr)
                    reasm_go(depth, s, RMapCont{kn, vn, rep_lvl, (k, v) <> acc}, List.append(&2, ItemStream, rc_streams(kr), rc_streams(vr)))

def all_streams_empty(streams: ItemStreams) -> Bool:
  match streams:
    case Nil{}: True{}
    case Nil{} <> rest: all_streams_empty(rest)
    case (_ <> _) <> _: False{}

def reassemble_rows_go(n: Nat, +node: SchemaNode, streams: ItemStreams, acc: List<&2, T.Cell>) -> W.R(List<&2, T.Cell>):
  match n:
    case 0n:
      do W.R<List<&2, T.Cell>>:
        W.check(all_streams_empty(streams), "extra Dremel leaf values after row group")
        return List.reverse(&2, T.Cell, acc)
    case 1n+k:
      do W.R<List<&2, T.Cell>>:
        +res : ReasmRes <- reasm_go(128n, 1n, ROne{node}, streams)
        c : T.Cell <- rc_cell(res)
        reassemble_rows_go(k, node, rc_streams(res), c <> acc)

def reassemble_column(node: SchemaNode, nrows: U32, streams: ItemStreams) -> W.R(List<&2, T.Cell>):
  reassemble_rows_go(U32.to_nat(nrows), node, streams, Nil{})
