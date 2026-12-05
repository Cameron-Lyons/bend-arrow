import Base
import ./parquet_wire.bend as W
import ./arrow_layout.bend as A
import ./table.bend as T
import ./utf8.bend as UTF8
import ./parquet_hybrid.bend as Hybrid
import ./random_access_list.bend as Index
import ./byte_index.bend as B
import ./parquet_snappy.bend as Snappy
import ./parquet_gzip.bend as Gzip
import ./parquet_zstd.bend as Zstd
import ./parquet_dremel.bend as D

def Rows() -> Data:
  T.Rows

# ============================================================================
# PARQUET SCHEMA PARSING (FLAT, LOGICAL, AND NESTED DREMEL TREES)
# ============================================================================

def signed_flag(v: W.Value) -> W.R(Bool):
  match v:
    case W.Flag{b}: Done{b}
    case _: W.fail(Bool, "invalid integer signedness")

def bool_field(fs: List<&2, W.Field>, id: U32) -> W.R(Bool):
  do W.R<Bool>:
    v : W.Value <- W.get(fs, id)
    signed_flag(v)

def int_annotation(width: U32, signed: Bool) -> W.R(U32):
  match width signed:
    case 8 False{}: Done{11}
    case 16 False{}: Done{12}
    case 32 False{}: Done{13}
    case 64 False{}: Done{14}
    case 8 True{}: Done{15}
    case 16 True{}: Done{16}
    case 32 True{}: Done{17}
    case 64 True{}: Done{18}
    case _ _: W.fail(U32, "unsupported logical integer width")

def time_unit_from_fields(fs: List<&2, W.Field>) -> W.R(T.TimeUnit):
  match fs:
    case W.Field{1, W.Struct{Nil{}}} <> Nil{}: Done{T.Millisecond{}}
    case W.Field{2, W.Struct{Nil{}}} <> Nil{}: Done{T.Microsecond{}}
    case W.Field{3, W.Struct{Nil{}}} <> Nil{}: Done{T.Nanosecond{}}
    case _: W.fail(T.TimeUnit, "unsupported Parquet timestamp unit")

type LogicalKind is Data:
  LNone{}
  LString{}
  LInt{conv: U32}
  LDate{}
  LTimestamp{unit: T.TimeUnit, utc: Bool}
  LDecimal{precision: U32, scale: U32}
  LList{}
  LMap{}

def parse_logical(v: Maybe<&2, W.Value>) -> W.R(LogicalKind):
  match v:
    case None{}: Done{LNone{}}
    case Some{W.Struct{W.Field{1, W.Struct{Nil{}}} <> Nil{}}}: Done{LString{}}
    case Some{W.Struct{W.Field{2, W.Struct{Nil{}}} <> Nil{}}}: Done{LMap{}}
    case Some{W.Struct{W.Field{3, W.Struct{Nil{}}} <> Nil{}}}: Done{LList{}}
    case Some{W.Struct{W.Field{5, W.Struct{+fs}} <> Nil{}}}:
      do W.R<LogicalKind>:
        +sc : U32 <- W.opt_num(fs, 1, 0)
        +pr : U32 <- W.number(fs, 2)
        W.check(U32.is_ge(pr, 1) && U32.is_le(pr, 38) && U32.is_le(sc, pr), "unsupported Parquet decimal precision/scale")
        return LDecimal{pr, sc}
    case Some{W.Struct{W.Field{6, W.Struct{Nil{}}} <> Nil{}}}: Done{LDate{}}
    case Some{W.Struct{W.Field{8, W.Struct{+fs}} <> Nil{}}}:
      do W.R<LogicalKind>:
        utc : Bool <- bool_field(fs, 1)
        uv : W.Value <- W.get(fs, 2)
        ufs : List<&2, W.Field> <- W.as_fields(uv)
        unit : T.TimeUnit <- time_unit_from_fields(ufs)
        return LTimestamp{unit, utc}
    case Some{W.Struct{W.Field{10, W.Struct{+fs}} <> Nil{}}}:
      do W.R<LogicalKind>:
        width : U32 <- W.number(fs, 1)
        signed : Bool <- bool_field(fs, 2)
        c : U32 <- int_annotation(width, signed)
        return LInt{c}
    case _: W.fail(LogicalKind, "unsupported logical type")

def physical_dtype(physical: U32) -> W.R(T.DataType):
  match physical:
    case 0: Done{T.TBoolean{}}
    case 1: Done{T.TInt{32, True{}}}
    case 2: Done{T.TInt{64, True{}}}
    case 4: Done{T.TFloat{}}
    case 5: Done{T.TDouble{}}
    case 6: Done{T.TBinary{}}
    case _: W.fail(T.DataType, "unsupported Parquet physical type")

def annotated_dt(physical: U32, expected: U32, dt: T.DataType) -> W.R(T.DataType):
  do W.R<T.DataType>:
    W.check(U32.is_eq(physical, expected), "inconsistent physical and logical types")
    return dt

def conv_int_dtype(physical: U32, tag: U32) -> W.R(T.DataType):
  match tag:
    case 11: annotated_dt(physical, 1, T.TInt{8, False{}})
    case 12: annotated_dt(physical, 1, T.TInt{16, False{}})
    case 13: annotated_dt(physical, 1, T.TInt{32, False{}})
    case 14: annotated_dt(physical, 2, T.TInt{64, False{}})
    case 15: annotated_dt(physical, 1, T.TInt{8, True{}})
    case 16: annotated_dt(physical, 1, T.TInt{16, True{}})
    case 17: annotated_dt(physical, 1, T.TInt{32, True{}})
    case 18: annotated_dt(physical, 2, T.TInt{64, True{}})
    case _: W.fail(T.DataType, "unsupported Parquet converted type")

def decimal_phys_ok(+phys: U32, +tlen: U32) -> Bool:
  U32.is_eq(phys, 1) || U32.is_eq(phys, 2) || U32.is_eq(phys, 6)
    || (U32.is_eq(phys, 7) && U32.is_ge(tlen, 1) && U32.is_le(tlen, 16))

def ts_conv_compatible(unit: T.TimeUnit, +conv: U32) -> Bool:
  match unit:
    case T.Millisecond{}: U32.is_eq(conv, 4294967295) || U32.is_eq(conv, 9)
    case T.Microsecond{}: U32.is_eq(conv, 4294967295) || U32.is_eq(conv, 10)
    case T.Nanosecond{}: U32.is_eq(conv, 4294967295)
    case T.Second{}: False{}

def tz_of_utc(utc: Bool) -> Maybe<&2, String>:
  match utc:
    case True{}: Some{"UTC"}
    case False{}: None{}

type LeafInfo is Data:
  LeafInfo{dtype: T.DataType, tag: U32}

def resolve_unannotated_leaf(conv: U32, +phys: U32, +tlen: U32, +fs: List<&2, W.Field>) -> W.R(LeafInfo):
  match conv:
    case 4294967295:
      do W.R<LeafInfo>:
        dt : T.DataType <- physical_dtype(phys)
        return LeafInfo{dt, 4294967295}
    case 0:
      do W.R<LeafInfo>:
        dt : T.DataType <- annotated_dt(phys, 6, T.TUtf8{})
        return LeafInfo{dt, 0}
    case 5:
      do W.R<LeafInfo>:
        +sc : U32 <- W.opt_num(fs, 7, 0)
        +pr : U32 <- W.number(fs, 8)
        W.check(U32.is_ge(pr, 1) && U32.is_le(pr, 38) && U32.is_le(sc, pr), "unsupported Parquet decimal precision/scale")
        W.check(decimal_phys_ok(phys, tlen), "unsupported Parquet decimal physical type")
        return LeafInfo{T.TDecimal128{pr, sc}, 5}
    case 6:
      do W.R<LeafInfo>:
        dt : T.DataType <- annotated_dt(phys, 1, T.TDate32{})
        return LeafInfo{dt, 6}
    case 9:
      do W.R<LeafInfo>:
        dt : T.DataType <- annotated_dt(phys, 2, T.TTimestamp{T.Millisecond{}, None{}})
        return LeafInfo{dt, 9}
    case 10:
      do W.R<LeafInfo>:
        dt : T.DataType <- annotated_dt(phys, 2, T.TTimestamp{T.Microsecond{}, None{}})
        return LeafInfo{dt, 10}
    case +other:
      do W.R<LeafInfo>:
        dt : T.DataType <- conv_int_dtype(phys, other)
        return LeafInfo{dt, other}

