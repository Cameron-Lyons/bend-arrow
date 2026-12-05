import Base
import ./parquet_wire.bend as W
import ./random_access_list.bend as Index

# Keep the reversed output and a pointer into it at each 64-byte boundary.
# A copy can then find its source with one lookup and at most 63 list steps.
type Output is Data:
  Out{size: U32, checkpoints: Index.Index(W.Bytes), reversed: W.Bytes}

def remember(n: U32, checkpoints: Index.Index(W.Bytes), +rev: W.Bytes, boundary: Bool) -> Output:
  match boundary:
    case True{}: Out{n, Index.push(W.Bytes, rev, checkpoints), rev}
    case False{}: Out{n, checkpoints, rev}

def emit(b: U32, out: Output) -> Output:
  Out{n, checkpoints, rev} = out
  +size = (n + 1 : U32)
  remember(size, checkpoints, b <> rev, U32.is_zero((size .&. 63 : U32)))

def from_checkpoint(found: Maybe<&2, W.Bytes>, skip: U32) -> W.R(W.Bytes):
  match found:
    case None{}: W.fail(W.Bytes, "Snappy copy outside decoded prefix")
    case Some{rev}: W.skip(skip, rev)

def history(out: Output, +end: U32, recent: Bool) -> W.R(W.Bytes):
  Out{size, checkpoints, rev} = out
  match recent:
    case True{}: W.skip((size - end : U32), rev)
    case False{}:
      +skip = ((0 - end) .&. 63 : U32)
      index = ((size >> 6n) - ((end + skip) >> 6n) : U32)
      from_checkpoint(Index.seek(W.Bytes, checkpoints, index), skip)

def window(bs: W.Bytes, n: U32, acc: W.Bytes) -> W.R(W.Bytes):
  match bs n:
    case _ 0: Done{acc}
    case h <> t k: window(t, (k - 1 : U32), h <> acc)
    case Nil{} _: W.fail(W.Bytes, "truncated Snappy copy source")

# An overlapping copy repeats the original source bytes. A Snappy command
# emits at most 64 bytes, so its forward-ordered window is small.
def replay(n: Nat, bytes: W.Bytes, +cycle: W.Bytes, out: Output) -> W.R(Output):
  match n:
    case 0n: Done{out}
    case 1n+k:
      match bytes:
        case h <> t: replay(k, t, cycle, emit(h, out))
        case Nil{}:
          match cycle:
            case +h <> +t: replay(k, t, h <> t, emit(h, out))
            case Nil{}: W.fail(Output, "empty Snappy copy source")

def copy(+n: U32, +offset: U32, +out: Output) -> W.R(Output):
  Out{+size, _, _} = out
  +span = U32.min(n, offset)
  +end = (size - offset + span : U32)
  do W.R<Output>:
    source : W.Bytes <- history(out, end, U32.is_lt((size - end : U32), 64))
    +bytes : W.Bytes <- window(source, span, Nil{})
    replay(U32.to_nat(n), bytes, bytes, out)

def emit_literals_go(bs: W.Bytes, n: U32, out: Output) -> W.R(W.Bytes & Output):
  match bs n:
    case rest 0: Done{(rest, out)}
    case h <> t k: emit_literals_go(t, (k - 1 : U32), emit(h, out))
    case Nil{} _: W.fail(W.Bytes & Output, "truncated byte span")

def emit_literals_checked(ok: Bool, n: U32, bs: W.Bytes, out: Output) -> W.R(W.Bytes & Output):
  match ok:
    case True{}: emit_literals_go(bs, n, out)
    case False{}: W.fail(W.Bytes & Output, "Snappy literal exceeds declared output")

def literal_ext_ok(ok: Bool, n: U32, left: U32, rest: W.Bytes, out: Output) -> W.R(W.Bytes & Output):
  match ok:
    case False{}: W.fail(W.Bytes & Output, "Snappy literal length overflow")
    case True{}:
      +len = (n + 1 : U32)
      emit_literals_checked(U32.is_le(len, left), len, rest, out)

def literal_ext_len(r: W.R(W.Bytes & W.Bytes), left: U32, out: Output) -> W.R(W.Bytes & Output):
  match r:
    case Fail{err}: Fail{err}
    case Done{pair}:
      (rest, len_bs) = pair
      +n = W.little(len_bs)
      literal_ext_ok(U32.is_ne(n, 4294967295), n, left, rest, out)

def literal_cmd(extended: Bool, short: U32, left: U32, out: Output, bs: W.Bytes) -> W.R(W.Bytes & Output):
  match extended:
    case False{}:
      +n = (short + 1 : U32)
      emit_literals_checked(U32.is_le(n, left), n, bs, out)
    case True{}: literal_ext_len(W.take.go((short - 59 : U32), bs, Nil{}), left, out)

