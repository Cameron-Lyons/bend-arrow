import Base
import ./random_access_list.bend as ListIndex

def Bytes() -> Data:
  List<&2, U32>

# Store the list tail at each 256-byte boundary, including the empty tail at
# the end when the length is a multiple of 256.
# A seek needs one tree lookup and at most 255 list steps regardless of offset.
type Index is Data:
  Index{length: U32, blocks: ListIndex.Index(Bytes)}

def scan(bs: Bytes, left: U32, offset: U32, blocks: ListIndex.Index(Bytes)) -> Index:
  match bs left:
    case Nil{} 0: Index{offset, ListIndex.push(Bytes, Nil{}, blocks)}
    case Nil{} _: Index{offset, blocks}
    case h <> +tail 0:
      scan(tail, 255, U32.inc(offset), ListIndex.push(Bytes, h <> tail, blocks))
    case _ <> tail k: scan(tail, (k - 1 : U32), U32.inc(offset), blocks)

def build(bs: Bytes) -> Index:
  scan(bs, 0, 0, Nil{})

def size(index: Index) -> U32:
  Index{n, _} = index
  n

def drop(bs: Bytes, offset: U32) -> Maybe<&2, Bytes>:
  match bs offset:
    case rest 0: Some{rest}
    case _ <> tail k: drop(tail, (k - 1 : U32))
    case Nil{} _: None{}

def suffix_drop(block: Maybe<&2, Bytes>, rem: U32) -> Maybe<&2, Bytes>:
  match block:
    case None{}: None{}
    case Some{bs}: drop(bs, rem)

def suffix_checked(in_bounds: Bool, n: U32, blocks: ListIndex.Index(Bytes), +offset: U32) -> Maybe<&2, Bytes>:
  match in_bounds:
    case False{}: None{}
    case True{}:
      # Blocks are stored newest first.
      i = ((n >> 8n) - (offset >> 8n) : U32)
      suffix_drop(ListIndex.seek(Bytes, blocks, i), (offset .&. 255 : U32))

def suffix(index: Index, +offset: U32) -> Maybe<&2, Bytes>:
  Index{+n, blocks} = index
  suffix_checked(U32.is_le(offset, n), n, blocks, offset)