def resolve_leaf_type(+phys: U32, +tlen: U32, +conv: U32, log: LogicalKind, +fs: List<&2, W.Field>) -> W.R(LeafInfo):
  match log:
    case LString{}:
      do W.R<LeafInfo>:
        W.check(U32.is_eq(conv, 4294967295) || U32.is_eq(conv, 0), "inconsistent logical and converted types")
        dt : T.DataType <- annotated_dt(phys, 6, T.TUtf8{})
        return LeafInfo{dt, 0}
    case LInt{+c}:
      do W.R<LeafInfo>:
        W.check(U32.is_eq(conv, 4294967295) || U32.is_eq(conv, c), "inconsistent logical and converted types")
        dt : T.DataType <- conv_int_dtype(phys, c)
        return LeafInfo{dt, c}
    case LDate{}:
      do W.R<LeafInfo>:
        W.check(U32.is_eq(conv, 4294967295) || U32.is_eq(conv, 6), "inconsistent logical and converted types")
        dt : T.DataType <- annotated_dt(phys, 1, T.TDate32{})
        return LeafInfo{dt, 6}
    case LTimestamp{+unit, utc}:
      do W.R<LeafInfo>:
        W.check(ts_conv_compatible(unit, conv), "inconsistent logical and converted types")
        dt : T.DataType <- annotated_dt(phys, 2, T.TTimestamp{unit, tz_of_utc(utc)})
        return LeafInfo{dt, 4294967295}
    case LDecimal{+pr, +sc}:
      do W.R<LeafInfo>:
        W.check(U32.is_eq(conv, 4294967295) || U32.is_eq(conv, 5), "inconsistent logical and converted types")
        W.check(decimal_phys_ok(phys, tlen), "unsupported Parquet decimal physical type")
        return LeafInfo{T.TDecimal128{pr, sc}, 5}
    case LNone{}: resolve_unannotated_leaf(conv, phys, tlen, fs)
    case _: W.fail(LeafInfo, "group logical type on a leaf column")

type GroupKind is Data:
  GStruct{}
  GList{}
  GMap{}

def resolve_group_kind(conv: U32, log: LogicalKind) -> W.R(GroupKind):
  match conv log:
    case 4294967295 LList{}: Done{GList{}}
    case 3 LList{}: Done{GList{}}
    case 4294967295 LMap{}: Done{GMap{}}
    case 1 LMap{}: Done{GMap{}}
    case 2 LMap{}: Done{GMap{}}
    case 4294967295 LNone{}: Done{GStruct{}}
    case 3 LNone{}: Done{GList{}}
    case 1 LNone{}: Done{GMap{}}
    case 2 LNone{}: Done{GMap{}}
    case _ _: W.fail(GroupKind, "unsupported or inconsistent group logical type")

type ElemHeader is Data:
  ElemLeaf{name: String, rep: U32, phys: U32, tlen: U32, dt: T.DataType, tag: U32}
  ElemGroup{name: String, rep: U32, num_children: U32, gkind: GroupKind}

def decode_elem_name(fs: List<&2, W.Field>) -> W.R(String):
  do W.R<String>:
    n : W.Value <- W.get(fs, 4)
    bytes : W.Bytes <- W.as_bytes(n)
    UTF8.decode(bytes)

def li_dt(i: LeafInfo) -> T.DataType:
  LeafInfo{d, _} = i
  d

def li_tag(i: LeafInfo) -> U32:
  LeafInfo{_, t} = i
  t

def parse_elem_branch(is_leaf: Bool, +fs: List<&2, W.Field>, name: String, +rep: U32, +conv: U32, log: LogicalKind) -> W.R(ElemHeader):
  match is_leaf:
    case True{}:
      do W.R<ElemHeader>:
        W.check(W.no_field(fs, 5), "leaf schema element cannot have children")
        +phys : U32 <- W.number(fs, 1)
        +tlen : U32 <- W.opt_num(fs, 2, 0)
        +li : LeafInfo <- resolve_leaf_type(phys, tlen, conv, log, fs)
        return ElemLeaf{name, rep, phys, tlen, li_dt(li), li_tag(li)}
    case False{}:
      do W.R<ElemHeader>:
        +nch : U32 <- W.number(fs, 5)
        W.check(U32.is_ne(nch, 0), "empty Parquet group is unsupported")
        gk : GroupKind <- resolve_group_kind(conv, log)
        return ElemGroup{name, rep, nch, gk}

def parse_elem_header(v: W.Value) -> W.R(ElemHeader):
  do W.R<ElemHeader>:
    +fs : List<&2, W.Field> <- W.as_fields(v)
    name : String <- decode_elem_name(fs)
    +rep : U32 <- W.opt_num(fs, 3, 1)
    W.check(U32.is_le(rep, 2), "invalid repetition type")
    +conv : U32 <- W.opt_num(fs, 6, 4294967295)
    log : LogicalKind <- parse_logical(W.lookup(fs, 10))
    parse_elem_branch(Bool.not(W.no_field(fs, 1)), fs, name, rep, conv, log)

type SchemaParseRes is Data:
  SPNode{node: D.SchemaNode, nullable: Bool, rest: List<&2, W.Value>}
  SPFields{fields: List<&2, D.SchemaField>, leaves: U32, rest: List<&2, W.Value>}
  SPTop{nodes: List<&2, D.SchemaNode>, rest: List<&2, W.Value>}

def sp_node(r: SchemaParseRes) -> W.R(D.SchemaNode):
  match r:
    case SPNode{n, _, _}: Done{n}
    case _: W.fail(D.SchemaNode, "internal schema parse error")

def sp_nullable(r: SchemaParseRes) -> Bool:
  match r:
    case SPNode{_, nl, _}: nl
    case _: True{}

def sp_rest(r: SchemaParseRes) -> List<&2, W.Value>:
  match r:
    case SPNode{_, _, rs}: rs
    case SPFields{_, _, rs}: rs
    case SPTop{_, rs}: rs

def sp_fields(r: SchemaParseRes) -> W.R(List<&2, D.SchemaField>):
  match r:
    case SPFields{fs, _, _}: Done{fs}
    case _: W.fail(List<&2, D.SchemaField>, "internal schema parse error")

def sp_leaves(r: SchemaParseRes) -> U32:
  match r:
    case SPFields{_, l, _}: l
    case _: 0

def sp_top(r: SchemaParseRes) -> W.R(List<&2, D.SchemaNode>):
  match r:
    case SPTop{ns, _}: Done{ns}
    case _: W.fail(List<&2, D.SchemaNode>, "internal schema parse error")

def is_plain_struct(gk: GroupKind) -> Bool:
  match gk:
    case GStruct{}: True{}
    case _: False{}

type SParseMode is Data:
  SMNode{allow_rep: Bool, path: List<&2, String>, cur_def: U32, cur_rep: U32}
  SMHdr{hdr: ElemHeader, allow_rep: Bool, path: List<&2, String>, cur_def: U32, cur_rep: U32}
  SMListChild{lname: String, lnl: Bool, my_def: U32, next_rep: U32, elem_def: U32, lpath: List<&2, String>}
  SMListChildHdr{hdr: ElemHeader, lname: String, lnl: Bool, my_def: U32, next_rep: U32, elem_def: U32, lpath: List<&2, String>}
  SMMapChild{mname: String, mnl: Bool, my_def: U32, next_rep: U32, entry_def: U32, mpath: List<&2, String>}
  SMMapChildHdr{hdr: ElemHeader, mname: String, mnl: Bool, my_def: U32, next_rep: U32, entry_def: U32, mpath: List<&2, String>}
  SMFields{rem: U32, path: List<&2, String>, cur_def: U32, cur_rep: U32, acc: List<&2, D.SchemaField>, leaf_acc: U32}
  SMTop{rem: U32, acc: List<&2, D.SchemaNode>}

def parse_leaf_elem(+name: String, +rep: U32, phys: U32, tlen: U32, dt: T.DataType, tag: U32, allow_rep: Bool, path: List<&2, String>, +cur_def: U32, +cur_rep: U32, elems: List<&2, W.Value>) -> W.R(SchemaParseRes):
  do W.R<SchemaParseRes>:
    W.check(allow_rep || U32.is_le(rep, 1), "unexpected repeated leaf outside LIST")
    +d_inc : U32 = Bool.pick(U32, U32.is_ne(rep, 0), 1, 0)
    +r_inc : U32 = Bool.pick(U32, U32.is_eq(rep, 2), 1, 0)
    full_path : List<&2, String> = D.push_path(path, name)
    spec : D.LeafSpec = D.LeafSpec{full_path, dt, phys, tag, tlen, (cur_def + d_inc : U32), (cur_rep + r_inc : U32)}
    return SPNode{D.SLeaf{spec}, U32.is_eq(rep, 1), elems}