def run_copy_result(r: W.R(Output), rest: W.Bytes) -> W.R(W.Bytes & Output):
  match r:
    case Fail{err}: Fail{err}
    case Done{next}: Done{(rest, next)}

def run_copy_checked(ok: Bool, n: U32, offset: U32, out: Output, rest: W.Bytes) -> W.R(W.Bytes & Output):
  match ok:
    case False{}: W.fail(W.Bytes & Output, "invalid Snappy copy")
    case True{}: run_copy_result(copy(n, offset, out), rest)

def run_copy(+n: U32, +offset: U32, +left: U32, +out: Output, rest: W.Bytes) -> W.R(W.Bytes & Output):
  Out{written, _, _} = out
  run_copy_checked(U32.is_ne(offset, 0) && U32.is_le(offset, written) && U32.is_le(n, left), n, offset, out, rest)

def copy_1(+tag: U32, left: U32, out: Output, bs: W.Bytes) -> W.R(W.Bytes & Output):
  match bs:
    case Nil{}: W.fail(W.Bytes & Output, "unexpected end of input")
    case b <> rest: run_copy((((tag >> 2n) .&. 7) + 4 : U32), (b + ((tag .&. 224) << 3n) : U32), left, out, rest)

def copy_2(tag: U32, left: U32, out: Output, bs: W.Bytes) -> W.R(W.Bytes & Output):
  match bs:
    case a <> b <> rest: run_copy(((tag >> 2n) + 1 : U32), (a .|. (b << 8n) : U32), left, out, rest)
    case _: W.fail(W.Bytes & Output, "truncated byte span")

def copy_4(tag: U32, left: U32, out: Output, bs: W.Bytes) -> W.R(W.Bytes & Output):
  match bs:
    case a <> b <> c <> d <> rest:
      run_copy(((tag >> 2n) + 1 : U32), (a .|. (b << 8n) .|. (c << 16n) .|. (d << 24n) : U32), left, out, rest)
    case _: W.fail(W.Bytes & Output, "truncated little-endian word")

def command(kind: U32, +tag: U32, left: U32, out: Output, bs: W.Bytes) -> W.R(W.Bytes & Output):
  match kind:
    case 0:
      +short = (tag >> 2n : U32)
      literal_cmd(U32.is_ge(short, 60), short, left, out, bs)
    case 1: copy_1(tag, left, out, bs)
    case 2: copy_2(tag, left, out, bs)
    case _: copy_4(tag, left, out, bs)

def finish_block(ok: Bool, rev: W.Bytes) -> W.R(W.Bytes):
  match ok:
    case True{}: Done{List.reverse(&2, U32, rev)}
    case False{}: W.fail(W.Bytes, "truncated Snappy block")

def commands(fuel: Nat, +size: U32, state: W.R(W.Bytes & Output)) -> W.R(W.Bytes):
  match fuel state:
    case _ Fail{err}: Fail{err}
    case _ Done{Tuple{Nil{}, Out{n, _, rev}}}: finish_block(U32.is_eq(n, size), rev)
    case 0n Done{_}: W.fail(W.Bytes, "Snappy block exceeds declared output")
    case 1n+k Done{Tuple{+tag <> tail, Out{+n, checkpoints, rev}}}:
      commands(k, size, command((tag .&. 3 : U32), tag, (size - n : U32), Out{n, checkpoints, rev}, tail))

def decode(+expected: U32, bytes: W.Bytes) -> W.R(W.Bytes):
  do W.R<W.Bytes>:
    +step : W.Step<U32> <- W.step(U32, W.uint(bytes))
    W.check(U32.is_eq(expected, W.parsed(U32, step)), "Snappy length differs from page size")
    commands(U32.to_nat(expected), expected, Done{(W.rest(U32, step), Out{0, Nil{}, Nil{}})})

# Snappy compression with a 10-bit persistent hash trie (0x1e35a7bd hash).
type MatchPos is Data:
  MatchPos{pos: U32, bytes: W.Bytes}

type HTree is Data:
  HEmpty{}
  HLeaf{entry: MatchPos}
  HNode{lo: HTree, hi: HTree}

type SwapRes is Data:
  SwapRes{tree: HTree, prev: Maybe<&2, MatchPos>}

def swap_left(res: SwapRes, hi: HTree) -> SwapRes:
  SwapRes{lo, prev} = res
  SwapRes{HNode{lo, hi}, prev}

def swap_right(lo: HTree, res: SwapRes) -> SwapRes:
  SwapRes{hi, prev} = res
  SwapRes{HNode{lo, hi}, prev}

