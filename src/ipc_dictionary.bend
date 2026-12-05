import Base
import ./table.bend as T
import ./arrow_layout.bend as A
import ./ipc_flatbuffer.bend as F
import ./random_access_list.bend as Index

type Encoding is Data:
  Plain{}
  Encoded{id: String, indices: A.Physical}

# Dictionary IDs are opaque 64-bit values, independent of array sizes.
def id_at(+r: F.Region, pos: U32) -> F.R(String):
  match pos:
    case 0: Done{"0:0"}
    case +p:
      do F.R<String>:
        low : U32 <- F.at(r, p, 4)
        high : U32 <- F.at(r, (p + 4 : U32), 4)
        return U32.show(high) ++ ":" ++ U32.show(low)

def id(+obj: F.Object) -> F.R(String):
  do F.R<String>:
    pos : U32 <- F.slot(obj, 0, 8)
    id_at(F.data(obj), pos)

# Push each new value onto the front of a persistent index. The newest value
# has position zero, so deltas require no copying of earlier dictionary values.
type Values is Data:
  Values{count: U32, entries: Index.Index(T.Cell)}

type Dictionary is Data:
  Dictionary{kind: A.Physical, values: Maybe<&2, Values>}

def Registry() -> Data:
  Map<&2, Maybe<&2, Dictionary>>

def lookup(reg: Registry, id: String) -> Maybe<&2, Dictionary>:
  Pair.snd(Registry, Maybe<&2, Dictionary>, Map.get(Maybe<&2, Dictionary>, None{}, reg, id))

def declare(reg: Registry, id: String, +kind: A.Physical, existing: Maybe<&2, Dictionary>) -> F.R(Registry):
  match existing:
    case None{}: Done{Map.set(&2, Maybe<&2, Dictionary>, reg, id, Some{Dictionary{kind, None{}}})}
    case Some{Dictionary{prior, _}}:
      do F.R<Registry>:
        F.check(String.eq(A.sql_type(prior), A.sql_type(kind)), "incompatible types share a dictionary ID")
        return reg

def require(existing: Maybe<&2, Dictionary>) -> F.R(Dictionary):
  match existing:
    case Some{d}: Done{d}
    case None{}: F.fail(Dictionary, "undeclared dictionary ID")

def kind(d: Dictionary) -> A.Physical:
  Dictionary{k, _} = d
  k

def base(d: Dictionary, delta: Bool) -> F.R(Values):
  match d delta:
    case _ False{}: Done{Values{0, Nil{}}}
    case Dictionary{_, Some{v}} True{}: Done{v}
    case _ _: F.fail(Values, "dictionary delta precedes its base")

def extend_go(cells: List<&2, T.Cell>, n: U32, entries: Index.Index(T.Cell)) -> Values:
  match cells:
    case Nil{}: Values{n, entries}
    case h <> t: extend_go(t, (n + 1 : U32), Index.push(T.Cell, h, entries))

def extend(cells: List<&2, T.Cell>, v: Values) -> Values:
  Values{n, entries} = v
  extend_go(cells, n, entries)

def found(nullable: Bool, v: Maybe<&2, T.Cell>) -> F.R(T.Cell):
  match nullable v:
    case False{} Some{T.Null{}}: F.fail(T.Cell, "null in a required field")
    case _ Some{x}: Done{x}
    case _ None{}: F.fail(T.Cell, "dictionary index out of bounds")

def index_value(in_range: Bool, nullable: Bool, index: U32, n: U32, entries: Index.Index(T.Cell)) -> F.R(T.Cell):
  match in_range:
    case True{}: found(nullable, Index.seek(T.Cell, entries, (n - 1 - index : U32)))
    case False{}: F.fail(T.Cell, "dictionary index out of bounds")

def null_cell(nullable: Bool) -> F.R(T.Cell):
  match nullable:
    case True{}: Done{T.Null{}}
    case False{}: F.fail(T.Cell, "null in a required field")

def decoded_present(c: T.Cell, nullable: Bool, +n: U32, entries: Index.Index(T.Cell)) -> F.R(T.Cell):
  match c:
    case T.Null{}: null_cell(nullable)
    case T.Signed{hi, +low}: index_value(U32.is_zero(hi) && U32.is_lt(low, n), nullable, low, n, entries)
    case T.Unsigned{hi, +low}: index_value(U32.is_zero(hi) && U32.is_lt(low, n), nullable, low, n, entries)
    case _: F.fail(T.Cell, "dictionary index out of bounds")

def prepend_cell(cell: F.R(T.Cell), acc: List<&2, T.Cell>) -> F.R(List<&2, T.Cell>):
  match cell:
    case Fail{err}: Fail{err}
    case Done{v}: Done{v <> acc}

def unpack_present(cells: List<&2, T.Cell>, +nullable: Bool, +n: U32, +entries: Index.Index(T.Cell), state: F.R(List<&2, T.Cell>)) -> F.R(List<&2, T.Cell>):
  match cells state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{acc}: Done{List.reverse(&2, T.Cell, acc)}
    case h <> t Done{acc}: unpack_present(t, nullable, n, entries, prepend_cell(decoded_present(h, nullable, n, entries), acc))

def unpack_missing(cells: List<&2, T.Cell>, +nullable: Bool, acc: List<&2, T.Cell>) -> F.R(List<&2, T.Cell>):
  match cells nullable:
    case Nil{} _: Done{acc}
    case T.Null{} <> t True{}: unpack_missing(t, True{}, T.Null{} <> acc)
    case T.Null{} <> _ False{}: F.fail(List<&2, T.Cell>, "null in a required field")
    case _ <> _ _: F.fail(List<&2, T.Cell>, "dictionary key precedes its dictionary")

def expand_values(values: Maybe<&2, Values>, nullable: Bool, cells: List<&2, T.Cell>) -> F.R(List<&2, T.Cell>):
  match values:
    case None{}: unpack_missing(cells, nullable, Nil{})
    case Some{Values{n, es}}: unpack_present(cells, nullable, n, es, Done{Nil{}})

def expand(d: Dictionary, nullable: Bool, cells: List<&2, T.Cell>) -> F.R(List<&2, T.Cell>):
  Dictionary{_, values} = d
  expand_values(values, nullable, cells)