def parse_schema_go(+depth: Nat, step: Nat, mode: SParseMode, elems: List<&2, W.Value>) -> W.R(SchemaParseRes):
  match depth:
    case 0n: W.fail(SchemaParseRes, "Parquet schema nesting depth exceeded")
    case 1n+ +d:
      match step:
        case 0n: W.fail(SchemaParseRes, "Parquet schema step limit exceeded")
        case 1n+k:
          match mode:
            case SMNode{allow_rep, path, cur_def, cur_rep}:
              match elems:
                case Nil{}: W.fail(SchemaParseRes, "truncated Parquet schema")
                case v <> rest:
                  do W.R<SchemaParseRes>:
                    hdr : ElemHeader <- parse_elem_header(v)
                    parse_schema_go(d, 1n, SMHdr{hdr, allow_rep, path, cur_def, cur_rep}, rest)
            case SMHdr{hdr, allow_rep, path, +cur_def, +cur_rep}:
              match hdr:
                case ElemLeaf{name, rep, phys, tlen, dt, tag}:
                  parse_leaf_elem(name, rep, phys, tlen, dt, tag, allow_rep, path, cur_def, cur_rep, elems)
                case ElemGroup{+name, +rep, +nch, gk}:
                  match gk:
                    case GList{}:
                      do W.R<SchemaParseRes>:
                        W.check(allow_rep || U32.is_le(rep, 1), "unexpected repeated LIST")
                        W.check(U32.is_eq(nch, 1), "Parquet LIST group must have one child")
                        +my_def : U32 = Bool.pick(U32, U32.is_ne(rep, 0), U32.inc(cur_def), cur_def)
                        +next_rep : U32 = U32.inc(cur_rep)
                        +elem_def : U32 = U32.inc(my_def)
                        parse_schema_go(d, 1n, SMListChild{name, U32.is_eq(rep, 1), my_def, next_rep, elem_def, D.push_path(path, name)}, elems)
                    case GMap{}:
                      do W.R<SchemaParseRes>:
                        W.check(allow_rep || U32.is_le(rep, 1), "unexpected repeated MAP")
                        W.check(U32.is_eq(nch, 1), "Parquet MAP group must have one child")
                        +my_def : U32 = Bool.pick(U32, U32.is_ne(rep, 0), U32.inc(cur_def), cur_def)
                        +next_rep : U32 = U32.inc(cur_rep)
                        +entry_def : U32 = U32.inc(my_def)
                        parse_schema_go(d, 1n, SMMapChild{name, U32.is_eq(rep, 1), my_def, next_rep, entry_def, D.push_path(path, name)}, elems)
                    case GStruct{}:
                      do W.R<SchemaParseRes>:
                        W.check(allow_rep || U32.is_le(rep, 1), "unexpected repeated STRUCT")
                        +my_def : U32 = Bool.pick(U32, U32.is_ne(rep, 0), U32.inc(cur_def), cur_def)
                        +my_rep : U32 = Bool.pick(U32, U32.is_eq(rep, 2), U32.inc(cur_rep), cur_rep)
                        +res : SchemaParseRes <- parse_schema_go(d, Nat.add(1n, U32.to_nat(nch)), SMFields{nch, D.push_path(path, name), my_def, my_rep, Nil{}, 0}, elems)
                        fs : List<&2, D.SchemaField> <- sp_fields(res)
                        return SPNode{D.SStruct{name, my_def, my_rep, fs, sp_leaves(res)}, U32.is_eq(rep, 1), sp_rest(res)}
            case SMListChild{lname, lnl, my_def, next_rep, elem_def, lpath}:
              match elems:
                case Nil{}: W.fail(SchemaParseRes, "truncated Parquet LIST schema")
                case v <> rest:
                  do W.R<SchemaParseRes>:
                    hdr : ElemHeader <- parse_elem_header(v)
                    parse_schema_go(d, 1n, SMListChildHdr{hdr, lname, lnl, my_def, next_rep, elem_def, lpath}, rest)
            case SMListChildHdr{hdr, lname, lnl, my_def, +next_rep, +elem_def, lpath}:
              match hdr:
                case ElemLeaf{+cname, 2, phys, tlen, dt, tag}:
                  spec : D.LeafSpec = D.LeafSpec{D.push_path(lpath, cname), dt, phys, tag, tlen, elem_def, next_rep}
                  Done{SPNode{D.SList{lname, my_def, next_rep, elem_def, False{}, D.SLeaf{spec}, 1}, lnl, elems}}
                case ElemGroup{+cname, 2, 1, GStruct{}}:
                  do W.R<SchemaParseRes>:
                    +res : SchemaParseRes <- parse_schema_go(d, 1n, SMNode{False{}, D.push_path(lpath, cname), elem_def, next_rep}, elems)
                    +en : D.SchemaNode <- sp_node(res)
                    return SPNode{D.SList{lname, my_def, next_rep, elem_def, sp_nullable(res), en, D.leaf_count(en)}, lnl, sp_rest(res)}
                case ElemGroup{+cname, 2, +nch, GStruct{}}:
                  do W.R<SchemaParseRes>:
                    +res : SchemaParseRes <- parse_schema_go(d, Nat.add(1n, U32.to_nat(nch)), SMFields{nch, D.push_path(lpath, cname), elem_def, next_rep, Nil{}, 0}, elems)
                    fs : List<&2, D.SchemaField> <- sp_fields(res)
                    +en : D.SchemaNode = D.SStruct{cname, elem_def, next_rep, fs, sp_leaves(res)}
                    return SPNode{D.SList{lname, my_def, next_rep, elem_def, False{}, en, D.leaf_count(en)}, lnl, sp_rest(res)}
                case _: W.fail(SchemaParseRes, "invalid Parquet LIST repeated element")
            case SMMapChild{mname, mnl, my_def, next_rep, entry_def, mpath}:
              match elems:
                case Nil{}: W.fail(SchemaParseRes, "truncated Parquet MAP schema")
                case v <> rest:
                  do W.R<SchemaParseRes>:
                    hdr : ElemHeader <- parse_elem_header(v)
                    parse_schema_go(d, 1n, SMMapChildHdr{hdr, mname, mnl, my_def, next_rep, entry_def, mpath}, rest)
            case SMMapChildHdr{hdr, mname, mnl, my_def, +next_rep, +entry_def, mpath}:
              match hdr:
                case ElemGroup{+kvname, 2, 2, _}:
                  +kvpath : List<&2, String> = D.push_path(mpath, kvname)
                  do W.R<SchemaParseRes>:
                    +kres : SchemaParseRes <- parse_schema_go(d, 1n, SMNode{False{}, kvpath, entry_def, next_rep}, elems)
                    W.check(Bool.not(sp_nullable(kres)), "Parquet MAP key must be required")
                    +kn : D.SchemaNode <- sp_node(kres)
                    +vres : SchemaParseRes <- parse_schema_go(d, 1n, SMNode{False{}, kvpath, entry_def, next_rep}, sp_rest(kres))
                    +vn : D.SchemaNode <- sp_node(vres)
                    return SPNode{D.SMap{mname, my_def, next_rep, entry_def, sp_nullable(vres), kn, vn, (D.leaf_count(kn) + D.leaf_count(vn) : U32)}, mnl, sp_rest(vres)}
                case _: W.fail(SchemaParseRes, "invalid Parquet MAP key_value group")
            case SMFields{rem, +path, +cur_def, +cur_rep, acc, leaf_acc}:
              match rem:
                case 0: Done{SPFields{List.reverse(&2, D.SchemaField, acc), leaf_acc, elems}}
                case r:
                  do W.R<SchemaParseRes>:
                    +res : SchemaParseRes <- parse_schema_go(d, 1n, SMNode{False{}, path, cur_def, cur_rep}, elems)
                    +child : D.SchemaNode <- sp_node(res)
                    +fname : String = D.node_name(child)
                    parse_schema_go(depth, k, SMFields{(r - 1 : U32), path, cur_def, cur_rep, D.schema_field(fname, sp_nullable(res), child) <> acc, (leaf_acc + D.leaf_count(child) : U32)}, sp_rest(res))
            case SMTop{rem, acc}:
              match rem:
                case 0:
                  do W.R<SchemaParseRes>:
                    W.check(W.empty(W.Value, elems), "extra trailing schema elements")
                    return SPTop{List.reverse(&2, D.SchemaNode, acc), Nil{}}
                case r:
                  do W.R<SchemaParseRes>:
                    +res : SchemaParseRes <- parse_schema_go(d, 1n, SMNode{False{}, Nil{}, 0, 0}, elems)
                    child : D.SchemaNode <- sp_node(res)
                    parse_schema_go(depth, k, SMTop{(r - 1 : U32), child <> acc}, sp_rest(res))