def ht_swap_go(depth: Nat, bit: Bool, +h: U32, val: MatchPos, tree: HTree) -> SwapRes:
  match depth bit tree:
    case 0n _ HLeaf{old}: SwapRes{HLeaf{val}, Some{old}}
    case 0n _ _: SwapRes{HLeaf{val}, None{}}
    case 1n+p False{} HNode{lo, hi}:
      swap_left(ht_swap_go(p, U32.is_ne((h .&. 1 : U32), 0), (h >> 1n : U32), val, lo), hi)
    case 1n+p True{} HNode{lo, hi}:
      swap_right(lo, ht_swap_go(p, U32.is_ne((h .&. 1 : U32), 0), (h >> 1n : U32), val, hi))
    case 1n+p False{} _:
      swap_left(ht_swap_go(p, U32.is_ne((h .&. 1 : U32), 0), (h >> 1n : U32), val, HEmpty{}), HEmpty{})
    case 1n+p True{} _:
      swap_right(HEmpty{}, ht_swap_go(p, U32.is_ne((h .&. 1 : U32), 0), (h >> 1n : U32), val, HEmpty{}))

def ht_swap(+h: U32, val: MatchPos, tree: HTree) -> SwapRes:
  ht_swap_go(10n, U32.is_ne((h .&. 1 : U32), 0), (h >> 1n : U32), val, tree)

def push_varint_go(fuel: Nat, small: Bool, +n: U32, acc: W.Bytes) -> W.Bytes:
  match fuel small:
    case 0n _: n <> acc
    case _ True{}: n <> acc
    case 1n+p False{}:
      +next = (n >> 7n : U32)
      push_varint_go(p, U32.is_lt(next, 128), next, ((n .&. 127) .|. 128 : U32) <> acc)

def push_rev_bytes(xs: W.Bytes, acc: W.Bytes) -> W.Bytes:
  List.reverse.go(&2, U32, xs, acc)

def emit_lit_header_4(small3: Bool, +m: U32, acc: W.Bytes) -> W.Bytes:
  match small3:
    case True{}:
      ((m >> 16n : U32) .&. 255 : U32) <> ((m >> 8n : U32) .&. 255 : U32) <> (m .&. 255 : U32) <> 248 <> acc
    case False{}:
      (m >> 24n : U32) <> ((m >> 16n : U32) .&. 255 : U32) <> ((m >> 8n : U32) .&. 255 : U32) <> (m .&. 255 : U32) <> 252 <> acc

def emit_lit_header_2(small2: Bool, +m: U32, acc: W.Bytes) -> W.Bytes:
  match small2:
    case True{}: ((m >> 8n : U32) .&. 255 : U32) <> (m .&. 255 : U32) <> 244 <> acc
    case False{}: emit_lit_header_4(U32.is_le(m, 16777215), m, acc)

def emit_lit_header_1(small1: Bool, +m: U32, acc: W.Bytes) -> W.Bytes:
  match small1:
    case True{}: m <> 240 <> acc
    case False{}: emit_lit_header_2(U32.is_le(m, 65535), m, acc)

def emit_lit_header_0(small0: Bool, +m: U32, acc: W.Bytes) -> W.Bytes:
  match small0:
    case True{}: (m << 2n : U32) <> acc
    case False{}: emit_lit_header_1(U32.is_le(m, 255), m, acc)

def emit_lit_header(+m: U32, acc: W.Bytes) -> W.Bytes:
  emit_lit_header_0(U32.is_lt(m, 60), m, acc)

def flush_literals(+lit_len: U32, lit_rev: W.Bytes, out: W.Bytes) -> W.Bytes:
  match lit_len:
    case 0: out
    case n:
      +hdr = emit_lit_header((n - 1 : U32), out)
      push_rev_bytes(List.reverse(&2, U32, lit_rev), hdr)

def emit_copy_branch(short: Bool, +mlen: U32, +offset: U32, out: W.Bytes) -> W.Bytes:
  match short:
    case True{}:
      tag = (((offset >> 8n : U32) << 5n) .|. ((mlen - 4 : U32) << 2n) .|. 1 : U32)
      (offset .&. 255 : U32) <> tag <> out
    case False{}:
      tag = (((mlen - 1 : U32) << 2n) .|. 2 : U32)
      ((offset >> 8n : U32) .&. 255 : U32) <> (offset .&. 255 : U32) <> tag <> out

def emit_copy_cmd(+mlen: U32, +offset: U32, out: W.Bytes) -> W.Bytes:
  emit_copy_branch(U32.is_le(mlen, 11) && U32.is_le(offset, 2047), mlen, offset, out)

