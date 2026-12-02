import Base

# A skew binary random-access list. Prepending a byte or dictionary entry costs
# O(1); looking up a decoded Snappy back-reference or dictionary ID costs O(log n).
type Tree<-A: Data> is Data:
  Tip{v: A}
  Branch{v: A, l: Tree<A>, r: Tree<A>}

type Block<-A: Data> is Data:
  Block{size: U32, tree: Tree<A>}

def Index(-A: Data) -> Data:
  List<&2, Block<A>>

def merge(-A: Data, x: A, +n: U32, l: Tree<A>, m: U32, r: Tree<A>, tail: Index(A), equal: Bool) -> Index(A):
  match equal:
    case True{}: Block{(1 + 2 * n : U32), Branch{x, l, r}} <> tail
    case False{}: Block{1, Tip{x}} <> Block{n, l} <> Block{m, r} <> tail

def push(-A: Data, x: A, blocks: Index(A)) -> Index(A):
  match blocks:
    case Block{+n, l} <> Block{+m, r} <> tail:
      merge(A, x, n, l, m, r, tail, U32.is_eq(n, m))
    case rest: Block{1, Tip{x}} <> rest

type SeekTree<-A: Data> is Data:
  TreeFound{v: A}
  TreeMissing{}
  TreeStep{t: Tree<A>, size: U32, i: U32}

def pick_branch(-A: Data, go_left: Bool, l: Tree<A>, r: Tree<A>, +half: U32, +k: U32) -> SeekTree<A>:
  match go_left:
    case True{}: TreeStep{l, half, (k - 1 : U32)}
    case False{}: TreeStep{r, half, (k - 1 - half : U32)}

def step_tree(-A: Data, t: Tree<A>, size: U32, i: U32) -> SeekTree<A>:
  match t i:
    case Tip{v} 0: TreeFound{v}
    case Tip{_} _: TreeMissing{}
    case Branch{v, _, _} 0: TreeFound{v}
    case Branch{_, l, r} +k:
      +half = (size >> 1n : U32)
      pick_branch(A, U32.is_le(k, half), l, r, half, k)

def in_tree_go(-A: Data, fuel: Nat, st: SeekTree<A>) -> Maybe<&2, A>:
  match fuel st:
    case _ TreeFound{v}: Some{v}
    case _ TreeMissing{}: None{}
    case 0n _: None{}
    case 1n+f TreeStep{t, size, i}: in_tree_go(A, f, step_tree(A, t, size, i))

def in_tree(-A: Data, t: Tree<A>, size: U32, i: U32) -> Maybe<&2, A>:
  in_tree_go(A, 32n, TreeStep{t, size, i})

type SeekBlock<-A: Data> is Data:
  BlockDone{res: Maybe<&2, A>}
  BlockNext{i: U32}

def check_block(-A: Data, inside: Bool, t: Tree<A>, +n: U32, +i: U32) -> SeekBlock<A>:
  match inside:
    case True{}: BlockDone{in_tree(A, t, n, i)}
    case False{}: BlockNext{(i - n : U32)}

def seek_go(-A: Data, blocks: Index(A), st: SeekBlock<A>) -> Maybe<&2, A>:
  match blocks st:
    case _ BlockDone{res}: res
    case Nil{} BlockNext{_}: None{}
    case Block{+n, t} <> tail BlockNext{+i}:
      seek_go(A, tail, check_block(A, U32.is_lt(i, n), t, n, i))

def seek(-A: Data, blocks: Index(A), i: U32) -> Maybe<&2, A>:
  seek_go(A, blocks, BlockNext{i})