def parse_schema(values: List<&2, W.Value>) -> W.R(List<&2, D.SchemaNode>):
  match values:
    case Nil{}: W.fail(List<&2, D.SchemaNode>, "missing root schema")
    case root <> children:
      do W.R<List<&2, D.SchemaNode>>:
        +fs : List<&2, W.Field> <- W.as_fields(root)
        +n : U32 <- W.number(fs, 5)
        W.check(W.no_field(fs, 1) && U32.is_ne(n, 0), "invalid root schema")
        res : SchemaParseRes <- parse_schema_go(128n, Nat.add(1n, U32.to_nat(n)), SMTop{n, Nil{}}, children)
        sp_top(res)

def nodes_to_columns(nodes: List<&2, D.SchemaNode>) -> W.R(List<&2, T.Column>):
  match nodes:
    case Nil{}: Done{Nil{}}
    case +node <> rest:
      do W.R<List<&2, T.Column>>:
        dt : T.DataType <- D.node_dtype(node)
        more : List<&2, T.Column> <- nodes_to_columns(rest)
        return T.column_of(D.node_name(node), dt) <> more

def collect_all_leaves(nodes: List<&2, D.SchemaNode>) -> List<&2, D.LeafSpec>:
  match nodes:
    case Nil{}: Nil{}
    case node <> rest: List.append(&2, D.LeafSpec, D.collect_leaves(node), collect_all_leaves(rest))

# ============================================================================
# PLAIN / DICTIONARY / RLE VALUE DECODERS (SCALAR + DATE32 + TIMESTAMP + DECIMAL128)
# ============================================================================

def binary_value(dt: T.DataType, bytes: W.Bytes) -> W.R(T.Cell):
  match dt:
    case T.TBinary{}: Done{T.Bytes{bytes}}
    case T.TUtf8{}:
      do W.R<T.Cell>:
        s : String <- UTF8.decode(bytes)
        return T.Utf8{s}
    case T.TDecimal128{_, _}: D.dec128_from_be_bytes(bytes)
    case _: W.fail(T.Cell, "unexpected binary physical value")

def int32_cell(+word: U32, dt: T.DataType) -> W.R(T.Cell):
  match dt:
    case T.TInt{8, False{}}:
      do W.R<T.Cell>:
        W.check(U32.is_le(word, 255), "UTINYINT outside logical range")
        return T.Unsigned{0, word}
    case T.TInt{16, False{}}:
      do W.R<T.Cell>:
        W.check(U32.is_le(word, 65535), "USMALLINT outside logical range")
        return T.Unsigned{0, word}
    case T.TInt{32, False{}}: Done{T.Unsigned{0, word}}
    case T.TInt{8, True{}}:
      do W.R<T.Cell>:
        W.check(U32.is_le(word, 127) || U32.is_ge(word, 4294967168), "TINYINT outside logical range")
        return T.Signed{(0 - (word >> 31n) : U32), word}
    case T.TInt{16, True{}}:
      do W.R<T.Cell>:
        W.check(U32.is_le(word, 32767) || U32.is_ge(word, 4294934528), "SMALLINT outside logical range")
        return T.Signed{(0 - (word >> 31n) : U32), word}
    case T.TDate32{}: Done{T.Date32{word}}
    case T.TDecimal128{_, _}: Done{D.dec128_from_i32(word)}
    case _: Done{T.Signed{(0 - (word >> 31n) : U32), word}}

def int64_cell(hi: U32, lo: U32, dt: T.DataType) -> T.Cell:
  match dt:
    case T.TInt{64, False{}}: T.Unsigned{hi, lo}
    case T.TTimestamp{_, _}: T.Timestamp{hi, lo}
    case T.TDecimal128{_, _}: D.dec128_from_i64(hi, lo)
    case _: T.Signed{hi, lo}

def take_le32(bs: W.Bytes) -> W.R(W.Bytes & U32):
  match bs:
    case a <> b <> c <> d <> rest: Done{(rest, A.le32_word(a, b, c, d))}
    case _: W.fail(W.Bytes & U32, "truncated little-endian word")

def take_i64_hi(dt: T.DataType, lo: U32, bs: W.Bytes) -> W.R(W.Bytes & T.Cell):
  match bs:
    case e <> f <> g <> h <> rest: Done{(rest, int64_cell(A.le32_word(e, f, g, h), lo, dt))}
    case _: W.fail(W.Bytes & T.Cell, "truncated little-endian word")

def take_i64(dt: T.DataType, bs: W.Bytes) -> W.R(W.Bytes & T.Cell):
  match bs:
    case a <> b <> c <> d <> rest: take_i64_hi(dt, A.le32_word(a, b, c, d), rest)
    case _: W.fail(W.Bytes & T.Cell, "truncated little-endian word")

def take_f64_hi(lo: U32, bs: W.Bytes) -> W.R(W.Bytes & T.Cell):
  match bs:
    case e <> f <> g <> h <> rest: Done{(rest, T.Double{A.le32_word(e, f, g, h), lo})}
    case _: W.fail(W.Bytes & T.Cell, "truncated little-endian word")

def take_f64(bs: W.Bytes) -> W.R(W.Bytes & T.Cell):
  match bs:
    case a <> b <> c <> d <> rest: take_f64_hi(A.le32_word(a, b, c, d), rest)
    case _: W.fail(W.Bytes & T.Cell, "truncated little-endian word")

def cells_i32_step(dt: T.DataType, bs: W.Bytes, acc: List<&2, T.Cell>) -> W.R(W.Bytes & List<&2, T.Cell>):
  do W.R<W.Bytes & List<&2, T.Cell>>:
    +step : W.Step<U32> <- W.step(U32, take_le32(bs))
    x : T.Cell <- int32_cell(W.parsed(U32, step), dt)
    return (W.rest(U32, step), x <> acc)

def cells_i32(n: Nat, +dt: T.DataType, state: W.R(W.Bytes & List<&2, T.Cell>)) -> W.R(W.Bytes & List<&2, T.Cell>):
  match n state:
    case _ Fail{err}: Fail{err}
    case 0n Done{pair}: Done{pair}
    case 1n+k Done{Tuple{bs, acc}}: cells_i32(k, dt, cells_i32_step(dt, bs, acc))

def cells_i64_step(dt: T.DataType, bs: W.Bytes, acc: List<&2, T.Cell>) -> W.R(W.Bytes & List<&2, T.Cell>):
  do W.R<W.Bytes & List<&2, T.Cell>>:
    +step : W.Step<T.Cell> <- W.step(T.Cell, take_i64(dt, bs))
    return (W.rest(T.Cell, step), W.parsed(T.Cell, step) <> acc)

def cells_i64(n: Nat, +dt: T.DataType, state: W.R(W.Bytes & List<&2, T.Cell>)) -> W.R(W.Bytes & List<&2, T.Cell>):
  match n state:
    case _ Fail{err}: Fail{err}
    case 0n Done{pair}: Done{pair}
    case 1n+k Done{Tuple{bs, acc}}: cells_i64(k, dt, cells_i64_step(dt, bs, acc))

def cells_f32_step(bs: W.Bytes, acc: List<&2, T.Cell>) -> W.R(W.Bytes & List<&2, T.Cell>):
  do W.R<W.Bytes & List<&2, T.Cell>>:
    +step : W.Step<U32> <- W.step(U32, take_le32(bs))
    return (W.rest(U32, step), T.Float{A.float_bits(W.parsed(U32, step))} <> acc)

def cells_f32(n: Nat, state: W.R(W.Bytes & List<&2, T.Cell>)) -> W.R(W.Bytes & List<&2, T.Cell>):
  match n state:
    case _ Fail{err}: Fail{err}
    case 0n Done{pair}: Done{pair}
    case 1n+k Done{Tuple{bs, acc}}: cells_f32(k, cells_f32_step(bs, acc))

def cells_f64_step(bs: W.Bytes, acc: List<&2, T.Cell>) -> W.R(W.Bytes & List<&2, T.Cell>):
  do W.R<W.Bytes & List<&2, T.Cell>>:
    +step : W.Step<T.Cell> <- W.step(T.Cell, take_f64(bs))
    return (W.rest(T.Cell, step), W.parsed(T.Cell, step) <> acc)

def cells_f64(n: Nat, state: W.R(W.Bytes & List<&2, T.Cell>)) -> W.R(W.Bytes & List<&2, T.Cell>):
  match n state:
    case _ Fail{err}: Fail{err}
    case 0n Done{pair}: Done{pair}
    case 1n+k Done{Tuple{bs, acc}}: cells_f64(k, cells_f64_step(bs, acc))