def match_len_go(limit: Nat, eq: Bool, xs: W.Bytes, ys: W.Bytes, +acc: U32) -> U32:
  match limit eq xs ys:
    case _ False{} _ _: acc
    case 0n _ _ _: acc
    case 1n+k True{} +x <> xt +y <> yt:
      +same = U32.is_eq(x, y)
      match_len_go(k, same, xt, yt, Bool.pick(U32, same, U32.inc(acc), acc))
    case _ _ _ _: acc

def match_len(limit: Nat, xs: W.Bytes, ys: W.Bytes) -> U32:
  match_len_go(limit, True{}, xs, ys, 0)

def drop_n(bs: W.Bytes, n: U32) -> W.Bytes:
  match bs n:
    case rest 0: rest
    case _ <> rest k: drop_n(rest, (k - 1 : U32))
    case Nil{} _: Nil{}

def hash4(a: U32, b: U32, c: U32, d: U32) -> U32:
  w = (a .|. (b << 8n) .|. (c << 16n) .|. (d << 24n) : U32)
  (((w * 506832829 : U32) >> 22n) .&. 1023 : U32)

type EncStep is Data:
  EncEmitMatch{mlen: U32, offset: U32}
  EncEmitLit{}

def check_mlen(ok: Bool, mlen: U32, offset: U32) -> EncStep:
  match ok:
    case True{}: EncEmitMatch{mlen, offset}
    case False{}: EncEmitLit{}

def check_offset(ok: Bool, offset: U32, cur: W.Bytes, pbytes: W.Bytes) -> EncStep:
  match ok:
    case False{}: EncEmitLit{}
    case True{}:
      +mlen = match_len(64n, cur, pbytes)
      check_mlen(U32.is_ge(mlen, 4), mlen, offset)

def check_candidate(prev: Maybe<&2, MatchPos>, +pos: U32, cur: W.Bytes) -> EncStep:
  match prev:
    case None{}: EncEmitLit{}
    case Some{MatchPos{+ppos, pbytes}}:
      +offset = (pos - ppos : U32)
      check_offset(U32.is_gt(pos, ppos) && U32.is_le(offset, 65535), offset, cur, pbytes)

type EncState is Data:
  EncState{bs: W.Bytes, pos: U32, table: HTree, lit_len: U32, lit_rev: W.Bytes, out: W.Bytes}

def apply_step(step: EncStep, a: U32, cur: W.Bytes, rest: W.Bytes, +pos: U32, table: HTree, +lit_len: U32, lit_rev: W.Bytes, out: W.Bytes) -> EncState:
  match step:
    case EncEmitMatch{+mlen, offset}:
      flushed = flush_literals(lit_len, lit_rev, out)
      EncState{drop_n(cur, mlen), (pos + mlen : U32), table, 0, Nil{}, emit_copy_cmd(mlen, offset, flushed)}
    case EncEmitLit{}:
      EncState{rest, U32.inc(pos), table, U32.inc(lit_len), a <> lit_rev, out}

def apply_swap(swap: SwapRes, a: U32, +cur: W.Bytes, rest: W.Bytes, +pos: U32, +lit_len: U32, lit_rev: W.Bytes, out: W.Bytes) -> EncState:
  SwapRes{next_table, prev} = swap
  apply_step(check_candidate(prev, pos, cur), a, cur, rest, pos, next_table, lit_len, lit_rev, out)

def encode_go(fuel: Nat, st: EncState) -> W.Bytes:
  match fuel st:
    case _ EncState{Nil{}, _, _, lit_len, lit_rev, out}:
      List.reverse(&2, U32, flush_literals(lit_len, lit_rev, out))
    case 0n EncState{_, _, _, lit_len, lit_rev, out}:
      List.reverse(&2, U32, flush_literals(lit_len, lit_rev, out))
    case 1n+k EncState{+a <> +b <> +c <> +d <> +tail, +pos, table, lit_len, lit_rev, out}:
      +cur : W.Bytes = a <> b <> c <> d <> tail
      encode_go(k, apply_swap(ht_swap(hash4(a, b, c, d), MatchPos{pos, cur}, table), a, cur, b <> c <> d <> tail, pos, lit_len, lit_rev, out))
    case 1n+k EncState{h <> tail, pos, table, lit_len, lit_rev, out}:
      encode_go(k, EncState{tail, U32.inc(pos), table, U32.inc(lit_len), h <> lit_rev, out})

def encode(+bytes: W.Bytes) -> W.Bytes:
  +n = W.count(U32, bytes)
  hdr = push_varint_go(5n, U32.is_lt(n, 128), n, Nil{})
  encode_go(U32.to_nat(n), EncState{bytes, 0, HEmpty{}, 0, Nil{}, hdr})
