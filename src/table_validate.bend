import Base
import ./table.bend as T
import ./arrow_layout.bend as A
import ./utf8.bend as UTF8

# Resolve the schema once before checking externally supplied rows.
type ColumnType is Data:
  Typed{dtype: T.DataType}
  Wide{signed: Bool}
  NullOnly{}

def parsed_type(dt: Maybe<&2, T.DataType>, name: String) -> A.Outcome(ColumnType):
  match dt:
    case Some{t}: Done{Typed{t}}
    case None{}: Fail{(T.err_inval(), "unsupported table column type " ++ name)}

def column_type(+name: String) -> A.Outcome(ColumnType):
  Bool.pick(A.Outcome(ColumnType), String.eq(name, "HUGEINT"), Done{Wide{True{}}},
    Bool.pick(A.Outcome(ColumnType), String.eq(name, "UHUGEINT"), Done{Wide{False{}}},
      Bool.pick(A.Outcome(ColumnType), String.eq(name, "NULL"), Done{NullOnly{}},
        parsed_type(T.parse_type(name), name))))

def schema(cols: List<&2, T.Column>) -> A.Outcome(List<&2, ColumnType>):
  match cols:
    case Nil{}: Done{Nil{}}
    case T.Column{_, typ} <> rest:
      do Result<&1, &1, U32 & String, List<&2, ColumnType>>:
        kind : ColumnType <- column_type(typ)
        kinds : List<&2, ColumnType> <- schema(rest)
        return kind <> kinds

type VMode is Data:
  VCell{c: T.Cell, dt: T.DataType}
  VList{items: List<&2, T.Cell>, et: T.DataType, nl: Bool}
  VStruct{vals: List<&2, T.Cell>, fs: List<&2, T.StructField>}
  VMap{es: List<&2, T.MapEntry>, kt: T.DataType, vt: T.DataType, vnl: Bool}

def validate_scalar(c: T.Cell, dt: T.DataType) -> Bool:
  match c dt:
    case T.Null{} _: True{}
    case T.Boolean{_} T.TBoolean{}: True{}
    case T.Signed{hi, lo} T.TInt{w, True{}}: A.integer_fits(w, True{}, hi, lo)
    case T.Unsigned{hi, lo} T.TInt{w, False{}}: A.integer_fits(w, False{}, hi, lo)
    case T.Float{_} T.TFloat{}: True{}
    case T.Double{_, _} T.TDouble{}: True{}
    case T.Utf8{text} T.TUtf8{}: UTF8.valid(text)
    case T.Bytes{bytes} T.TBinary{}: A.valid_bytes(bytes)
    case T.Date32{_} T.TDate32{}: True{}
    case T.Timestamp{_, _} T.TTimestamp{_, _}: True{}
    case T.Decimal128{_, _, _, _} T.TDecimal128{+p, _}: U32.is_ge(p, 1) && U32.is_le(p, 38)
    case _ _: False{}

def validate_go(+depth: Nat, step: Nat, mode: VMode) -> Bool:
  match depth:
    case 0n: False{}
    case 1n+ +d:
      match step:
        case 0n: False{}
        case 1n+s:
          match mode:
            case VCell{c, dt}:
              match c dt:
                case T.ListVal{+items} T.TList{et, nl}:
                  validate_go(d, Nat.add(1n, List.length(&2, T.Cell, items)), VList{items, et, nl})
                case T.StructVal{+vals} T.TStruct{fs}:
                  validate_go(d, Nat.add(1n, List.length(&2, T.Cell, vals)), VStruct{vals, fs})
                case T.MapVal{+es} T.TMap{kt, vt, vnl}:
                  validate_go(d, Nat.add(1n, List.length(&2, T.MapEntry, es)), VMap{es, kt, vt, vnl})
                case x t: validate_scalar(x, t)
            case VList{items, +et, +nl}:
              match items:
                case Nil{}: True{}
                case T.Null{} <> t: nl && validate_go(depth, s, VList{t, et, nl})
                case x <> t: validate_go(d, 1n, VCell{x, et}) && validate_go(depth, s, VList{t, et, nl})
            case VStruct{vals, fs}:
              match vals fs:
                case Nil{} Nil{}: True{}
                case T.Null{} <> ct Tuple{_, Tuple{_, nl}} <> ft:
                  nl && validate_go(depth, s, VStruct{ct, ft})
                case x <> ct Tuple{_, Tuple{dt, _}} <> ft:
                  validate_go(d, 1n, VCell{x, dt}) && validate_go(depth, s, VStruct{ct, ft})
                case _ _: False{}
            case VMap{es, +kt, +vt, +vnl}:
              match es:
                case Nil{}: True{}
                case Tuple{T.Null{}, _} <> _: False{}
                case Tuple{k, T.Null{}} <> et:
                  vnl && validate_go(d, 1n, VCell{k, kt}) && validate_go(depth, s, VMap{et, kt, vt, vnl})
                case Tuple{k, v} <> et:
                  validate_go(d, 1n, VCell{k, kt})
                    && validate_go(d, 1n, VCell{v, vt})
                    && validate_go(depth, s, VMap{et, kt, vt, vnl})

def cell(value: T.Cell, kind: ColumnType) -> Bool:
  match value kind:
    case T.Null{} _: True{}
    case T.WideSigned{_, _, _, _} Wide{True{}}: True{}
    case T.WideUnsigned{_, _, _, _} Wide{False{}}: True{}
    case v Typed{dt}: validate_go(64n, 1n, VCell{v, dt})
    case _ _: False{}

def row(kinds: List<&2, ColumnType>, values: List<&2, T.Cell>) -> A.Outcome(Unit):
  match kinds values:
    case Nil{} Nil{}: Done{Unit{}}
    case kind <> ks x <> xs:
      do Result<&1, &1, U32 & String, Unit>:
        _ : Unit <- Bool.pick(A.Outcome(Unit), cell(x, kind), Done{Unit{}}, Fail{(T.err_inval(), "cell disagrees with registered table schema")})
        row(ks, xs)
    case _ _: Fail{(T.err_inval(), "row width differs from registered table schema")}

def rows(values: T.Rows, +kinds: List<&2, ColumnType>) -> A.Outcome(Unit):
  match values:
    case Nil{}: Done{Unit{}}
    case r <> rest:
      do Result<&1, &1, U32 & String, Unit>:
        _ : Unit <- row(kinds, r)
        rows(rest, kinds)

def check(table: T.Table) -> A.Outcome(Unit):
  T.Table{cols, values} = table
  do Result<&1, &1, U32 & String, Unit>:
    kinds : List<&2, ColumnType> <- schema(cols)
    rows(values, kinds)