def cells_bin_step(dt: T.DataType, bs: W.Bytes, acc: List<&2, T.Cell>) -> W.R(W.Bytes & List<&2, T.Cell>):
  do W.R<W.Bytes & List<&2, T.Cell>>:
    +len : W.Step<U32> <- W.step(U32, take_le32(bs))
    +part : W.Step<W.Bytes> <- W.step(W.Bytes, W.take.go(W.parsed(U32, len), W.rest(U32, len), Nil{}))
    x : T.Cell <- binary_value(dt, W.parsed(W.Bytes, part))
    return (W.rest(W.Bytes, part), x <> acc)

def cells_bin(n: Nat, +dt: T.DataType, state: W.R(W.Bytes & List<&2, T.Cell>)) -> W.R(W.Bytes & List<&2, T.Cell>):
  match n state:
    case _ Fail{err}: Fail{err}
    case 0n Done{pair}: Done{pair}
    case 1n+k Done{Tuple{bs, acc}}: cells_bin(k, dt, cells_bin_step(dt, bs, acc))

def cells_flba_step(tlen: U32, bs: W.Bytes, acc: List<&2, T.Cell>) -> W.R(W.Bytes & List<&2, T.Cell>):
  do W.R<W.Bytes & List<&2, T.Cell>>:
    +part : W.Step<W.Bytes> <- W.step(W.Bytes, W.take.go(tlen, bs, Nil{}))
    x : T.Cell <- D.dec128_from_be_bytes(W.parsed(W.Bytes, part))
    return (W.rest(W.Bytes, part), x <> acc)

def cells_flba(n: Nat, +tlen: U32, state: W.R(W.Bytes & List<&2, T.Cell>)) -> W.R(W.Bytes & List<&2, T.Cell>):
  match n state:
    case _ Fail{err}: Fail{err}
    case 0n Done{pair}: Done{pair}
    case 1n+k Done{Tuple{bs, acc}}: cells_flba(k, tlen, cells_flba_step(tlen, bs, acc))

def cells_direct(n: U32, p: U32, dt: T.DataType, tlen: U32, bs: W.Bytes) -> W.R(W.Bytes & List<&2, T.Cell>):
  match p:
    case 1: cells_i32(U32.to_nat(n), dt, Done{(bs, Nil{})})
    case 2: cells_i64(U32.to_nat(n), dt, Done{(bs, Nil{})})
    case 4: cells_f32(U32.to_nat(n), Done{(bs, Nil{})})
    case 5: cells_f64(U32.to_nat(n), Done{(bs, Nil{})})
    case 6: cells_bin(U32.to_nat(n), dt, Done{(bs, Nil{})})
    case 7: cells_flba(U32.to_nat(n), tlen, Done{(bs, Nil{})})
    case _: W.fail(W.Bytes & List<&2, T.Cell>, "unsupported PLAIN physical type")

def bool_cells_rev(bits: W.Bytes, acc: List<&2, T.Cell>) -> List<&2, T.Cell>:
  match bits:
    case Nil{}: acc
    case v <> t: bool_cells_rev(t, T.Boolean{U32.is_eq(v, 1)} <> acc)

def bool_cells(bits: W.Bytes) -> List<&2, T.Cell>:
  List.reverse(&2, T.Cell, bool_cells_rev(bits, Nil{}))

def required_values(n: U32, p: U32, dt: T.DataType, tlen: U32, data: W.Bytes) -> W.R(W.Bytes & List<&2, T.Cell>):
  match p:
    case 0:
      +count = n
      do W.R<W.Bytes & List<&2, T.Cell>>:
        +part : W.Step<W.Bytes> <- W.step(W.Bytes, W.take.go(((count >> 3n) + Bool.pick(U32, U32.is_zero((count .&. 7 : U32)), 0, 1) : U32), data, Nil{}))
        bits : W.Bytes <- Hybrid.unpack(count, 1, Hybrid.Bits{W.parsed(W.Bytes, part), 0, 0}, Nil{})
        return (W.rest(W.Bytes, part), bool_cells(bits))
    case k: cells_direct(n, k, dt, tlen, data)

def complete(-A: Type, pair: W.Bytes & A) -> W.R(A):
  (trailing, x) = pair
  do W.R<A>:
    W.check(W.empty(U32, trailing), "trailing bytes in a sized section")
    return x

def dictionary_index(reversed: List<&2, T.Cell>, index: Index.Index(T.Cell)) -> Index.Index(T.Cell):
  match reversed:
    case Nil{}: index
    case h <> t: dictionary_index(t, Index.push(T.Cell, h, index))

def entries_step(found: Maybe<&2, T.Cell>, acc: List<&2, T.Cell>) -> W.R(List<&2, T.Cell>):
  match found:
    case Some{x}: Done{x <> acc}
    case None{}: W.fail(List<&2, T.Cell>, "dictionary ID outside dictionary")

def entries_go(ids: W.Bytes, +dict: Index.Index(T.Cell), state: W.R(List<&2, T.Cell>)) -> W.R(List<&2, T.Cell>):
  match ids state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{acc}: Done{List.reverse(&2, T.Cell, acc)}
    case id <> rest Done{acc}: entries_go(rest, dict, entries_step(Index.seek(T.Cell, dict, id), acc))

def entries(ids: W.Bytes, dict: Index.Index(T.Cell)) -> W.R(List<&2, T.Cell>):
  entries_go(ids, dict, Done{Nil{}})

def dictionary_values(n: U32, dict: Index.Index(T.Cell), bs: W.Bytes) -> W.R(List<&2, T.Cell>):
  match bs:
    case Nil{}:
      do W.R<List<&2, T.Cell>>:
        W.check(U32.is_zero(n), "missing dictionary ID bit width")
        return Nil{}
    case width <> t:
      do W.R<List<&2, T.Cell>>:
        ids : W.Bytes <- Hybrid.decode(n, width, t)
        entries(ids, dict)

type Dictionary is Data:
  NoDict{}
  Dict{values: Index.Index(T.Cell)}

def dict_cells(n: U32, dict: Dictionary, bytes: W.Bytes) -> W.R(List<&2, T.Cell>):
  match dict:
    case NoDict{}: W.fail(List<&2, T.Cell>, "dictionary-encoded data without a dictionary")
    case Dict{index}: dictionary_values(n, index, bytes)

def boolean_cells(n: U32, physical: U32, bytes: W.Bytes) -> W.R(List<&2, T.Cell>):
  do W.R<List<&2, T.Cell>>:
    W.check(U32.is_zero(physical), "RLE value encoding requires a boolean column")
    +s : W.Step<U32> <- W.step(U32, W.le32(bytes))
    part : W.Bytes & W.Bytes <- W.take(W.parsed(U32, s), W.rest(U32, s))
    encoded : W.Bytes <- complete(W.Bytes, part)
    bits : W.Bytes <- Hybrid.decode(n, 1, encoded)
    return bool_cells(bits)

def page_values(enc: U32, n: U32, p: U32, dt: T.DataType, tlen: U32, dict: Dictionary, data: W.Bytes) -> W.R(List<&2, T.Cell>):
  match enc:
    case 0:
      do W.R<List<&2, T.Cell>>:
        parsed : W.Bytes & List<&2, T.Cell> <- required_values(n, p, dt, tlen, data)
        reversed : List<&2, T.Cell> <- complete(List<&2, T.Cell>, parsed)
        return List.reverse(&2, T.Cell, reversed)
    case 2: dict_cells(n, dict, data)
    case 3: boolean_cells(n, p, data)
    case 8: dict_cells(n, dict, data)
    case _: W.fail(List<&2, T.Cell>, "unsupported data page encoding")

# ============================================================================
# DREMEL REPETITION & DEFINITION LEVEL DECODING
# ============================================================================

def count_present_step(ok: Bool, is_max: Bool, +acc: U32) -> W.R(U32):
  match ok:
    case False{}: W.fail(U32, "definition level exceeds schema maximum")
    case True{}: Done{Bool.pick(U32, is_max, U32.inc(acc), acc)}

def count_present_go(defs: W.Bytes, +max_def: U32, state: W.R(U32)) -> W.R(U32):
  match defs state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{acc}: Done{acc}
    case +d <> rest Done{acc}:
      count_present_go(rest, max_def, count_present_step(U32.is_le(d, max_def), U32.is_eq(d, max_def), acc))

def count_present(defs: W.Bytes, max_def: U32, acc: U32) -> W.R(U32):
  count_present_go(defs, max_def, Done{acc})

def check_reps_go(reps: W.Bytes, +max_rep: U32, ok: Bool) -> W.R(Unit):
  match reps ok:
    case _ False{}: W.fail(Unit, "repetition level exceeds schema maximum")
    case Nil{} True{}: Done{Unit{}}
    case r <> rest True{}: check_reps_go(rest, max_rep, U32.is_le(r, max_rep))

def check_reps(reps: W.Bytes, max_rep: U32) -> W.R(Unit):
  check_reps_go(reps, max_rep, True{})

def rep_zeros(n: Nat, acc: W.Bytes) -> W.Bytes:
  match n:
    case 0n: acc
    case 1n+k: rep_zeros(k, 0 <> acc)

def def_consts(n: Nat, +v: U32, acc: W.Bytes) -> W.Bytes:
  match n:
    case 0n: acc
    case 1n+k: def_consts(k, v, v <> acc)

def decode_level_section(max_lvl: U32, +n: U32, size: U32, is_rep: Bool) -> W.P(W.Bytes):
  match max_lvl:
    case 0:
      do W.P<W.Bytes>:
        W.lift(Unit, W.check(U32.is_zero(size), "unexpected level bytes for zero max level"))
        return rep_zeros(U32.to_nat(n), Nil{})
    case +m:
      do W.P<W.Bytes>:
        bytes : W.Bytes <- W.take(size)
        +lvls : W.Bytes <- W.lift(W.Bytes, Hybrid.decode(n, D.bit_width(m), bytes))
        return lvls

def v1_level_section(max_lvl: U32, n: U32, is_rep: Bool) -> W.P(W.Bytes):
  match max_lvl:
    case 0: W.P.pure(W.Bytes, rep_zeros(U32.to_nat(n), Nil{}))
    case m:
      do W.P<W.Bytes>:
        size : U32 <- W.le32
        decode_level_section(m, n, size, is_rep)

type LevelPair is Data:
  LevelPair{present: U32, reps: W.Bytes, defs: W.Bytes}

def lp_present(lp: LevelPair) -> U32:
  LevelPair{p, _, _} = lp
  p

def v1_all_levels(+max_rep: U32, +max_def: U32, +n: U32) -> W.P(LevelPair):
  do W.P<LevelPair>:
    +reps : W.Bytes <- v1_level_section(max_rep, n, True{})
    W.lift(Unit, check_reps(reps, max_rep))
    +defs : W.Bytes <- v1_level_section(max_def, n, False{})
    pres : U32 <- W.lift(U32, count_present(defs, max_def, 0))
    return LevelPair{pres, reps, defs}

def v2_all_levels(+max_rep: U32, +max_def: U32, +n: U32, rep_sz: U32, def_sz: U32) -> W.P(LevelPair):
  do W.P<LevelPair>:
    +reps : W.Bytes <- decode_level_section(max_rep, n, rep_sz, True{})
    W.lift(Unit, check_reps(reps, max_rep))
    +defs : W.Bytes <- decode_level_section(max_def, n, def_sz, False{})
    pres : U32 <- W.lift(U32, count_present(defs, max_def, 0))
    return LevelPair{pres, reps, defs}

type ZipState is Data:
  ZipState{cells: List<&2, T.Cell>, acc: D.ItemStream}

def zip_one(is_present: Bool, r: U32, d: U32, st: ZipState) -> W.R(ZipState):
  match is_present st:
    case False{} ZipState{vs, acc}: Done{ZipState{vs, D.LeafItem{r, d, T.Null{}} <> acc}}
    case True{} ZipState{v <> vs, acc}: Done{ZipState{vs, D.LeafItem{r, d, v} <> acc}}
    case True{} ZipState{Nil{}, _}: W.fail(ZipState, "decoded values differ from definition levels")

def zip_items_loop(reps: W.Bytes, defs: W.Bytes, +max_def: U32, state: W.R(ZipState)) -> W.R(D.ItemStream):
  match reps defs state:
    case _ _ Fail{err}: Fail{err}
    case Nil{} Nil{} Done{ZipState{Nil{}, acc}}: Done{acc}
    case Nil{} Nil{} Done{ZipState{_ <> _, _}}: W.fail(D.ItemStream, "decoded values differ from definition levels")
    case r <> rt +d <> dt Done{st}:
      zip_items_loop(rt, dt, max_def, zip_one(U32.is_eq(d, max_def), r, d, st))
    case _ _ _: W.fail(D.ItemStream, "repetition and definition level lengths differ")

def zip_items_go(reps: W.Bytes, defs: W.Bytes, cells: List<&2, T.Cell>, max_def: U32, acc: D.ItemStream) -> W.R(D.ItemStream):
  zip_items_loop(reps, defs, max_def, Done{ZipState{cells, acc}})

# ============================================================================
# PAGE DECOMPRESSION, CRC-32, AND PAGE LOOP
# ============================================================================

def decompress(codec: U32, expected: U32, +data: W.Bytes) -> W.R(W.Bytes):
  match codec:
    case 0:
      do W.R<W.Bytes>:
        W.check(U32.is_eq(expected, W.count(U32, data)), "uncompressed page size differs from its actual size")
        return data
    case 1: Snappy.decode(expected, data)
    case 2: Gzip.decode(expected, data)
    case 6: Zstd.decode(expected, data)
    case _: W.fail(W.Bytes, "unsupported Parquet compression codec")

type Page is Data:
  Page{header: List<&2, W.Field>, uncompressed: U32, bytes: W.Bytes}

def crc32(bytes: W.Bytes, crc: U32) -> U32:
  Gzip.crc32(bytes, crc)

def verify_crc(field: Maybe<&2, W.Value>, bytes: W.Bytes) -> W.R(Unit):
  match field:
    case None{}: Done{Unit{}}
    case Some{v}:
      do W.R<Unit>:
        expected : U32 <- W.as_int(v)
        W.check(U32.is_eq(expected, crc32(bytes, 4294967295)), "page checksum mismatch")

def page(limit: U32) -> W.P(Page):
  do W.P<Page>:
    h : W.Value <- W.fields_bounded(64, limit, 0, Nil{})
    +fs : List<&2, W.Field> <- W.lift(List<&2, W.Field>, W.as_fields(h))
    +uncompressed : U32 <- W.lift(U32, W.number(fs, 2))
    size : U32 <- W.lift(U32, W.number(fs, 3))
    W.lift(Unit, W.check(U32.is_lt(uncompressed, 2147483648), "invalid uncompressed page size"))
    +bytes : W.Bytes <- W.take(size)
    W.lift(Unit, verify_crc(W.lookup(fs, 4), bytes))
    return Page{fs, uncompressed, bytes}

def compressed_flag(v: Maybe<&2, W.Value>) -> W.R(Bool):
  match v:
    case None{}: Done{True{}}
    case Some{W.Flag{flag}}: Done{flag}
    case _: W.fail(Bool, "invalid is_compressed flag")

type Payload is Data:
  Payload{count: U32, encoding: U32, levels: LevelPair, bytes: W.Bytes}

def payload(tag: U32, h: List<&2, W.Field>, +left: U32, +max_rep: U32, +max_def: U32, codec: U32, +size: U32, bytes: W.Bytes) -> W.R(Payload):
  match tag:
    case 0:
      do W.R<Payload>:
        v : W.Value <- W.get(h, 5)
        +dh : List<&2, W.Field> <- W.as_fields(v)
        +n : U32 <- W.number(dh, 1)
        enc : U32 <- W.number(dh, 2)
        dlev : U32 <- W.number(dh, 3)
        rlev : U32 <- W.number(dh, 4)
        W.check(U32.is_zero(max_def) || U32.is_eq(dlev, 3), "only RLE definition levels are supported")
        W.check(U32.is_zero(max_rep) || U32.is_eq(rlev, 3), "only RLE repetition levels are supported")
        W.check(U32.is_le(n, left), "page count exceeds column count")
        data : W.Bytes <- decompress(codec, size, bytes)
        +split : W.Step<LevelPair> <- W.step(LevelPair, v1_all_levels(max_rep, max_def, n, data))
        return Payload{n, enc, W.parsed(LevelPair, split), W.rest(LevelPair, split)}
    case 3:
      do W.R<Payload>:
        v : W.Value <- W.get(h, 8)
        +dh : List<&2, W.Field> <- W.as_fields(v)
        +n : U32 <- W.number(dh, 1)
        +nulls : U32 <- W.number(dh, 2)
        +rows : U32 <- W.number(dh, 3)
        enc : U32 <- W.number(dh, 4)
        +defs : U32 <- W.number(dh, 5)
        +reps : U32 <- W.number(dh, 6)
        compressed : Bool <- compressed_flag(W.lookup(dh, 7))
        W.check((U32.is_ne(max_rep, 0) || U32.is_eq(rows, n)) && U32.is_le(rows, n) && U32.is_le(n, left) && U32.is_le(nulls, n), "invalid Data Page V2 counts")
        W.check((U32.is_ne(max_rep, 0) || U32.is_zero(reps)) && U32.is_le(reps, size) && U32.is_le(defs, (size - reps : U32)), "invalid Data Page V2 level lengths")
        +split : W.Step<LevelPair> <- W.step(LevelPair, v2_all_levels(max_rep, max_def, n, reps, defs, bytes))
        +lp : LevelPair = W.parsed(LevelPair, split)
        W.check(U32.is_eq((n - nulls : U32), lp_present(lp)), "Data Page V2 null count differs from definition levels")
        data : W.Bytes <- decompress(Bool.pick(U32, compressed, codec, 0), (size - reps - defs : U32), W.rest(LevelPair, split))
        return Payload{n, enc, lp, data}
    case _: W.fail(Payload, "unsupported data page type")

def dictionary(page: Page, leaf: D.LeafSpec, codec: U32) -> W.R(Dictionary):
  Page{+h, size, stored} = page
  D.LeafSpec{_, dt, p, _, tlen, _, _} = leaf
  do W.R<Dictionary>:
    header_type : U32 <- W.number(h, 1)
    W.check(U32.is_eq(header_type, 2), "dictionary offset does not identify a dictionary page")
    bytes : W.Bytes <- decompress(codec, size, stored)
    header : W.Value <- W.get(h, 7)
    +fs : List<&2, W.Field> <- W.as_fields(header)
    n : U32 <- W.number(fs, 1)
    +enc : U32 <- W.number(fs, 2)
    W.check(U32.is_zero(enc) || U32.is_eq(enc, 2), "unsupported dictionary page encoding")
    parsed : W.Bytes & List<&2, T.Cell> <- required_values(n, p, dt, tlen, bytes)
    reversed : List<&2, T.Cell> <- complete(List<&2, T.Cell>, parsed)
    return Dict{dictionary_index(reversed, Nil{})}

type PageLoop is Data:
  PageLoop{rest: W.Bytes, left: U32, acc: D.ItemStream}

def data_values(body: Payload, next: W.Bytes, leaf: D.LeafSpec, dict: Dictionary, left: U32, acc: D.ItemStream) -> W.R(PageLoop):
  Payload{n, enc, LevelPair{pres, reps, defs}, data} = body
  D.LeafSpec{_, dt, p, _, tlen, max_def, _} = leaf
  do W.R<PageLoop>:
    cells : List<&2, T.Cell> <- page_values(enc, pres, p, dt, tlen, dict, data)
    updated : D.ItemStream <- zip_items_go(reps, defs, cells, max_def, acc)
    return PageLoop{next, (left - n : U32), updated}

def data_page(part: Page, next: W.Bytes, codec: U32, +leaf: D.LeafSpec, dict: Dictionary, +left: U32, acc: D.ItemStream) -> W.R(PageLoop):
  Page{+fs, size, bytes} = part
  D.LeafSpec{_, _, _, _, _, max_def, max_rep} = leaf
  do W.R<PageLoop>:
    tag : U32 <- W.number(fs, 1)
    body : Payload <- payload(tag, fs, left, max_rep, max_def, codec, size, bytes)
    data_values(body, next, leaf, dict, left, acc)

def page_step(limit: U32, codec: U32, leaf: D.LeafSpec, dict: Dictionary, input: W.Bytes, left: U32, acc: D.ItemStream) -> W.R(PageLoop):
  do W.R<PageLoop>:
    +step : W.Step<Page> <- W.step(Page, page(limit, input))
    data_page(W.parsed(Page, step), W.rest(Page, step), codec, leaf, dict, left, acc)

def pages(fuel: Nat, +limit: U32, +codec: U32, +leaf: D.LeafSpec, +dict: Dictionary, state: W.R(PageLoop)) -> W.R(D.ItemStream):
  match fuel state:
    case _ Fail{err}: Fail{err}
    case _ Done{PageLoop{Nil{}, left, acc}}:
      do W.R<D.ItemStream>:
        W.check(U32.is_zero(left), "missing data pages")
        return List.reverse(&2, D.LeafItem, acc)
    case 0n Done{_}: W.fail(D.ItemStream, "page count exceeds chunk size")
    case 1n+k Done{PageLoop{input, left, acc}}:
      pages(k, limit, codec, leaf, dict, page_step(limit, codec, leaf, dict, input, left, acc))

# ============================================================================
# METADATA PRE-PARSING & SINGLE-CHUNK / SINGLE-ROW-GROUP DECODING
# ============================================================================

type ChunkMeta is Data:
  ChunkMeta{
    leaf: D.LeafSpec,
    codec: U32,
    num_values: U32,
    has_dict: Bool,
    chunk_start: U32,
    data_start: U32,
    total_size: U32
  }

type RowGroupMeta is Data:
  RowGroupMeta{num_rows: U32, chunks: List<&2, ChunkMeta>}

type FileMetadata is Data:
  FileMetadata{nodes: List<&2, D.SchemaNode>, cols: List<&2, T.Column>, total_rows: U32, row_groups: List<&2, RowGroupMeta>}

def codec_supported(+codec: U32) -> Bool:
  U32.is_le(codec, 2) || U32.is_eq(codec, 6)

def path_matches_list(raw: List<&2, W.Value>, expected: List<&2, String>) -> W.R(Unit):
  match raw expected:
    case Nil{} Nil{}: Done{Unit{}}
    case W.Bin{bytes} <> rt want <> wt:
      do W.R<Unit>:
        actual : String <- UTF8.decode(bytes)
        W.check(String.eq(actual, want), "column chunk path differs from its schema")
        path_matches_list(rt, wt)
    case _ _: W.fail(Unit, "invalid column chunk path")

def parse_chunk_meta(+leaf: D.LeafSpec, chunk: W.Value, +rg_rows: U32) -> W.R(ChunkMeta):
  D.LeafSpec{expected_path, _, p, _, _, _, max_rep} = leaf
  do W.R<ChunkMeta>:
    +fs : List<&2, W.Field> <- W.as_fields(chunk)
    W.check(W.no_field(fs, 1) && W.no_field(fs, 8) && W.no_field(fs, 9), "external and encrypted column chunks are unsupported")
    v : W.Value <- W.get(fs, 3)
    +md : List<&2, W.Field> <- W.as_fields(v)
    typ : U32 <- W.number(md, 1)
    path : List<&2, W.Value> <- W.list(md, 3)
    path_matches_list(path, expected_path)
    +codec : U32 <- W.number(md, 4)
    W.check(codec_supported(codec), "unsupported Parquet compression codec")
    +values : U32 <- W.number(md, 5)
    W.check(U32.is_eq(typ, p) && (U32.is_ne(max_rep, 0) || U32.is_eq(values, rg_rows)), "column type or count differs from its schema or row group")
    +size : U32 <- W.number(md, 7)
    +start : U32 <- W.number(md, 9)
    +dict_opt : U32 <- W.opt_num(md, 11, 0)
    +has_dict : Bool = U32.is_ne(dict_opt, 0)
    +chunk_start : U32 = Bool.pick(U32, has_dict, dict_opt, start)
    W.check(U32.is_ge(chunk_start, 4) || (Bool.not(has_dict) && U32.is_zero(chunk_start) && U32.is_zero(size)), "invalid data page offset")
    return ChunkMeta{leaf, codec, values, has_dict, chunk_start, start, size}

def parse_rg_chunks(leaves: List<&2, D.LeafSpec>, chunks: List<&2, W.Value>, +rg_rows: U32, acc: List<&2, ChunkMeta>) -> W.R(List<&2, ChunkMeta>):
  match leaves chunks:
    case Nil{} Nil{}: Done{List.reverse(&2, ChunkMeta, acc)}
    case leaf <> lt chunk <> ct:
      do W.R<List<&2, ChunkMeta>>:
        cm : ChunkMeta <- parse_chunk_meta(leaf, chunk, rg_rows)
        parse_rg_chunks(lt, ct, rg_rows, cm <> acc)
    case _ _: W.fail(List<&2, ChunkMeta>, "row group column count differs from schema")

def parse_row_groups(items: List<&2, W.Value>, +leaves: List<&2, D.LeafSpec>, +left: U32, acc: List<&2, RowGroupMeta>) -> W.R(List<&2, RowGroupMeta>):
  match items:
    case Nil{}:
      do W.R<List<&2, RowGroupMeta>>:
        W.check(U32.is_zero(left), "row groups do not cover the file row count")
        return List.reverse(&2, RowGroupMeta, acc)
    case v <> rest:
      do W.R<List<&2, RowGroupMeta>>:
        +fs : List<&2, W.Field> <- W.as_fields(v)
        chunks : List<&2, W.Value> <- W.list(fs, 1)
        +n : U32 <- W.number(fs, 3)
        W.check(U32.is_le(n, left), "row group count exceeds file row count")
        cms : List<&2, ChunkMeta> <- parse_rg_chunks(leaves, chunks, n, Nil{})
        parse_row_groups(rest, leaves, (left - n : U32), RowGroupMeta{n, cms} <> acc)

def parse_metadata(metadata: W.Bytes, size: U32) -> W.R(FileMetadata):
  do W.R<FileMetadata>:
    parsed : W.Bytes & W.Value <- W.fields_bounded(64, size, 0, Nil{}, metadata)
    root : W.Value <- complete(W.Value, parsed)
    +fs : List<&2, W.Field> <- W.as_fields(root)
    W.check(W.no_field(fs, 8) && W.no_field(fs, 9), "encrypted Parquet files are unsupported")
    +version : U32 <- W.number(fs, 1)
    W.check(U32.is_eq(version, 1) || U32.is_eq(version, 2), "unsupported file metadata version")
    raw_schema : List<&2, W.Value> <- W.list(fs, 2)
    +nodes : List<&2, D.SchemaNode> <- parse_schema(raw_schema)
    cols : List<&2, T.Column> <- nodes_to_columns(nodes)
    +num_rows : U32 <- W.number(fs, 3)
    raw_rgs : List<&2, W.Value> <- W.list(fs, 4)
    leaves : List<&2, D.LeafSpec> = collect_all_leaves(nodes)
    rgs : List<&2, RowGroupMeta> <- parse_row_groups(raw_rgs, leaves, num_rows, Nil{})
    return FileMetadata{nodes, cols, num_rows, rgs}

def decode_chunk_raw(meta: ChunkMeta, chunk: W.Bytes) -> W.R(D.ItemStream):
  ChunkMeta{+leaf, +codec, +n, has_dict, +start, +data_start, +size} = meta
  match has_dict:
    case False{}:
      pages(U32.to_nat(size), size, codec, leaf, NoDict{}, Done{PageLoop{chunk, n, Nil{}}})
    case True{}:
      +dict_only : Bool = U32.is_zero(n) && U32.is_zero(data_start)
      +dict_size : U32 = Bool.pick(U32, dict_only, size, (data_start - start : U32))
      do W.R<D.ItemStream>:
        W.check(U32.is_ge(start, 4) && (dict_only || U32.is_ge(data_start, start)) && U32.is_le(dict_size, size), "invalid dictionary/data offsets")
        +split : W.Step<W.Bytes> <- W.step(W.Bytes, W.take(dict_size, chunk))
        segment : W.Bytes & Page <- page(dict_size, W.parsed(W.Bytes, split))
        dp : Page <- complete(Page, segment)
        dict : Dictionary <- dictionary(dp, leaf, codec)
        +data_size : U32 = (size - dict_size : U32)
        pages(U32.to_nat(data_size), data_size, codec, leaf, dict, Done{PageLoop{W.rest(W.Bytes, split), n, Nil{}}})

def singleton_rows_go(cells: List<&2, T.Cell>, acc: Rows) -> Rows:
  match cells:
    case Nil{}: List.reverse(&2, List<&2, T.Cell>, acc)
    case c <> tail: singleton_rows_go(tail, [c] <> acc)

def singleton_rows(cells: List<&2, T.Cell>) -> Rows:
  singleton_rows_go(cells, Nil{})

def prepend_cells_go(cells: List<&2, T.Cell>, rows: Rows, acc: Rows) -> W.R(Rows):
  match cells rows:
    case Nil{} Nil{}: Done{List.reverse(&2, List<&2, T.Cell>, acc)}
    case c <> cs row <> rest: prepend_cells_go(cs, rest, (c <> row) <> acc)
    case _ _: W.fail(Rows, "column lengths differ")

def prepend_cells(cells: List<&2, T.Cell>, rows: Rows) -> W.R(Rows):
  prepend_cells_go(cells, rows, Nil{})

def reassemble_nodes(nodes: List<&2, D.SchemaNode>, +nrows: U32, streams: D.ItemStreams) -> W.R(Rows):
  match nodes:
    case +node <> Nil{}:
      do W.R<Rows>:
        +sp : D.StreamSplit <- D.split_streams(streams, D.leaf_count(node))
        W.check(W.empty(D.ItemStream, D.ss_rest(sp)), "extra leaf streams in row group")
        cells : List<&2, T.Cell> <- D.reassemble_column(node, nrows, D.ss_taken(sp))
        return singleton_rows(cells)
    case +node <> rest:
      do W.R<Rows>:
        +sp : D.StreamSplit <- D.split_streams(streams, D.leaf_count(node))
        cells : List<&2, T.Cell> <- D.reassemble_column(node, nrows, D.ss_taken(sp))
        rows : Rows <- reassemble_nodes(rest, nrows, D.ss_rest(sp))
        prepend_cells(cells, rows)
    case Nil{}: W.fail(Rows, "Parquet requires at least one column")

# ============================================================================
# FULL IN-MEMORY DECODE
# ============================================================================

def offset_bytes(found: Maybe<&2, W.Bytes>) -> W.R(W.Bytes):
  match found:
    case Some{bs}: Done{bs}
    case None{}: W.fail(W.Bytes, "offset outside the file")

type Body is Data:
  Body{file: B.Index, length: U32}

def chunk_bytes(body: Body, +offset: U32, +size: U32) -> W.R(W.Bytes):
  Body{file, +length} = body
  do W.R<W.Bytes>:
    W.check(U32.is_le(offset, length) && U32.is_le(size, (length - offset : U32)), "chunk outside the data section")
    start : W.Bytes <- offset_bytes(B.suffix(file, offset))
    span : W.Bytes & W.Bytes <- W.take(size, start)
    return Pair.snd(W.Bytes, W.Bytes, span)

def decode_chunk_from_body(+meta: ChunkMeta, body: Body) -> W.R(D.ItemStream):
  ChunkMeta{_, _, _, _, +start, _, +size} = meta
  do W.R<D.ItemStream>:
    raw : W.Bytes <- chunk_bytes(body, (U32.max(start, 4) - 4 : U32), size)
    decode_chunk_raw(meta, raw)

def decode_rg_streams(chunks: List<&2, ChunkMeta>, +body: Body, acc: D.ItemStreams) -> W.R(D.ItemStreams):
  match chunks:
    case Nil{}: Done{List.reverse(&2, D.ItemStream, acc)}
    case cm <> rest:
      do W.R<D.ItemStreams>:
        s : D.ItemStream <- decode_chunk_from_body(cm, body)
        decode_rg_streams(rest, body, s <> acc)

def decode_all_rgs(rgs: List<&2, RowGroupMeta>, +nodes: List<&2, D.SchemaNode>, +body: Body, acc: Rows) -> W.R(Rows):
  match rgs:
    case Nil{}: Done{List.reverse(&2, List<&2, T.Cell>, acc)}
    case RowGroupMeta{nrows, chunks} <> rest:
      do W.R<Rows>:
        streams : D.ItemStreams <- decode_rg_streams(chunks, body, Nil{})
        rows : Rows <- reassemble_nodes(nodes, nrows, streams)
        decode_all_rgs(rest, nodes, body, List.reverse.go(&2, List<&2, T.Cell>, rows, acc))

def decode_with_metadata(fm: FileMetadata, body: Body) -> W.R(T.Table):
  FileMetadata{nodes, cols, _, rgs} = fm
  do W.R<T.Table>:
    rows : Rows <- decode_all_rgs(rgs, nodes, body, Nil{})
    return T.Table{cols, rows}

def trailer(bs: W.Bytes) -> W.R(U32):
  match bs:
    case a <> b <> c <> d <> 80 <> 65 <> 82 <> 49 <> Nil{}:
      Done{(a + b * 256 + c * 65536 + d * 16777216 : U32)}
    case _: W.fail(U32, "invalid Parquet trailer")

def decode(bytes: W.Bytes) -> W.R(T.Table):
  match bytes:
    case 80 <> 65 <> 82 <> 49 <> rest:
      +file = B.build(rest)
      +length = B.size(file)
      do W.R<T.Table>:
        W.check(U32.is_ge(length, 8), "file is too short")
        end : W.Bytes <- offset_bytes(B.suffix(file, (length - 8 : U32)))
        +size : U32 <- trailer(end)
        W.check(U32.is_le(size, (length - 8 : U32)), "footer length outside the file")
        +body_size : U32 = (length - 8 - size : U32)
        foot : W.Bytes <- offset_bytes(B.suffix(file, body_size))
        meta : W.Bytes & W.Bytes <- W.take(size, foot)
        fm : FileMetadata <- parse_metadata(Pair.snd(W.Bytes, W.Bytes, meta), size)
        decode_with_metadata(fm, Body{file, body_size})
    case _: W.fail(T.Table, "missing PAR1 header")
