import Base
import ./parquet_wire.bend as W
import ./random_access_list.bend as Index

# =============================================================================
# 1. Basic bit, byte, and list helpers
# =============================================================================

def shl(x: U32, k: U32) -> U32:
  U32.shln(x, U32.to_nat(k))

def shr(x: U32, k: U32) -> U32:
  U32.shrn(x, U32.to_nat(k))

def mask_bits_ge32(ge: Bool, k: U32) -> U32:
  match ge:
    case True{}: 4294967295
    case False{}: (shl(1, k) - 1 : U32)

def mask_bits(+k: U32) -> U32:
  match k:
    case 0: 0
    case n: mask_bits_ge32(U32.is_ge(n, 32), n)

def highbit(x: U32) -> U32:
  U32.from_nat(U32.log2(x))

def rev_append(xs: W.Bytes, acc: W.Bytes) -> W.Bytes:
  List.reverse.go(&2, U32, xs, acc)

def repeat_byte_rev(n: Nat, +b: U32, acc: W.Bytes) -> W.Bytes:
  match n:
    case 0n: acc
    case 1n+p: repeat_byte_rev(p, b, b <> acc)

def take_rev_go(bs: W.Bytes, n: U32, acc: W.Bytes) -> W.R(W.Bytes & W.Bytes):
  match bs n:
    case rest 0: Done{(rest, acc)}
    case h <> t k: take_rev_go(t, (k - 1 : U32), h <> acc)
    case Nil{} _: W.fail(W.Bytes & W.Bytes, "truncated ZSTD byte span")

def take_len_go(bs: W.Bytes, n: U32, acc: W.Bytes, got: U32) -> (W.Bytes & (W.Bytes & U32)):
  match bs n:
    case rest 0: (rest, (List.reverse(&2, U32, acc), got))
    case h <> t k: take_len_go(t, (k - 1 : U32), h <> acc, (got + 1 : U32))
    case Nil{} _: (Nil{}, (List.reverse(&2, U32, acc), got))

def le16(bs: W.Bytes) -> W.R(W.Bytes & U32):
  match bs:
    case a <> b <> rest: Done{(rest, (a .|. (b << 8n) : U32))}
    case _: W.fail(W.Bytes & U32, "truncated ZSTD 16-bit word")

def le24(bs: W.Bytes) -> W.R(W.Bytes & U32):
  match bs:
    case a <> b <> c <> rest:
      Done{(rest, (a .|. (b << 8n) .|. (c << 16n) : U32))}
    case _: W.fail(W.Bytes & U32, "truncated ZSTD 24-bit word")

def push_le16(+v: U32, acc: W.Bytes) -> W.Bytes:
  ((v >> 8n) .&. 255 : U32) <> (v .&. 255 : U32) <> acc

def push_le24(+v: U32, acc: W.Bytes) -> W.Bytes:
  ((v >> 16n) .&. 255 : U32) <> ((v >> 8n) .&. 255 : U32) <> (v .&. 255 : U32) <> acc

def push_le32(+v: U32, acc: W.Bytes) -> W.Bytes:
  ((v >> 24n) .&. 255 : U32) <> ((v >> 16n) .&. 255 : U32) <> ((v >> 8n) .&. 255 : U32) <> (v .&. 255 : U32) <> acc

# =============================================================================
# 2. Exact 64-bit arithmetic and XXH64 (seed = 0)
# =============================================================================

type U64 is Data:
  U64{hi: U32, lo: U32}

def add64(a: U64, b: U64) -> U64:
  U64{ah, +al} = a
  U64{bh, bl} = b
  +lo = (al + bl : U32)
  carry = Bool.to_u32(U32.is_lt(lo, al))
  U64{(ah + bh + carry : U32), lo}

def sub64(a: U64, b: U64) -> U64:
  U64{ah, +al} = a
  U64{bh, +bl} = b
  borrow = Bool.to_u32(U32.is_lt(al, bl))
  U64{(ah - bh - borrow : U32), (al - bl : U32)}

def xor64(a: U64, b: U64) -> U64:
  U64{ah, al} = a
  U64{bh, bl} = b
  U64{(ah .^. bh : U32), (al .^. bl : U32)}

def mul64(a: U64, b: U64) -> U64:
  U64{ah, +al} = a
  U64{bh, +bl} = b
  +a0 = (al .&. 65535 : U32)
  +a1 = (al >> 16n : U32)
  +b0 = (bl .&. 65535 : U32)
  +b1 = (bl >> 16n : U32)
  +p00 = (a0 * b0 : U32)
  +p01 = (a0 * b1 : U32)
  +p10 = (a1 * b0 : U32)
  p11 = (a1 * b1 : U32)
  +mid = ((p00 >> 16n) + (p01 .&. 65535) + (p10 .&. 65535) : U32)
  lo = ((p00 .&. 65535) .|. ((mid .&. 65535) << 16n) : U32)
  hi_low = (p11 + (p01 >> 16n) + (p10 >> 16n) + (mid >> 16n) : U32)
  hi = (hi_low + (ah * bl) + (al * bh) : U32)
  U64{hi, lo}

# Rotate left by r where 1 <= r <= 31, comp = 32 - r.
def rotl64(x: U64, +r: Nat, +comp: Nat) -> U64:
  U64{+hi, +lo} = x
  U64{((hi << r) .|. (lo >> comp) : U32), ((lo << r) .|. (hi >> comp) : U32)}

def shr64_29(x: U64) -> U64:
  U64{+hi, lo} = x
  U64{(hi >> 29n : U32), ((lo >> 29n) .|. (hi << 3n) : U32)}

def shr64_32(x: U64) -> U64:
  U64{hi, _} = x
  U64{0, hi}

def shr64_33(x: U64) -> U64:
  U64{hi, _} = x
  U64{0, (hi >> 1n : U32)}

def prime64_1() -> U64:
  U64{2654435761, 2246822535}

def prime64_2() -> U64:
  U64{3266489917, 668265295}

def prime64_3() -> U64:
  U64{374761393, 2654435833}

def prime64_4() -> U64:
  U64{2246822519, 3266489955}

def prime64_5() -> U64:
  U64{668265263, 374761413}

def xxh_round(acc: U64, lane: U64) -> U64:
  mul64(rotl64(add64(acc, mul64(lane, prime64_2())), 31n, 1n), prime64_1())

def xxh_merge_round(acc: U64, val: U64) -> U64:
  v = xxh_round(U64{0, 0}, val)
  add64(mul64(xor64(acc, v), prime64_1()), prime64_4())

def u64_lo(x: U64) -> U32:
  U64{_, lo} = x
  lo

def xxh_avalanche(h0: U64) -> U32:
  +h1 = h0
  +h2 = mul64(xor64(h1, shr64_33(h1)), prime64_2())
  +h3 = mul64(xor64(h2, shr64_29(h2)), prime64_3())
  u64_lo(xor64(h3, shr64_32(h3)))

def xxh_tail1(bs: W.Bytes, h: U64) -> U32:
  match bs:
    case Nil{}: xxh_avalanche(h)
    case b <> rest:
      k = mul64(U64{0, b}, prime64_5())
      next = mul64(rotl64(xor64(h, k), 11n, 21n), prime64_1())
      xxh_tail1(rest, next)

def xxh_tail4(bs: W.Bytes, h: U64) -> U32:
  match bs:
    case a <> b <> c <> d <> rest:
      w = (a .|. (b << 8n) .|. (c << 16n) .|. (d << 24n) : U32)
      k = mul64(U64{0, w}, prime64_1())
      next = add64(mul64(rotl64(xor64(h, k), 23n, 9n), prime64_2()), prime64_3())
      xxh_tail1(rest, next)
    case rest: xxh_tail1(rest, h)

def xxh_tail8(bs: W.Bytes, h: U64) -> U32:
  match bs:
    case a <> b <> c <> d <> e <> f <> g <> i <> rest:
      lo = (a .|. (b << 8n) .|. (c << 16n) .|. (d << 24n) : U32)
      hi = (e .|. (f << 8n) .|. (g << 16n) .|. (i << 24n) : U32)
      k = xxh_round(U64{0, 0}, U64{hi, lo})
      next = add64(mul64(rotl64(xor64(h, k), 27n, 5n), prime64_1()), prime64_4())
      xxh_tail8(rest, next)
    case rest: xxh_tail4(rest, h)

def xxh_finish_stripes(+v1: U64, +v2: U64, +v3: U64, +v4: U64, len_hi: U32, len_lo: U32, rest: W.Bytes) -> U32:
  s1 = add64(rotl64(v1, 1n, 31n), rotl64(v2, 7n, 25n))
  s2 = add64(rotl64(v3, 12n, 20n), rotl64(v4, 18n, 14n))
  h0 = add64(s1, s2)
  h1 = xxh_merge_round(h0, v1)
  h2 = xxh_merge_round(h1, v2)
  h3 = xxh_merge_round(h2, v3)
  h4 = xxh_merge_round(h3, v4)
  xxh_tail8(rest, add64(h4, U64{len_hi, len_lo}))

def xxh_read8(bs: W.Bytes) -> Maybe<&1, W.Bytes & U64>:
  match bs:
    case a <> b <> c <> d <> e <> f <> g <> i <> rest:
      lo = (a .|. (b << 8n) .|. (c << 16n) .|. (d << 24n) : U32)
      hi = (e .|. (f << 8n) .|. (g << 16n) .|. (i << 24n) : U32)
      Some{(rest, U64{hi, lo})}
    case _: None{}

type StripeRead is Data:
  NoStripe{}
  GotStripe{l1: U64, l2: U64, l3: U64, l4: U64, rest: W.Bytes}

def xxh_read32_4(l1: U64, l2: U64, l3: U64, m4: Maybe<&1, W.Bytes & U64>) -> StripeRead:
  match m4:
    case None{}: NoStripe{}
    case Some{Tuple{rest, l4}}: GotStripe{l1, l2, l3, l4, rest}

def xxh_read32_3(l1: U64, l2: U64, m3: Maybe<&1, W.Bytes & U64>) -> StripeRead:
  match m3:
    case None{}: NoStripe{}
    case Some{Tuple{r3, l3}}: xxh_read32_4(l1, l2, l3, xxh_read8(r3))

def xxh_read32_2(l1: U64, m2: Maybe<&1, W.Bytes & U64>) -> StripeRead:
  match m2:
    case None{}: NoStripe{}
    case Some{Tuple{r2, l2}}: xxh_read32_3(l1, l2, xxh_read8(r2))

def xxh_read32(bs: W.Bytes) -> StripeRead:
  match bs:
    case a <> b <> c <> d <> e <> f <> g <> i <> r1:
      lo = (a .|. (b << 8n) .|. (c << 16n) .|. (d << 24n) : U32)
      hi = (e .|. (f << 8n) .|. (g << 16n) .|. (i << 24n) : U32)
      xxh_read32_2(U64{hi, lo}, xxh_read8(r1))
    case _: NoStripe{}

def xxh_stripes(fuel: Nat, v1: U64, v2: U64, v3: U64, v4: U64, +acc_len: U32, +bs: W.Bytes, st: StripeRead) -> U32:
  match fuel st:
    case _ NoStripe{}:
      rem = W.count(U32, bs)
      xxh_finish_stripes(v1, v2, v3, v4, 0, (acc_len + rem : U32), bs)
    case 0n _:
      rem = W.count(U32, bs)
      xxh_finish_stripes(v1, v2, v3, v4, 0, (acc_len + rem : U32), bs)
    case 1n+p GotStripe{l1, l2, l3, l4, +rest}:
      nv1 = xxh_round(v1, l1)
      nv2 = xxh_round(v2, l2)
      nv3 = xxh_round(v3, l3)
      nv4 = xxh_round(v4, l4)
      xxh_stripes(p, nv1, nv2, nv3, nv4, (acc_len + 32 : U32), rest, xxh_read32(rest))

def xxh_start(+bs: W.Bytes, st: StripeRead) -> U32:
  match st:
    case NoStripe{}:
      len = W.count(U32, bs)
      xxh_tail8(bs, add64(prime64_5(), U64{0, len}))
    case GotStripe{l1, l2, l3, l4, +rest}:
      v1 = xxh_round(add64(prime64_1(), prime64_2()), l1)
      v2 = xxh_round(prime64_2(), l2)
      v3 = xxh_round(U64{0, 0}, l3)
      v4 = xxh_round(sub64(U64{0, 0}, prime64_1()), l4)
      # Fuel: rest has at most 2^32 bytes -> count/32 + 1 stripes.
      total = W.count(U32, rest)
      xxh_stripes(U32.to_nat(((total >> 5n) + 1 : U32)), v1, v2, v3, v4, 32, rest, xxh_read32(rest))

def xxh64_low32(+bytes: W.Bytes) -> U32:
  xxh_start(bytes, xxh_read32(bytes))

# =============================================================================
# 3. Checkpointed Output Window (O(log n) seek, O(1) emit, overlapping copy)
# =============================================================================

type Output is Data:
  Out{size: U32, checkpoints: Index.Index(W.Bytes), reversed: W.Bytes}

def out_empty() -> Output:
  Out{0, Nil{}, Nil{}}

def out_size(out: Output) -> U32:
  Out{n, _, _} = out
  n

def out_bytes(out: Output) -> W.Bytes:
  Out{_, _, rev} = out
  List.reverse(&2, U32, rev)

def out_remember(n: U32, checkpoints: Index.Index(W.Bytes), +rev: W.Bytes, boundary: Bool) -> Output:
  match boundary:
    case True{}: Out{n, Index.push(W.Bytes, rev, checkpoints), rev}
    case False{}: Out{n, checkpoints, rev}

def out_emit(b: U32, out: Output) -> Output:
  Out{n, checkpoints, rev} = out
  +size = (n + 1 : U32)
  out_remember(size, checkpoints, b <> rev, U32.is_zero((size .&. 63 : U32)))

def out_emit_rle(n: Nat, +b: U32, out: Output) -> Output:
  match n:
    case 0n: out
    case 1n+p: out_emit_rle(p, b, out_emit(b, out))

def out_emit_list(bs: W.Bytes, out: Output) -> Output:
  match bs:
    case Nil{}: out
    case h <> t: out_emit_list(t, out_emit(h, out))

def out_emit_take(bs: W.Bytes, n: U32, out: Output) -> W.R(W.Bytes & Output):
  match bs n:
    case rest 0: Done{(rest, out)}
    case h <> t k: out_emit_take(t, (k - 1 : U32), out_emit(h, out))
    case Nil{} _: W.fail(W.Bytes & Output, "truncated ZSTD literals")

def out_from_checkpoint(found: Maybe<&2, W.Bytes>, skip: U32) -> W.R(W.Bytes):
  match found:
    case None{}: W.fail(W.Bytes, "ZSTD copy outside decoded history")
    case Some{rev}: W.skip(skip, rev)

def out_history(out: Output, +end: U32, recent: Bool) -> W.R(W.Bytes):
  Out{size, checkpoints, rev} = out
  match recent:
    case True{}: W.skip((size - end : U32), rev)
    case False{}:
      +skip = ((0 - end) .&. 63 : U32)
      index = ((size >> 6n) - ((end + skip) >> 6n) : U32)
      out_from_checkpoint(Index.seek(W.Bytes, checkpoints, index), skip)

def out_window(bs: W.Bytes, n: U32, acc: W.Bytes) -> W.R(W.Bytes):
  match bs n:
    case _ 0: Done{acc}
    case h <> t k: out_window(t, (k - 1 : U32), h <> acc)
    case Nil{} _: W.fail(W.Bytes, "truncated ZSTD copy source")

def out_replay(n: Nat, bytes: W.Bytes, +cycle: W.Bytes, out: Output) -> W.R(Output):
  match n:
    case 0n: Done{out}
    case 1n+p:
      match bytes:
        case h <> t: out_replay(p, t, cycle, out_emit(h, out))
        case Nil{}:
          match cycle:
            case +h <> +t: out_replay(p, t, h <> t, out_emit(h, out))
            case Nil{}: W.fail(Output, "empty ZSTD copy source")

def out_copy(+n: U32, +offset: U32, +out: Output) -> W.R(Output):
  Out{+size, _, _} = out
  +span = U32.min(n, offset)
  +end = (size - offset + span : U32)
  do W.R<Output>:
    source : W.Bytes <- out_history(out, end, U32.is_lt((size - end : U32), 64))
    +bytes : W.Bytes <- out_window(source, span, Nil{})
    out_replay(U32.to_nat(n), bytes, bytes, out)

# =============================================================================
# 4. Forward LSB-first bitstream reader (for FSE distribution headers)
# =============================================================================

type FwdBits is Data:
  FwdBits{bytes: W.Bytes, cur: U32, avail: U32}

def fwd_init(bs: W.Bytes) -> FwdBits:
  FwdBits{bs, 0, 0}

def fwd_rest(fb: FwdBits) -> W.Bytes:
  FwdBits{bs, _, _} = fb
  bs

def fwd_refill_step(fuel: Nat, need: Bool, fb: FwdBits, +n: U32) -> W.R(FwdBits):
  match fuel need fb:
    case _ False{} f: Done{f}
    case 0n True{} _: W.fail(FwdBits, "ZSTD forward bit refill overflow")
    case 1n+p True{} FwdBits{bs, cur, +avail}:
      match bs:
        case Nil{}: W.fail(FwdBits, "truncated ZSTD FSE header")
        case b <> rest:
          +na = (avail + 8 : U32)
          nc = (cur .|. shl(b, avail) : U32)
          fwd_refill_step(p, U32.is_lt(na, n), FwdBits{rest, nc, na}, n)

def fwd_read_fin(r: W.R(FwdBits), +n: U32) -> W.R(FwdBits & U32):
  match r:
    case Fail{e}: Fail{e}
    case Done{FwdBits{bs, +cur, avail}}:
      val = (cur .&. mask_bits(n) : U32)
      Done{(FwdBits{bs, shr(cur, n), (avail - n : U32)}, val)}

def fwd_read(fb: FwdBits, +n: U32) -> W.R(FwdBits & U32):
  FwdBits{bs, cur, +avail} = fb
  fwd_read_fin(fwd_refill_step(4n, U32.is_lt(avail, n), FwdBits{bs, cur, avail}, n), n)

# =============================================================================
# 5. Reverse MSB-first bitstream reader (FSE weights, Huffman, Sequences)
# =============================================================================

type RevBits is Data:
  RevBits{rev: W.Bytes, buf: U32, avail: U32, total_left: U32}

def rev_left(rb: RevBits) -> U32:
  RevBits{_, _, _, left} = rb
  left

def rev_init_byte(b: U32, rest: W.Bytes, len: U32) -> W.R(RevBits):
  match b:
    case 0: W.fail(RevBits, "ZSTD bitstream missing sentinel bit")
    case +nonzero:
      +hb = highbit(nonzero)
      buf = (nonzero .&. mask_bits(hb) : U32)
      total = (((len - 1) << 3n) + hb : U32)
      Done{RevBits{rest, buf, hb, total}}

def rev_init_rev(rev: W.Bytes, len: U32) -> W.R(RevBits):
  match rev:
    case Nil{}: W.fail(RevBits, "empty ZSTD reverse bitstream")
    case b <> rest: rev_init_byte(b, rest, len)

def rev_init(bs: W.Bytes, len: U32) -> W.R(RevBits):
  rev_init_rev(List.reverse(&2, U32, bs), len)

def rev_refill_step(fuel: Nat, need: Bool, rb: RevBits, +n: U32) -> RevBits:
  match fuel need:
    case 0n _: rb
    case _ False{}: rb
    case 1n+p True{}:
      RevBits{rev, buf, avail, total} = rb
      match rev:
        case Nil{}: RevBits{Nil{}, buf, avail, total}
        case b <> rest:
          +na = (avail + 8 : U32)
          nb = ((buf << 8n) .|. b : U32)
          rev_refill_step(p, U32.is_lt(na, n), RevBits{rest, nb, na, total}, n)

def rev_refill(rb: RevBits, +n: U32) -> RevBits:
  RevBits{rev, buf, +avail, total} = rb
  rev_refill_step(3n, U32.is_lt(avail, n), RevBits{rev, buf, avail, total}, n)

def rev_read_small_extract(rb: RevBits, +n: U32) -> W.R(RevBits & U32):
  RevBits{rev, +buf, +avail, total} = rb
  +shift = (avail - n : U32)
  val = (shr(buf, shift) .&. mask_bits(n) : U32)
  nbuf = (buf .&. mask_bits(shift) : U32)
  Done{(RevBits{rev, nbuf, shift, (total - n : U32)}, val)}

def rev_read_small_go(ok: Bool, rb: RevBits, +n: U32) -> W.R(RevBits & U32):
  match ok:
    case False{}: W.fail(RevBits & U32, "ZSTD bitstream underflow")
    case True{}: rev_read_small_extract(rev_refill(rb, n), n)

def rev_read_small(rb: RevBits, +n: U32) -> W.R(RevBits & U32):
  RevBits{rev, buf, avail, +total} = rb
  rev_read_small_go(U32.is_le(n, total), RevBits{rev, buf, avail, total}, n)

def rev_read_hi_fin(r: W.R(RevBits & U32), hi: U32, rem: U32) -> W.R(RevBits & U32):
  match r:
    case Fail{e}: Fail{e}
    case Done{Tuple{rb2, lo}}: Done{(rb2, (shl(hi, rem) .|. lo : U32))}

def rev_read_hi(r: W.R(RevBits & U32), +rem: U32) -> W.R(RevBits & U32):
  match r:
    case Fail{e}: Fail{e}
    case Done{Tuple{rb1, hi}}: rev_read_hi_fin(rev_read_small(rb1, rem), hi, rem)

def rev_read_split(big: Bool, rb: RevBits, +n: U32) -> W.R(RevBits & U32):
  match big:
    case False{}: rev_read_small(rb, n)
    case True{}: rev_read_hi(rev_read_small(rb, 16), (n - 16 : U32))

def rev_read(rb: RevBits, +n: U32) -> W.R(RevBits & U32):
  match n:
    case 0: Done{(rb, 0)}
    case +k: rev_read_split(U32.is_gt(k, 16), rb, k)

def rev_peek_val(enough: Bool, rev: W.Bytes, +buf: U32, +avail: U32, total: U32, +n: U32) -> (RevBits & U32):
  match enough:
    case True{}:
      val = (shr(buf, (avail - n : U32)) .&. mask_bits(n) : U32)
      (RevBits{rev, buf, avail, total}, val)
    case False{}:
      val = (shl(buf, (n - avail : U32)) .&. mask_bits(n) : U32)
      (RevBits{rev, buf, avail, total}, val)

def rev_peek_after(rb: RevBits, +n: U32) -> (RevBits & U32):
  RevBits{rev, buf, +avail, total} = rb
  rev_peek_val(U32.is_ge(avail, n), rev, buf, avail, total, n)

def rev_peek(rb: RevBits, +n: U32) -> (RevBits & U32):
  rev_peek_after(rev_refill(rb, n), n)

def rev_consume_go(ok: Bool, rev: W.Bytes, buf: U32, +avail: U32, total: U32, +n: U32) -> W.R(RevBits):
  match ok:
    case False{}: W.fail(RevBits, "ZSTD Huffman bitstream underflow")
    case True{}:
      +na = (avail - n : U32)
      nbuf = (buf .&. mask_bits(na) : U32)
      Done{RevBits{rev, nbuf, na, (total - n : U32)}}

def rev_consume(rb: RevBits, +n: U32) -> W.R(RevBits):
  RevBits{rev, buf, avail, +total} = rb
  rev_consume_go(U32.is_le(n, total), rev, buf, avail, total, n)


# =============================================================================
# 6. FSE distribution header parser and decoding table builder
# =============================================================================

type FseHeader is Data:
  FseHeader{rest: W.Bytes, al: U32, probs: List<&2, U32>}

# Encoded probs: 0 => -1 (less than 1), 1 => 0 (absent), k >= 2 => k - 1.
def fse_push_zeros(r: U32, acc: List<&2, U32>) -> List<&2, U32>:
  match r:
    case 0: acc
    case 1: 1 <> acc
    case 2: 1 <> 1 <> acc
    case _: 1 <> 1 <> 1 <> acc

type ZrOut is Data:
  ZrOut{fb: FwdBits, sym: U32, acc: List<&2, U32>}

type ZrState is Type:
  ZrDone{res: W.R(ZrOut)}
  ZrCont{fb: FwdBits, sym: U32, acc: List<&2, U32>}

def fse_zr_check(ok: Bool, more: Bool, fb: FwdBits, sym: U32, acc: List<&2, U32>) -> ZrState:
  match ok more:
    case False{} _: ZrDone{W.fail(ZrOut, "ZSTD FSE symbol count exceeds max")}
    case True{} False{}: ZrDone{Done{ZrOut{fb, sym, acc}}}
    case True{} True{}: ZrCont{fb, sym, acc}

def fse_zr_step(r: W.R(FwdBits & U32), max_sym: U32, sym: U32, acc: List<&2, U32>) -> ZrState:
  match r:
    case Fail{e}: ZrDone{Fail{e}}
    case Done{pair}:
      (fb2, k0) = pair
      +k = {k0 : U32}
      +nsym = (sym + k : U32)
      nacc = fse_push_zeros(k, acc)
      fse_zr_check(U32.is_le(nsym, (max_sym + 1 : U32)), U32.is_eq(k, 3), fb2, nsym, nacc)

def fse_zr_loop(fuel: Nat, +max_sym: U32, st: ZrState) -> W.R(ZrOut):
  match fuel st:
    case _ ZrDone{res}: res
    case 0n ZrCont{_, _, _}: W.fail(ZrOut, "ZSTD FSE zero run overflow")
    case 1n+p ZrCont{fb, sym, acc}:
      fse_zr_loop(p, max_sym, fse_zr_step(fwd_read(fb, 2), max_sym, sym, acc))

def fse_val_hi_fin(r: W.R(FwdBits & U32), small: U32, low_bits: U32, +threshold: U32, max_val: U32) -> W.R(FwdBits & U32):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (fb2, hi) = pair
      +full = (small .|. shl(hi, low_bits) : U32)
      val = Bool.pick(U32, U32.is_ge(full, threshold), (full - max_val : U32), full)
      Done{(fb2, val)}

def fse_val_small_chk(is_small: Bool, fb: FwdBits, small: U32, low_bits: U32, threshold: U32, max_val: U32) -> W.R(FwdBits & U32):
  match is_small:
    case True{}: Done{(fb, small)}
    case False{}: fse_val_hi_fin(fwd_read(fb, 1), small, low_bits, threshold, max_val)

def fse_val_small_fin(r: W.R(FwdBits & U32), low_bits: U32, threshold: U32, +max_val: U32) -> W.R(FwdBits & U32):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (fb1, small0) = pair
      +small = {small0 : U32}
      fse_val_small_chk(U32.is_lt(small, max_val), fb1, small, low_bits, threshold, max_val)

def fse_read_val(fb: FwdBits, +remaining: U32, +threshold: U32, +nb_bits: U32) -> W.R(FwdBits & U32):
  +max_val = ((shl(threshold, 1) - 1) - remaining : U32)
  +low_bits = (nb_bits - 1 : U32)
  fse_val_small_fin(fwd_read(fb, low_bits), low_bits, threshold, max_val)

type FseHdrState is Type:
  FhDone{res: W.R(FseHeader)}
  FhCont{fb: FwdBits, rem: U32, thresh: U32, nb: U32, sym: U32, prev_zero: Bool, acc: List<&2, U32>}

def fse_hdr_next(done: Bool, shrink: Bool, fb: FwdBits, al: U32, +rem: U32, thresh: U32, nb: U32, sym: U32, pz: Bool, acc: List<&2, U32>) -> FseHdrState:
  match done shrink:
    case True{} _: FhDone{Done{FseHeader{fwd_rest(fb), al, List.reverse(&2, U32, acc)}}}
    case False{} True{}:
      +nnb = (highbit(rem) + 1 : U32)
      nthresh = shl(1, (nnb - 1 : U32))
      FhCont{fb, rem, nthresh, nnb, sym, pz, acc}
    case False{} False{}:
      FhCont{fb, rem, thresh, nb, sym, pz, acc}

def fse_hdr_apply_val(r: W.R(FwdBits & U32), al: U32, +rem: U32, +thresh: U32, nb: U32, sym: U32, acc: List<&2, U32>) -> FseHdrState:
  match r:
    case Fail{e}: FhDone{Fail{e}}
    case Done{pair}:
      (fb2, val) = pair
      match val:
        case 0:
          +nrem = (rem - 1 : U32)
          fse_hdr_next(U32.is_eq(nrem, 1), U32.is_lt(nrem, thresh), fb2, al, nrem, thresh, nb, (sym + 1 : U32), False{}, 0 <> acc)
        case 1:
          fse_hdr_next(False{}, False{}, fb2, al, rem, thresh, nb, (sym + 1 : U32), True{}, 1 <> acc)
        case +k:
          +nrem = (rem - (k - 1) : U32)
          fse_hdr_next(U32.is_eq(nrem, 1), U32.is_lt(nrem, thresh), fb2, al, nrem, thresh, nb, (sym + 1 : U32), False{}, k <> acc)

def fse_hdr_after_zr_chk(ok: Bool, fb: FwdBits, al: U32, +rem: U32, +thresh: U32, +nb: U32, sym: U32, acc: List<&2, U32>) -> FseHdrState:
  match ok:
    case False{}: FhDone{W.fail(FseHeader, "ZSTD FSE symbol count exceeds max")}
    case True{}: fse_hdr_apply_val(fse_read_val(fb, rem, thresh, nb), al, rem, thresh, nb, sym, acc)

def fse_hdr_after_zr(zr: W.R(ZrOut), max_sym: U32, al: U32, rem: U32, thresh: U32, nb: U32) -> FseHdrState:
  match zr:
    case Fail{e}: FhDone{Fail{e}}
    case Done{ZrOut{fb, +sym, acc}}:
      fse_hdr_after_zr_chk(U32.is_le(sym, max_sym), fb, al, rem, thresh, nb, sym, acc)

def fse_hdr_step(pz: Bool, fb: FwdBits, +max_sym: U32, al: U32, rem: U32, thresh: U32, nb: U32, +sym: U32, acc: List<&2, U32>) -> FseHdrState:
  match pz:
    case True{}: fse_hdr_after_zr(fse_zr_loop(U32.to_nat((max_sym + 2 : U32)), max_sym, ZrCont{fb, sym, acc}), max_sym, al, rem, thresh, nb)
    case False{}: fse_hdr_after_zr_chk(U32.is_le(sym, max_sym), fb, al, rem, thresh, nb, sym, acc)

def fse_hdr_loop(fuel: Nat, +max_sym: U32, +al: U32, st: FseHdrState) -> W.R(FseHeader):
  match fuel st:
    case _ FhDone{res}: res
    case 0n FhCont{_, _, _, _, _, _, _}: W.fail(FseHeader, "ZSTD FSE distribution did not terminate")
    case 1n+p FhCont{fb, rem, thresh, nb, sym, pz, acc}:
      fse_hdr_loop(p, max_sym, al, fse_hdr_step(pz, fb, max_sym, al, rem, thresh, nb, sym, acc))

def fse_hdr_start_chk(ok: Bool, fb: FwdBits, +max_sym: U32, +al: U32) -> W.R(FseHeader):
  match ok:
    case False{}: W.fail(FseHeader, "ZSTD FSE accuracy log exceeds limit")
    case True{}:
      +tsize = shl(1, al)
      fse_hdr_loop(U32.to_nat((max_sym + 2 : U32)), max_sym, al, FhCont{fb, (tsize + 1 : U32), tsize, (al + 1 : U32), 0, False{}, Nil{}})

def fse_hdr_start(r: W.R(FwdBits & U32), max_sym: U32, max_al: U32) -> W.R(FseHeader):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (fb, raw) = pair
      +al = (raw + 5 : U32)
      fse_hdr_start_chk(U32.is_le(al, max_al), fb, max_sym, al)

def read_fse_header(bs: W.Bytes, max_sym: U32, max_al: U32) -> W.R(FseHeader):
  fse_hdr_start(fwd_read(fwd_init(bs), 4), max_sym, max_al)

# =============================================================================
# 7. FSE decoding table builder (O(1) flat Array<U32> entries)
# =============================================================================

type FseTable is Type:
  FseTable{al: U32, entries: Array<U32>}

def fse_rle_table(sym: U32) -> FseTable:
  a = [0 : U32^0n]
  a[0] <- sym
  FseTable{0, a}

type FsePhase1 is Type:
  Fp1{sym_arr: Array<U32>, sym_next: Array<U32>, high_next: U32}

def fse_p1_neg(ok: Bool, +s: U32, sym_arr: Array<U32>, sym_next: Array<U32>, +high_next: U32) -> W.R(FsePhase1):
  match ok:
    case False{}: W.fail(FsePhase1, "ZSTD FSE high-threshold underflow")
    case True{}:
      +idx = (high_next - 1 : U32)
      sym_arr[idx] <- s
      sym_next[s] <- 1
      Done{Fp1{sym_arr, sym_next, idx}}

def fse_p1_step(p: U32, +s: U32, sym_arr: Array<U32>, sym_next: Array<U32>, +high_next: U32) -> W.R(FsePhase1):
  match p:
    case 0: fse_p1_neg(U32.is_gt(high_next, 0), s, sym_arr, sym_next, high_next)
    case 1: Done{Fp1{sym_arr, sym_next, high_next}}
    case k:
      sym_next[s] <- (k - 1 : U32)
      Done{Fp1{sym_arr, sym_next, high_next}}

def fse_p1_loop(probs: List<&2, U32>, +s: U32, st: W.R(FsePhase1)) -> W.R(FsePhase1):
  match probs st:
    case _ Fail{e}: Fail{e}
    case Nil{} Done{fp}: Done{fp}
    case p <> tail Done{Fp1{sym_arr, sym_next, high_next}}:
      fse_p1_loop(tail, (s + 1 : U32), fse_p1_step(p, s, sym_arr, sym_next, high_next))

def fse_adv_chk(fuel: Nat, skip: Bool, pos: U32, +step: U32, +mask: U32, +high_next: U32) -> U32:
  match fuel skip:
    case _ False{}: pos
    case 0n True{}: pos
    case 1n+p True{}:
      +npos = ((pos + step) .&. mask : U32)
      fse_adv_chk(p, U32.is_ge(npos, high_next), npos, step, mask, high_next)

def fse_advance(+tsize: U32, pos: U32, +step: U32, +mask: U32, +high_next: U32) -> U32:
  +npos = ((pos + step) .&. mask : U32)
  fse_adv_chk(U32.to_nat(tsize), U32.is_ge(npos, high_next), npos, step, mask, high_next)

def fse_spread_sym(cnt: Nat, +s: U32, +tsize: U32, +step: U32, +mask: U32, +high_next: U32, +pos: U32, sym_arr: Array<U32>) -> (U32 & Array<U32>):
  match cnt:
    case 0n: (pos, sym_arr)
    case 1n+p:
      sym_arr[pos] <- s
      npos = fse_advance(tsize, pos, step, mask, high_next)
      fse_spread_sym(p, s, tsize, step, mask, high_next, npos, sym_arr)

def fse_p2_step(p: U32, s: U32, tsize: U32, step: U32, mask: U32, high_next: U32, st: U32 & Array<U32>) -> (U32 & Array<U32>):
  match p st:
    case 0 s0: s0
    case 1 s0: s0
    case k pair:
      (pos, sym_arr) = pair
      fse_spread_sym(U32.to_nat((k - 1 : U32)), s, tsize, step, mask, high_next, pos, sym_arr)

def fse_p2_loop(probs: List<&2, U32>, +s: U32, +tsize: U32, +step: U32, +mask: U32, +high_next: U32, st: U32 & Array<U32>) -> (U32 & Array<U32>):
  match probs:
    case Nil{}: st
    case p <> tail:
      fse_p2_loop(tail, (s + 1 : U32), tsize, step, mask, high_next, fse_p2_step(p, s, tsize, step, mask, high_next, st))

type FsePhase3 is Type:
  Fp3{sym_arr: Array<U32>, sym_next: Array<U32>, entries: Array<U32>}

def fse_p3_put(+u: U32, +al: U32, +tsize: U32, +s: U32, sym_arr: Array<U32>, sn_r: Array<U32> & U32, entries: Array<U32>) -> FsePhase3:
  (sym_next, ns0) = sn_r
  +ns = {ns0 : U32}
  sym_next[s] <- (ns + 1 : U32)
  +nb = (al - highbit(ns) : U32)
  base = (shl(ns, nb) - tsize : U32)
  entry = (s .|. (nb << 8n) .|. (base << 16n) : U32)
  entries[u] <- entry
  Fp3{sym_arr, sym_next, entries}

def fse_p3_step(+u: U32, al: U32, tsize: U32, sa_r: Array<U32> & U32, sym_next: Array<U32>, entries: Array<U32>) -> FsePhase3:
  (sym_arr, s0) = sa_r
  +s = {s0 : U32}
  fse_p3_put(u, al, tsize, s, sym_arr, sym_next[s], entries)

def fse_p3_loop(fuel: Nat, +u: U32, +al: U32, +tsize: U32, st: FsePhase3) -> FseTable:
  match fuel st:
    case 0n Fp3{_, _, entries}: FseTable{al, entries}
    case 1n+p Fp3{sym_arr, sym_next, entries}:
      fse_p3_loop(p, (u + 1 : U32), al, tsize, fse_p3_step(u, al, tsize, sym_arr[u], sym_next, entries))

def fse_p2_fin(ok: Bool, +al: U32, +tsize: U32, sym_arr: Array<U32>, sym_next: Array<U32>) -> W.R(FseTable):
  match ok:
    case False{}: W.fail(FseTable, "corrupt ZSTD FSE symbol spread")
    case True{}:
      entries = Array.new(U32, U32.to_nat(al), 0)
      Done{fse_p3_loop(U32.to_nat(tsize), 0, al, tsize, Fp3{sym_arr, sym_next, entries})}

def fse_p2_check(r: U32 & Array<U32>, al: U32, tsize: U32, sym_next: Array<U32>) -> W.R(FseTable):
  (pos, sym_arr) = r
  fse_p2_fin(U32.is_zero(pos), al, tsize, sym_arr, sym_next)

def fse_after_p1(r: W.R(FsePhase1), +al: U32, +tsize: U32, probs: List<&2, U32>) -> W.R(FseTable):
  match r:
    case Fail{e}: Fail{e}
    case Done{Fp1{sym_arr, sym_next, high_next}}:
      step = ((tsize >> 1n) + (tsize >> 3n) + 3 : U32)
      mask = (tsize - 1 : U32)
      fse_p2_check(fse_p2_loop(probs, 0, tsize, step, mask, high_next, (0, sym_arr)), al, tsize, sym_next)

def build_fse_table(+al: U32, +probs: List<&2, U32>) -> W.R(FseTable):
  +tsize = shl(1, al)
  sym_arr = Array.new(U32, U32.to_nat(al), 0)
  sym_next = Array.new(U32, 6n, 0)
  fse_after_p1(fse_p1_loop(probs, 0, Done{Fp1{sym_arr, sym_next, tsize}}), al, tsize, probs)

def fse_table_get_fin(al: U32, r: Array<U32> & U32) -> (FseTable & U32):
  (entries, v) = r
  (FseTable{al, entries}, v)

def fse_table_get(tbl: FseTable, i: U32) -> (FseTable & U32):
  FseTable{al, entries} = tbl
  fse_table_get_fin(al, entries[i])

# =============================================================================
# 8. Huffman tree description (Direct 4-bit & 2-state FSE) and stream decoder
# =============================================================================

type HuffTable is Type:
  HuffTable{max_bits: U32, entries: Array<U32>}

def huff_get_fin(mb: U32, r: Array<U32> & U32) -> (HuffTable & U32):
  (entries, v) = r
  (HuffTable{mb, entries}, v)

def huff_get(tbl: HuffTable, i: U32) -> (HuffTable & U32):
  HuffTable{mb, entries} = tbl
  huff_get_fin(mb, entries[i])

# Direct 4-bit weights (headerByte >= 128)
def huff_direct_loop(bs: W.Bytes, rem: U32, acc: List<&2, U32>) -> W.R(W.Bytes & List<&2, U32>):
  match bs rem:
    case rest 0: Done{(rest, List.reverse(&2, U32, acc))}
    case b <> rest 1:
      Done{(rest, List.reverse(&2, U32, (b >> 4n : U32) <> acc))}
    case +b <> rest k:
      huff_direct_loop(rest, (k - 2 : U32), (b .&. 15 : U32) <> (b >> 4n : U32) <> acc)
    case Nil{} _: W.fail(W.Bytes & List<&2, U32>, "truncated ZSTD direct Huffman weights")

# 2-state interleaved FSE weight decoder (headerByte < 128)
type FseWState is Type:
  FwDone{res: W.R(List<&2, U32>)}
  FwCont{tbl: FseTable, rb: RevBits, s1: U32, s2: U32, cnt: U32, acc: List<&2, U32>}

def fw_finish_last(ok: Bool, sym: U32, acc: List<&2, U32>) -> FseWState:
  match ok:
    case False{}: FwDone{W.fail(List<&2, U32>, "ZSTD Huffman weight count exceeds 255")}
    case True{}: FwDone{Done{List.reverse(&2, U32, sym <> acc)}}

def fw_end_with_state(tbl_r: FseTable & U32, cnt: U32, acc: List<&2, U32>) -> FseWState:
  (_, entry) = tbl_r
  fw_finish_last(U32.is_le(cnt, 255), (entry .&. 255 : U32), acc)

def fw_after_r2(r: W.R(RevBits & U32), tbl: FseTable, s1: U32, base2: U32, cnt: U32, acc: List<&2, U32>) -> FseWState:
  match r:
    case Fail{e}: FwDone{Fail{e}}
    case Done{pair}:
      (rb2, bits2) = pair
      FwCont{tbl, rb2, s1, (base2 + bits2 : U32), cnt, acc}

def fw_step2_chk(ok_cnt: Bool, under: Bool, tbl: FseTable, rb: RevBits, +s1: U32, nb2: U32, base2: U32, +cnt: U32, acc: List<&2, U32>) -> FseWState:
  match ok_cnt under:
    case False{} _: FwDone{W.fail(List<&2, U32>, "ZSTD Huffman weight count exceeds 255")}
    case True{} True{}: fw_end_with_state(fse_table_get(tbl, s1), (cnt + 1 : U32), acc)
    case True{} False{}: fw_after_r2(rev_read(rb, nb2), tbl, s1, base2, cnt, acc)

def fw_step2(tbl_r: FseTable & U32, +rb: RevBits, s1: U32, +cnt: U32, acc: List<&2, U32>) -> FseWState:
  (tbl, e20) = tbl_r
  +e2 = {e20 : U32}
  sym2 = (e2 .&. 255 : U32)
  +nb2 = ((e2 >> 8n) .&. 255 : U32)
  base2 = (e2 >> 16n : U32)
  +ncnt = (cnt + 1 : U32)
  fw_step2_chk(U32.is_le(ncnt, 255), U32.is_lt(rev_left(rb), nb2), tbl, rb, s1, nb2, base2, ncnt, sym2 <> acc)

def fw_after_r1(r: W.R(RevBits & U32), tbl: FseTable, base1: U32, +s2: U32, cnt: U32, acc: List<&2, U32>) -> FseWState:
  match r:
    case Fail{e}: FwDone{Fail{e}}
    case Done{pair}:
      (rb1, bits1) = pair
      fw_step2(fse_table_get(tbl, s2), rb1, (base1 + bits1 : U32), cnt, acc)

def fw_step1_chk(ok_cnt: Bool, under: Bool, tbl: FseTable, rb: RevBits, +s2: U32, nb1: U32, base1: U32, +cnt: U32, acc: List<&2, U32>) -> FseWState:
  match ok_cnt under:
    case False{} _: FwDone{W.fail(List<&2, U32>, "ZSTD Huffman weight count exceeds 255")}
    case True{} True{}: fw_end_with_state(fse_table_get(tbl, s2), (cnt + 1 : U32), acc)
    case True{} False{}: fw_after_r1(rev_read(rb, nb1), tbl, base1, s2, cnt, acc)

def fw_step1(tbl_r: FseTable & U32, +rb: RevBits, s2: U32, +cnt: U32, acc: List<&2, U32>) -> FseWState:
  (tbl, e10) = tbl_r
  +e1 = {e10 : U32}
  sym1 = (e1 .&. 255 : U32)
  +nb1 = ((e1 >> 8n) .&. 255 : U32)
  base1 = (e1 >> 16n : U32)
  +ncnt = (cnt + 1 : U32)
  fw_step1_chk(U32.is_le(ncnt, 255), U32.is_lt(rev_left(rb), nb1), tbl, rb, s2, nb1, base1, ncnt, sym1 <> acc)

def fw_loop(fuel: Nat, st: FseWState) -> W.R(List<&2, U32>):
  match fuel st:
    case _ FwDone{res}: res
    case 0n FwCont{_, _, _, _, _, _}: W.fail(List<&2, U32>, "ZSTD FSE Huffman weight loop exceeded limit")
    case 1n+p FwCont{tbl, rb, s1, s2, cnt, acc}:
      fw_loop(p, fw_step1(fse_table_get(tbl, s1), rb, s2, cnt, acc))

def fw_start_s2(r: W.R(RevBits & U32), tbl: FseTable, s1: U32) -> W.R(List<&2, U32>):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rb2, s2) = pair
      fw_loop(256n, FwCont{tbl, rb2, s1, s2, 0, Nil{}})

def fw_start_s1(r: W.R(RevBits & U32), tbl: FseTable, al: U32) -> W.R(List<&2, U32>):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rb1, s1) = pair
      fw_start_s2(rev_read(rb1, al), tbl, s1)

def fw_start_rb(r: W.R(RevBits), tbl: FseTable, +al: U32) -> W.R(List<&2, U32>):
  match r:
    case Fail{e}: Fail{e}
    case Done{rb}: fw_start_s1(rev_read(rb, al), tbl, al)

def fw_after_tbl(r: W.R(FseTable), +al: U32, +stream: W.Bytes) -> W.R(List<&2, U32>):
  match r:
    case Fail{e}: Fail{e}
    case Done{tbl}: fw_start_rb(rev_init(stream, W.count(U32, stream)), tbl, al)

def fw_after_hdr(r: W.R(FseHeader)) -> W.R(List<&2, U32>):
  match r:
    case Fail{e}: Fail{e}
    case Done{FseHeader{stream, +al, probs}}:
      fw_after_tbl(build_fse_table(al, probs), al, stream)

# Build Huffman table from decoded weights (excluding derived last symbol).
type HuffSum is Type:
  HSum{wsum: U32, n: U32, rank_cnt: Array<U32>}

def huff_sum_inc(+w: U32, wsum: U32, n: U32, r: Array<U32> & U32) -> W.R(HuffSum):
  (rc, old) = r
  rc[w] <- (old + 1 : U32)
  Done{HSum{(wsum + shl(1, (w - 1 : U32)) : U32), (n + 1 : U32), rc}}

def huff_sum_step(ok: Bool, +w: U32, wsum: U32, n: U32, rc: Array<U32>) -> W.R(HuffSum):
  match ok w:
    case False{} _: W.fail(HuffSum, "ZSTD Huffman weight exceeds 11")
    case True{} 0: Done{HSum{wsum, (n + 1 : U32), rc}}
    case True{} +nz: huff_sum_inc(nz, wsum, n, rc[nz])

def huff_sum_loop(ws: List<&2, U32>, st: W.R(HuffSum)) -> W.R(HuffSum):
  match ws st:
    case _ Fail{e}: Fail{e}
    case Nil{} Done{hs}: Done{hs}
    case +w <> tail Done{HSum{wsum, n, rc}}:
      huff_sum_loop(tail, huff_sum_step(U32.is_le(w, 11), w, wsum, n, rc))

type RankBuild is Type:
  RBuild{rc: Array<U32>, rs: Array<U32>, cur: U32}

def huff_rank_step(+w: U32, r: Array<U32> & U32, rs: Array<U32>, +cur: U32) -> RankBuild:
  (rc, cnt) = r
  rs[w] <- cur
  ncur = (cur + (cnt * shl(1, (w - 1 : U32))) : U32)
  RBuild{rc, rs, ncur}

def huff_rank_loop(fuel: Nat, +w: U32, st: RankBuild) -> RankBuild:
  match fuel st:
    case 0n rb: rb
    case 1n+p RBuild{rc, rs, cur}:
      huff_rank_loop(p, (w + 1 : U32), huff_rank_step(w, rc[w], rs, cur))

def huff_fill_span(cnt: Nat, +pos: U32, +entry: U32, entries: Array<U32>) -> Array<U32>:
  match cnt:
    case 0n: entries
    case 1n+p:
      entries[pos] <- entry
      huff_fill_span(p, (pos + 1 : U32), entry, entries)

type HuffFill is Type:
  HFill{rs: Array<U32>, entries: Array<U32>}

def huff_put_sym_go(+w: U32, sym: U32, max_bits: U32, r: Array<U32> & U32, entries: Array<U32>) -> HuffFill:
  (rs, pos0) = r
  +pos = {pos0 : U32}
  +span = shl(1, (w - 1 : U32))
  nb = (max_bits + 1 - w : U32)
  entry = (sym .|. (nb << 8n) : U32)
  rs[w] <- (pos + span : U32)
  HFill{rs, huff_fill_span(U32.to_nat(span), pos, entry, entries)}

def huff_put_sym(w: U32, sym: U32, max_bits: U32, hf: HuffFill) -> HuffFill:
  match w hf:
    case 0 h: h
    case +nz HFill{rs, entries}: huff_put_sym_go(nz, sym, max_bits, rs[nz], entries)

def huff_fill_loop(ws: List<&2, U32>, +sym: U32, +max_bits: U32, hf: HuffFill) -> HuffFill:
  match ws:
    case Nil{}: hf
    case w <> tail: huff_fill_loop(tail, (sym + 1 : U32), max_bits, huff_put_sym(w, sym, max_bits, hf))

def huff_extract_table(max_bits: U32, hf: HuffFill) -> HuffTable:
  HFill{_, entries} = hf
  HuffTable{max_bits, entries}

def huff_build_chk_total(ok: Bool, +max_bits: U32, n: U32, last_w: U32, ws: List<&2, U32>, rs: Array<U32>) -> W.R(HuffTable):
  match ok:
    case False{}: W.fail(HuffTable, "ZSTD Huffman table size mismatch")
    case True{}:
      entries = Array.new(U32, U32.to_nat(max_bits), 0)
      hf1 = huff_fill_loop(ws, 0, max_bits, HFill{rs, entries})
      hf2 = huff_put_sym(last_w, n, max_bits, hf1)
      Done{huff_extract_table(max_bits, hf2)}

def huff_build_after_rank(rb: RankBuild, +max_bits: U32, n: U32, last_w: U32, ws: List<&2, U32>) -> W.R(HuffTable):
  RBuild{_, rs, total} = rb
  huff_build_chk_total(U32.is_eq(total, shl(1, max_bits)), max_bits, n, last_w, ws, rs)

def huff_build_inc_last(+max_bits: U32, n: U32, +last_w: U32, ws: List<&2, U32>, r: Array<U32> & U32) -> W.R(HuffTable):
  (rc, old) = r
  rc[last_w] <- (old + 1 : U32)
  rs = Array.new(U32, 4n, 0)
  huff_build_after_rank(huff_rank_loop(U32.to_nat(max_bits), 1, RBuild{rc, rs, 0}), max_bits, n, last_w, ws)

def huff_build_chk_left(ok: Bool, +max_bits: U32, n: U32, leftover: U32, ws: List<&2, U32>, rc: Array<U32>) -> W.R(HuffTable):
  match ok:
    case False{}: W.fail(HuffTable, "ZSTD Huffman leftover weight not power of two")
    case True{}:
      +last_w = (highbit(leftover) + 1 : U32)
      huff_build_inc_last(max_bits, n, last_w, ws, rc[last_w])

def huff_build_chk_sum(ok: Bool, +wsum: U32, n: U32, ws: List<&2, U32>, rc: Array<U32>) -> W.R(HuffTable):
  match ok:
    case False{}: W.fail(HuffTable, "ZSTD Huffman empty or invalid weights")
    case True{}:
      +max_bits = (highbit(wsum) + 1 : U32)
      +leftover = (shl(1, max_bits) - wsum : U32)
      pow2 = U32.is_gt(leftover, 0) && U32.is_zero((leftover .&. (leftover - 1) : U32))
      huff_build_chk_left(U32.is_le(max_bits, 11) && pow2, max_bits, n, leftover, ws, rc)

def huff_build_after_sum(r: W.R(HuffSum), ws: List<&2, U32>) -> W.R(HuffTable):
  match r:
    case Fail{e}: Fail{e}
    case Done{HSum{+wsum, +n, rc}}:
      huff_build_chk_sum(U32.is_gt(n, 0) && U32.is_le(n, 255) && U32.is_gt(wsum, 0), wsum, n, ws, rc)

def build_huff_table(+ws: List<&2, U32>) -> W.R(HuffTable):
  rc = Array.new(U32, 4n, 0)
  huff_build_after_sum(huff_sum_loop(ws, Done{HSum{0, 0, rc}}), ws)

def huff_pair_res(r: W.R(HuffTable), rest: W.Bytes) -> W.R(W.Bytes & HuffTable):
  match r:
    case Fail{e}: Fail{e}
    case Done{tbl}: Done{(rest, tbl)}

def huff_after_direct(r: W.R(W.Bytes & List<&2, U32>)) -> W.R(W.Bytes & HuffTable):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rest, ws) = pair
      huff_pair_res(build_huff_table(ws), rest)

def huff_after_fse_ws(r: W.R(List<&2, U32>), rest: W.Bytes) -> W.R(W.Bytes & HuffTable):
  match r:
    case Fail{e}: Fail{e}
    case Done{ws}: huff_pair_res(build_huff_table(ws), rest)

def huff_after_fse_take(r: W.R(W.Bytes & W.Bytes)) -> W.R(W.Bytes & HuffTable):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rest, payload) = pair
      huff_after_fse_ws(fw_after_hdr(read_fse_header(payload, 12, 6)), rest)

def huff_parse_hdr(direct: Bool, +hb: U32, rest: W.Bytes) -> W.R(W.Bytes & HuffTable):
  match direct hb:
    case True{} k: huff_after_direct(huff_direct_loop(rest, (k - 127 : U32), Nil{}))
    case False{} 0: W.fail(W.Bytes & HuffTable, "ZSTD Huffman FSE size is zero")
    case False{} k: huff_after_fse_take(W.take_go(rest, k, Nil{}))

def parse_huff_table(bs: W.Bytes) -> W.R(W.Bytes & HuffTable):
  match bs:
    case Nil{}: W.fail(W.Bytes & HuffTable, "truncated ZSTD Huffman tree header")
    case +hb <> rest: huff_parse_hdr(U32.is_ge(hb, 128), hb, rest)

# Huffman reverse bitstream decoder (accumulates bytes in reverse onto acc_rev)
type HuffDecState is Type:
  HdErr{err: U32 & String}
  HdCont{tbl: HuffTable, rb: RevBits, acc: W.Bytes}

def huff_dec_after_consume(r: W.R(RevBits), tbl: HuffTable, sym: U32, acc: W.Bytes) -> HuffDecState:
  match r:
    case Fail{e}: HdErr{e}
    case Done{rb2}: HdCont{tbl, rb2, sym <> acc}

def huff_dec_chk_nb(ok: Bool, tbl: HuffTable, rb: RevBits, sym: U32, nb: U32, acc: W.Bytes) -> HuffDecState:
  match ok:
    case False{}: HdErr{(22, "Parquet: invalid ZSTD Huffman code length")}
    case True{}: huff_dec_after_consume(rev_consume(rb, nb), tbl, sym, acc)

def huff_dec_after_get(tr: HuffTable & U32, rb: RevBits, acc: W.Bytes) -> HuffDecState:
  (tbl, entry0) = tr
  +entry = {entry0 : U32}
  sym = (entry .&. 255 : U32)
  +nb = (entry >> 8n : U32)
  huff_dec_chk_nb(U32.is_gt(nb, 0), tbl, rb, sym, nb, acc)

def huff_dec_after_peek(pr: RevBits & U32, tbl: HuffTable, acc: W.Bytes) -> HuffDecState:
  (rb1, code) = pr
  huff_dec_after_get(huff_get(tbl, code), rb1, acc)

def huff_dec_loop(fuel: Nat, +mb: U32, st: HuffDecState) -> W.R(HuffTable & (RevBits & W.Bytes)):
  match fuel st:
    case _ HdErr{e}: Fail{e}
    case 0n HdCont{tbl, rb, acc}: Done{(tbl, (rb, acc))}
    case 1n+p HdCont{tbl, rb, acc}:
      huff_dec_loop(p, mb, huff_dec_after_peek(rev_peek(rb, mb), tbl, acc))

def huff_dec_chk_end(ok: Bool, tbl: HuffTable, acc: W.Bytes) -> W.R(HuffTable & W.Bytes):
  match ok:
    case False{}: W.fail(HuffTable & W.Bytes, "ZSTD Huffman stream trailing bits")
    case True{}: Done{(tbl, acc)}

def huff_dec_fin(r: W.R(HuffTable & (RevBits & W.Bytes))) -> W.R(HuffTable & W.Bytes):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (tbl, pair2) = pair
      (rb, acc) = pair2
      huff_dec_chk_end(U32.is_zero(rev_left(rb)), tbl, acc)

def huff_dec_with_rb(r: W.R(RevBits), count: U32, tbl: HuffTable, acc: W.Bytes) -> W.R(HuffTable & W.Bytes):
  match r:
    case Fail{e}: Fail{e}
    case Done{rb}:
      HuffTable{+mb, entries} = tbl
      huff_dec_fin(huff_dec_loop(U32.to_nat(count), mb, HdCont{HuffTable{mb, entries}, rb, acc}))

def decode_huff_stream(count: U32, tbl: HuffTable, stream: W.Bytes, slen: U32, acc: W.Bytes) -> W.R(HuffTable & W.Bytes):
  match count slen:
    case 0 0: Done{(tbl, acc)}
    case c l: huff_dec_with_rb(rev_init(stream, l), c, tbl, acc)



# =============================================================================
# 9. Predefined FSE distributions and LL / ML code tables (RFC 8878)
# =============================================================================

# Encoded probs: 0 => -1, 1 => 0, k >= 2 => k - 1.
def predef_ll_probs() -> List<&2, U32>:
  [5, 4, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 2, 2, 2, 3, 3, 3, 3, 3, 3, 3, 3, 3, 4, 3, 2, 2, 2, 2, 2, 0, 0, 0, 0]

def predef_of_probs() -> List<&2, U32>:
  [2, 2, 2, 2, 2, 2, 3, 3, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 0, 0, 0, 0, 0]

def predef_ml_probs() -> List<&2, U32>:
  [2, 5, 4, 3, 3, 3, 3, 3, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 0, 0, 0, 0, 0, 0, 0]

type CodeInfo is Data:
  CodeInfo{base: U32, bits: U32}

def ll_mid_info(d: U32) -> CodeInfo:
  match d:
    case 0: CodeInfo{16, 1}
    case 1: CodeInfo{18, 1}
    case 2: CodeInfo{20, 1}
    case 3: CodeInfo{22, 1}
    case 4: CodeInfo{24, 2}
    case 5: CodeInfo{28, 2}
    case 6: CodeInfo{32, 3}
    case 7: CodeInfo{40, 3}
    case _: CodeInfo{48, 4}

def ll_hi_info(ok: Bool, code: U32) -> W.R(CodeInfo):
  match ok:
    case False{}: W.fail(CodeInfo, "invalid ZSTD literals length code")
    case True{}:
      +nb = (code - 19 : U32)
      Done{CodeInfo{shl(1, nb), nb}}

def ll_ge16_info(mid: Bool, +code: U32) -> W.R(CodeInfo):
  match mid:
    case True{}: Done{ll_mid_info((code - 16 : U32))}
    case False{}: ll_hi_info(U32.is_le(code, 35), code)

def ll_code_info_go(small: Bool, +code: U32) -> W.R(CodeInfo):
  match small:
    case True{}: Done{CodeInfo{code, 0}}
    case False{}: ll_ge16_info(U32.is_le(code, 24), code)

def ll_code_info(+code: U32) -> W.R(CodeInfo):
  ll_code_info_go(U32.is_le(code, 15), code)

def ml_mid_info(d: U32) -> CodeInfo:
  match d:
    case 0: CodeInfo{35, 1}
    case 1: CodeInfo{37, 1}
    case 2: CodeInfo{39, 1}
    case 3: CodeInfo{41, 1}
    case 4: CodeInfo{43, 2}
    case 5: CodeInfo{47, 2}
    case 6: CodeInfo{51, 3}
    case 7: CodeInfo{59, 3}
    case 8: CodeInfo{67, 4}
    case 9: CodeInfo{83, 4}
    case _: CodeInfo{99, 5}

def ml_hi_info(ok: Bool, code: U32) -> W.R(CodeInfo):
  match ok:
    case False{}: W.fail(CodeInfo, "invalid ZSTD match length code")
    case True{}:
      +nb = (code - 36 : U32)
      Done{CodeInfo{(shl(1, nb) + 3 : U32), nb}}

def ml_ge32_info(mid: Bool, +code: U32) -> W.R(CodeInfo):
  match mid:
    case True{}: Done{ml_mid_info((code - 32 : U32))}
    case False{}: ml_hi_info(U32.is_le(code, 52), code)

def ml_code_info_go(small: Bool, +code: U32) -> W.R(CodeInfo):
  match small:
    case True{}: Done{CodeInfo{(code + 3 : U32), 0}}
    case False{}: ml_ge32_info(U32.is_le(code, 42), code)

def ml_code_info(+code: U32) -> W.R(CodeInfo):
  ml_code_info_go(U32.is_le(code, 31), code)

# =============================================================================
# 10. Literals section decoder (Raw, RLE, Compressed 1/4-stream, Treeless)
# =============================================================================

type LitOut is Type:
  LitOut{rest: W.Bytes, literals: W.Bytes, lit_len: U32, huff: Maybe<&1, HuffTable>}

def lit_raw_done(r: W.R(W.Bytes & W.Bytes), rsize: U32, huff: Maybe<&1, HuffTable>) -> W.R(LitOut):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rest, lits) = pair
      Done{LitOut{rest, lits, rsize, huff}}

def lit_raw_checked(ok: Bool, +rsize: U32, rest: W.Bytes, huff: Maybe<&1, HuffTable>) -> W.R(LitOut):
  match ok:
    case False{}: W.fail(LitOut, "ZSTD raw literals exceed block limit")
    case True{}: lit_raw_done(W.take_go(rest, rsize, Nil{}), rsize, huff)

def lit_rle_checked(ok: Bool, +rsize: U32, rest: W.Bytes, huff: Maybe<&1, HuffTable>) -> W.R(LitOut):
  match ok rest:
    case False{} _: W.fail(LitOut, "ZSTD RLE literals exceed block limit")
    case True{} Nil{}: W.fail(LitOut, "truncated ZSTD RLE literal byte")
    case True{} b <> more:
      Done{LitOut{more, repeat_byte_rev(U32.to_nat(rsize), b, Nil{}), rsize, huff}}

def lit_raw_or_rle(is_rle: Bool, +rsize: U32, max_blk: U32, rest: W.Bytes, huff: Maybe<&1, HuffTable>) -> W.R(LitOut):
  match is_rle:
    case False{}: lit_raw_checked(U32.is_le(rsize, max_blk), rsize, rest, huff)
    case True{}: lit_rle_checked(U32.is_le(rsize, max_blk), rsize, rest, huff)

def lit_parse_rr(is_rle: Bool, sfmt: U32, b0: U32, rest: W.Bytes, max_blk: U32, huff: Maybe<&1, HuffTable>) -> W.R(LitOut):
  match sfmt rest:
    case 0 more: lit_raw_or_rle(is_rle, (b0 >> 3n : U32), max_blk, more, huff)
    case 2 more: lit_raw_or_rle(is_rle, (b0 >> 3n : U32), max_blk, more, huff)
    case 1 b1 <> more: lit_raw_or_rle(is_rle, ((b0 >> 4n) .|. (b1 << 4n) : U32), max_blk, more, huff)
    case 3 b1 <> b2 <> more:
      lit_raw_or_rle(is_rle, ((b0 >> 4n) .|. (b1 << 4n) .|. (b2 << 12n) : U32), max_blk, more, huff)
    case _ _: W.fail(LitOut, "truncated ZSTD literals header")

# 4-stream Huffman helper
def lit_4s_fin(r: W.R(HuffTable & W.Bytes), rest: W.Bytes, rsize: U32) -> W.R(LitOut):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (tbl, acc_rev) = pair
      Done{LitOut{rest, List.reverse(&2, U32, acc_rev), rsize, Some{tbl}}}

def lit_4s_s4(r: W.R(HuffTable & W.Bytes), seg4: U32, b4: W.Bytes, s4: U32, rest: W.Bytes, rsize: U32) -> W.R(LitOut):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (tbl, acc3) = pair
      lit_4s_fin(decode_huff_stream(seg4, tbl, b4, s4, acc3), rest, rsize)

def lit_4s_s3(r: W.R(HuffTable & W.Bytes), seg: U32, seg4: U32, b3: W.Bytes, s3: U32, b4: W.Bytes, s4: U32, rest: W.Bytes, rsize: U32) -> W.R(LitOut):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (tbl, acc2) = pair
      lit_4s_s4(decode_huff_stream(seg, tbl, b3, s3, acc2), seg4, b4, s4, rest, rsize)

def lit_4s_s2(r: W.R(HuffTable & W.Bytes), +seg: U32, seg4: U32, b2: W.Bytes, s2: U32, b3: W.Bytes, s3: U32, b4: W.Bytes, s4: U32, rest: W.Bytes, rsize: U32) -> W.R(LitOut):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (tbl, acc1) = pair
      lit_4s_s3(decode_huff_stream(seg, tbl, b2, s2, acc1), seg, seg4, b3, s3, b4, s4, rest, rsize)

def lit_4s_split3(r: W.R(W.Bytes & W.Bytes), +seg: U32, seg4: U32, b1: W.Bytes, s1: U32, b2: W.Bytes, s2: U32, s3: U32, s4: U32, tbl: HuffTable, rest: W.Bytes, rsize: U32) -> W.R(LitOut):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (b4, b3) = pair
      lit_4s_s2(decode_huff_stream(seg, tbl, b1, s1, Nil{}), seg, seg4, b2, s2, b3, s3, b4, s4, rest, rsize)

def lit_4s_split2(r: W.R(W.Bytes & W.Bytes), seg: U32, seg4: U32, b1: W.Bytes, s1: U32, s2: U32, +s3: U32, s4: U32, tbl: HuffTable, rest: W.Bytes, rsize: U32) -> W.R(LitOut):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rem2, b2) = pair
      lit_4s_split3(W.take_go(rem2, s3, Nil{}), seg, seg4, b1, s1, b2, s2, s3, s4, tbl, rest, rsize)

def lit_4s_split1(r: W.R(W.Bytes & W.Bytes), seg: U32, seg4: U32, s1: U32, +s2: U32, s3: U32, s4: U32, tbl: HuffTable, rest: W.Bytes, rsize: U32) -> W.R(LitOut):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rem1, b1) = pair
      lit_4s_split2(W.take_go(rem1, s2, Nil{}), seg, seg4, b1, s1, s2, s3, s4, tbl, rest, rsize)

def lit_4s_chk(ok: Bool, +rsize: U32, +seg: U32, +s1: U32, s2: U32, s3: U32, s4: U32, body: W.Bytes, tbl: HuffTable, rest: W.Bytes) -> W.R(LitOut):
  match ok:
    case False{}: W.fail(LitOut, "invalid ZSTD 4-stream Huffman jump table")
    case True{}:
      seg4 = (rsize - (3 * seg) : U32)
      lit_4s_split1(W.take_go(body, s1, Nil{}), seg, seg4, s1, s2, s3, s4, tbl, rest, rsize)

def lit_4s_jump(streams: W.Bytes, +slen: U32, +rsize: U32, tbl: HuffTable, rest: W.Bytes) -> W.R(LitOut):
  match streams:
    case a0 <> a1 <> b0 <> b1 <> c0 <> c1 <> body:
      +s1 = (a0 .|. (a1 << 8n) : U32)
      +s2 = (b0 .|. (b1 << 8n) : U32)
      +s3 = (c0 .|. (c1 << 8n) : U32)
      +sum3 = (s1 + s2 + s3 : U32)
      +rem_len = (slen - 6 : U32)
      +seg = ((rsize + 3) >> 2n : U32)
      ok = U32.is_ge(slen, 6) && U32.is_le(sum3, rem_len) && U32.is_le((3 * seg : U32), rsize)
      lit_4s_chk(ok, rsize, seg, s1, s2, s3, (rem_len - sum3 : U32), body, tbl, rest)
    case _: W.fail(LitOut, "truncated ZSTD 4-stream Huffman jump table")

def lit_run_streams(four: Bool, +streams: W.Bytes, +rsize: U32, tbl: HuffTable, rest: W.Bytes) -> W.R(LitOut):
  match four:
    case False{}:
      slen = W.count(U32, streams)
      lit_4s_fin(decode_huff_stream(rsize, tbl, streams, slen, Nil{}), rest, rsize)
    case True{}:
      slen = W.count(U32, streams)
      lit_4s_jump(streams, slen, rsize, tbl, rest)

def lit_after_tree(r: W.R(W.Bytes & HuffTable), four: Bool, rsize: U32, rest: W.Bytes) -> W.R(LitOut):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (streams, tbl) = pair
      lit_run_streams(four, streams, rsize, tbl, rest)

def lit_with_payload(treeless: Bool, four: Bool, rsize: U32, payload: W.Bytes, rest: W.Bytes, huff: Maybe<&1, HuffTable>) -> W.R(LitOut):
  match treeless huff:
    case False{} _: lit_after_tree(parse_huff_table(payload), four, rsize, rest)
    case True{} None{}: W.fail(LitOut, "ZSTD treeless literals without prior Huffman table")
    case True{} Some{tbl}: lit_run_streams(four, payload, rsize, tbl, rest)

def lit_after_take_comp(r: W.R(W.Bytes & W.Bytes), treeless: Bool, four: Bool, rsize: U32, huff: Maybe<&1, HuffTable>) -> W.R(LitOut):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rest, payload) = pair
      lit_with_payload(treeless, four, rsize, payload, rest, huff)

def lit_comp_checked(ok: Bool, treeless: Bool, four: Bool, rsize: U32, csize: U32, rest: W.Bytes, huff: Maybe<&1, HuffTable>) -> W.R(LitOut):
  match ok:
    case False{}: W.fail(LitOut, "ZSTD compressed literals exceed block limit")
    case True{}: lit_after_take_comp(W.take_go(rest, csize, Nil{}), treeless, four, rsize, huff)

def lit_parse_comp(treeless: Bool, sfmt: U32, b0: U32, rest: W.Bytes, max_blk: U32, huff: Maybe<&1, HuffTable>) -> W.R(LitOut):
  match sfmt rest:
    case 0 b1 <> b2 <> more:
      +hdr = ((b0 >> 4n) .|. (b1 << 4n) .|. (b2 << 12n) : U32)
      +rsize = (hdr .&. 1023 : U32)
      csize = ((hdr >> 10n) .&. 1023 : U32)
      lit_comp_checked(U32.is_le(rsize, max_blk), treeless, False{}, rsize, csize, more, huff)
    case 1 b1 <> b2 <> more:
      +hdr = ((b0 >> 4n) .|. (b1 << 4n) .|. (b2 << 12n) : U32)
      +rsize = (hdr .&. 1023 : U32)
      csize = ((hdr >> 10n) .&. 1023 : U32)
      lit_comp_checked(U32.is_le(rsize, max_blk), treeless, True{}, rsize, csize, more, huff)
    case 2 b1 <> b2 <> b3 <> more:
      +hdr = ((b0 >> 4n) .|. (b1 << 4n) .|. (b2 << 12n) .|. (b3 << 20n) : U32)
      +rsize = (hdr .&. 16383 : U32)
      csize = ((hdr >> 14n) .&. 16383 : U32)
      lit_comp_checked(U32.is_le(rsize, max_blk), treeless, True{}, rsize, csize, more, huff)
    case 3 b1 <> +b2 <> b3 <> b4 <> more:
      +rsize = ((b0 >> 4n) .|. (b1 << 4n) .|. ((b2 .&. 63) << 12n) : U32)
      csize = ((b2 >> 6n) .|. (b3 << 2n) .|. (b4 << 10n) : U32)
      lit_comp_checked(U32.is_le(rsize, max_blk), treeless, True{}, rsize, csize, more, huff)
    case _ _: W.fail(LitOut, "truncated ZSTD compressed literals header")

def lit_dispatch(ltype: U32, sfmt: U32, b0: U32, rest: W.Bytes, max_blk: U32, huff: Maybe<&1, HuffTable>) -> W.R(LitOut):
  match ltype:
    case 0: lit_parse_rr(False{}, sfmt, b0, rest, max_blk, huff)
    case 1: lit_parse_rr(True{}, sfmt, b0, rest, max_blk, huff)
    case 2: lit_parse_comp(False{}, sfmt, b0, rest, max_blk, huff)
    case _: lit_parse_comp(True{}, sfmt, b0, rest, max_blk, huff)

def decode_literals(bs: W.Bytes, max_blk: U32, huff: Maybe<&1, HuffTable>) -> W.R(LitOut):
  match bs:
    case Nil{}: W.fail(LitOut, "truncated ZSTD literals section")
    case +b0 <> rest:
      lit_dispatch((b0 .&. 3 : U32), ((b0 >> 2n) .&. 3 : U32), b0, rest, max_blk, huff)

# =============================================================================
# 11. Sequences section decoder (tables, reverse bitstream, repeat offsets)
# =============================================================================

def seq_table_rle_chk(ok: Bool, sym: U32, rest: W.Bytes) -> W.R(W.Bytes & FseTable):
  match ok:
    case False{}: W.fail(W.Bytes & FseTable, "ZSTD RLE sequence symbol out of range")
    case True{}: Done{(rest, fse_rle_table(sym))}

def seq_table_pair(r: W.R(FseTable), rest: W.Bytes) -> W.R(W.Bytes & FseTable):
  match r:
    case Fail{e}: Fail{e}
    case Done{tbl}: Done{(rest, tbl)}

def seq_table_after_hdr(r: W.R(FseHeader)) -> W.R(W.Bytes & FseTable):
  match r:
    case Fail{e}: Fail{e}
    case Done{FseHeader{rest, al, probs}}: seq_table_pair(build_fse_table(al, probs), rest)

def decode_seq_table(mode: U32, bs: W.Bytes, +max_sym: U32, max_al: U32, pre_al: U32, pre_probs: List<&2, U32>, prev: Maybe<&1, FseTable>) -> W.R(W.Bytes & FseTable):
  match mode bs prev:
    case 0 rest _: seq_table_pair(build_fse_table(pre_al, pre_probs), rest)
    case 1 Nil{} _: W.fail(W.Bytes & FseTable, "truncated ZSTD RLE sequence symbol")
    case 1 +sym <> rest _: seq_table_rle_chk(U32.is_le(sym, max_sym), sym, rest)
    case 2 rest _: seq_table_after_hdr(read_fse_header(rest, max_sym, max_al))
    case _ _ None{}: W.fail(W.Bytes & FseTable, "ZSTD repeat sequence table without prior table")
    case _ rest Some{tbl}: Done{(rest, tbl)}

# Repeat offsets (RFC 8878 §3.1.1.5)
type RepOut is Data:
  RepOut{actual_off: U32, r1: U32, r2: U32, r3: U32}

def resolve_rep_minus1(ok: Bool, +r1: U32, r2: U32) -> W.R(RepOut):
  match ok:
    case False{}: W.fail(RepOut, "ZSTD repeat offset became zero")
    case True{}:
      +off = (r1 - 1 : U32)
      Done{RepOut{off, off, r1, r2}}

def resolve_rep_zero(off_val: U32, +r1: U32, +r2: U32, +r3: U32) -> W.R(RepOut):
  match off_val:
    case 1: Done{RepOut{r2, r2, r1, r3}}
    case 2: Done{RepOut{r3, r3, r1, r2}}
    case _: resolve_rep_minus1(U32.is_gt(r1, 1), r1, r2)

def resolve_rep_nz(off_val: U32, +r1: U32, +r2: U32, +r3: U32) -> W.R(RepOut):
  match off_val:
    case 1: Done{RepOut{r1, r1, r2, r3}}
    case 2: Done{RepOut{r2, r2, r1, r3}}
    case _: Done{RepOut{r3, r3, r1, r2}}

def resolve_rep_small(lit_zero: Bool, off_val: U32, r1: U32, r2: U32, r3: U32) -> W.R(RepOut):
  match lit_zero:
    case True{}: resolve_rep_zero(off_val, r1, r2, r3)
    case False{}: resolve_rep_nz(off_val, r1, r2, r3)

def resolve_offset_go(is_new: Bool, +off_val: U32, lit_len: U32, r1: U32, r2: U32, r3: U32) -> W.R(RepOut):
  match is_new:
    case True{}:
      +off = (off_val - 3 : U32)
      Done{RepOut{off, off, r1, r2}}
    case False{}: resolve_rep_small(U32.is_zero(lit_len), off_val, r1, r2, r3)

def resolve_offset(+off_val: U32, lit_len: U32, r1: U32, r2: U32, r3: U32) -> W.R(RepOut):
  resolve_offset_go(U32.is_gt(off_val, 3), off_val, lit_len, r1, r2, r3)

# Sequence execution state
type SeqCtx is Data:
  SeqCtx{
    rb: RevBits,
    ll_st: U32,
    of_st: U32,
    ml_st: U32,
    lits: W.Bytes,
    lits_left: U32,
    r1: U32,
    r2: U32,
    r3: U32,
    out: Output,
    rem_blk: U32,
    rem_exp: U32
  }

type SeqTables is Type:
  SeqTables{ll: FseTable, of: FseTable, ml: FseTable}

type SeqLoopRes is Type:
  SeqRes{tables: SeqTables, r1: U32, r2: U32, r3: U32, out: Output, rem_exp: U32}

type SeqStepState is Type:
  SeqErr{err: U32 & String}
  SeqCont{tables: SeqTables, ctx: SeqCtx}

def seq_upd_of(r: W.R(RevBits & U32), of_base: U32, ll_st: U32, ml_st: U32, tbls: SeqTables, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32) -> SeqStepState:
  match r:
    case Fail{e}: SeqErr{e}
    case Done{pair}:
      (rb, bits) = pair
      SeqCont{tbls, SeqCtx{rb, ll_st, (of_base + bits : U32), ml_st, lits, lits_left, r1, r2, r3, out, rem_blk, rem_exp}}

def seq_upd_ml(r: W.R(RevBits & U32), ml_base: U32, of_nb: U32, of_base: U32, ll_st: U32, tbls: SeqTables, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32) -> SeqStepState:
  match r:
    case Fail{e}: SeqErr{e}
    case Done{pair}:
      (rb, bits) = pair
      seq_upd_of(rev_read(rb, of_nb), of_base, ll_st, (ml_base + bits : U32), tbls, lits, lits_left, r1, r2, r3, out, rem_blk, rem_exp)

def seq_upd_ll(r: W.R(RevBits & U32), ll_base: U32, ml_nb: U32, ml_base: U32, of_nb: U32, of_base: U32, tbls: SeqTables, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32) -> SeqStepState:
  match r:
    case Fail{e}: SeqErr{e}
    case Done{pair}:
      (rb, bits) = pair
      seq_upd_ml(rev_read(rb, ml_nb), ml_base, of_nb, of_base, (ll_base + bits : U32), tbls, lits, lits_left, r1, r2, r3, out, rem_blk, rem_exp)

def seq_after_copy(r: W.R(Output), more: Bool, rb: RevBits, ll_nb: U32, ll_base: U32, ml_nb: U32, ml_base: U32, of_nb: U32, of_base: U32, tbls: SeqTables, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, rem_blk: U32, rem_exp: U32) -> SeqStepState:
  match r more:
    case Fail{e} _: SeqErr{e}
    case Done{out2} False{}:
      SeqCont{tbls, SeqCtx{rb, 0, 0, 0, lits, lits_left, r1, r2, r3, out2, rem_blk, rem_exp}}
    case Done{out2} True{}:
      seq_upd_ll(rev_read(rb, ll_nb), ll_base, ml_nb, ml_base, of_nb, of_base, tbls, lits, lits_left, r1, r2, r3, out2, rem_blk, rem_exp)

def seq_copy_chk(ok: Bool, +match_len: U32, actual_off: U32, out1: Output, more: Bool, rb: RevBits, ll_nb: U32, ll_base: U32, ml_nb: U32, ml_base: U32, of_nb: U32, of_base: U32, tbls: SeqTables, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, rem_blk1: U32, rem_exp1: U32) -> SeqStepState:
  match ok:
    case False{}: SeqErr{(22, "Parquet: invalid ZSTD match offset or length")}
    case True{}:
      seq_after_copy(out_copy(match_len, actual_off, out1), more, rb, ll_nb, ll_base, ml_nb, ml_base, of_nb, of_base, tbls, lits, lits_left, r1, r2, r3, (rem_blk1 - match_len : U32), (rem_exp1 - match_len : U32))

def seq_after_lits(r: W.R(W.Bytes & Output), +match_len: U32, +actual_off: U32, win_size: U32, more: Bool, rb: RevBits, ll_nb: U32, ll_base: U32, ml_nb: U32, ml_base: U32, of_nb: U32, of_base: U32, tbls: SeqTables, lits_left1: U32, r1: U32, r2: U32, r3: U32, +rem_blk1: U32, +rem_exp1: U32) -> SeqStepState:
  match r:
    case Fail{e}: SeqErr{e}
    case Done{pair}:
      (lits2, out10) = pair
      +out1 = {out10 : Output}
      ok = U32.is_gt(actual_off, 0) && U32.is_le(actual_off, out_size(out1)) && U32.is_le(actual_off, win_size) && U32.is_le(match_len, rem_blk1) && U32.is_le(match_len, rem_exp1)
      seq_copy_chk(ok, match_len, actual_off, out1, more, rb, ll_nb, ll_base, ml_nb, ml_base, of_nb, of_base, tbls, lits2, lits_left1, r1, r2, r3, rem_blk1, rem_exp1)

def seq_lits_chk(ok: Bool, +lit_len: U32, match_len: U32, actual_off: U32, win_size: U32, more: Bool, rb: RevBits, ll_nb: U32, ll_base: U32, ml_nb: U32, ml_base: U32, of_nb: U32, of_base: U32, tbls: SeqTables, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32) -> SeqStepState:
  match ok:
    case False{}: SeqErr{(22, "Parquet: ZSTD sequence literals exceed available bytes")}
    case True{}:
      seq_after_lits(out_emit_take(lits, lit_len, out), match_len, actual_off, win_size, more, rb, ll_nb, ll_base, ml_nb, ml_base, of_nb, of_base, tbls, (lits_left - lit_len : U32), r1, r2, r3, (rem_blk - lit_len : U32), (rem_exp - lit_len : U32))

def seq_after_rep(r: W.R(RepOut), +lit_len: U32, match_len: U32, win_size: U32, more: Bool, rb: RevBits, ll_nb: U32, ll_base: U32, ml_nb: U32, ml_base: U32, of_nb: U32, of_base: U32, tbls: SeqTables, lits: W.Bytes, +lits_left: U32, out: Output, +rem_blk: U32, +rem_exp: U32) -> SeqStepState:
  match r:
    case Fail{e}: SeqErr{e}
    case Done{RepOut{actual_off, nr1, nr2, nr3}}:
      ok = U32.is_le(lit_len, lits_left) && U32.is_le(lit_len, rem_blk) && U32.is_le(lit_len, rem_exp)
      seq_lits_chk(ok, lit_len, match_len, actual_off, win_size, more, rb, ll_nb, ll_base, ml_nb, ml_base, of_nb, of_base, tbls, lits, lits_left, nr1, nr2, nr3, out, rem_blk, rem_exp)

def seq_read_ll_extra(r: W.R(RevBits & U32), ll_val_base: U32, match_len: U32, off_val: U32, win_size: U32, more: Bool, ll_nb: U32, ll_base: U32, ml_nb: U32, ml_base: U32, of_nb: U32, of_base: U32, tbls: SeqTables, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32) -> SeqStepState:
  match r:
    case Fail{e}: SeqErr{e}
    case Done{pair}:
      (rb3, ll_ex) = pair
      +lit_len = (ll_val_base + ll_ex : U32)
      seq_after_rep(resolve_offset(off_val, lit_len, r1, r2, r3), lit_len, match_len, win_size, more, rb3, ll_nb, ll_base, ml_nb, ml_base, of_nb, of_base, tbls, lits, lits_left, out, rem_blk, rem_exp)

def seq_read_ml_extra(r: W.R(RevBits & U32), ml_val_base: U32, ll_val_base: U32, ll_eb: U32, off_val: U32, win_size: U32, more: Bool, ll_nb: U32, ll_base: U32, ml_nb: U32, ml_base: U32, of_nb: U32, of_base: U32, tbls: SeqTables, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32) -> SeqStepState:
  match r:
    case Fail{e}: SeqErr{e}
    case Done{pair}:
      (rb2, ml_ex) = pair
      match_len = (ml_val_base + ml_ex : U32)
      seq_read_ll_extra(rev_read(rb2, ll_eb), ll_val_base, match_len, off_val, win_size, more, ll_nb, ll_base, ml_nb, ml_base, of_nb, of_base, tbls, lits, lits_left, r1, r2, r3, out, rem_blk, rem_exp)

def seq_read_of_extra(r: W.R(RevBits & U32), of_code: U32, ml_val_base: U32, ml_eb: U32, ll_val_base: U32, ll_eb: U32, win_size: U32, more: Bool, ll_nb: U32, ll_base: U32, ml_nb: U32, ml_base: U32, of_nb: U32, of_base: U32, tbls: SeqTables, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32) -> SeqStepState:
  match r:
    case Fail{e}: SeqErr{e}
    case Done{pair}:
      (rb1, of_ex) = pair
      off_val = (shl(1, of_code) + of_ex : U32)
      seq_read_ml_extra(rev_read(rb1, ml_eb), ml_val_base, ll_val_base, ll_eb, off_val, win_size, more, ll_nb, ll_base, ml_nb, ml_base, of_nb, of_base, tbls, lits, lits_left, r1, r2, r3, out, rem_blk, rem_exp)

def seq_after_ml_info(r: W.R(CodeInfo), ll_val_base: U32, ll_eb: U32, +of_code: U32, win_size: U32, more: Bool, ll_nb: U32, ll_base: U32, ml_nb: U32, ml_base: U32, of_nb: U32, of_base: U32, tbls: SeqTables, ctx: SeqCtx) -> SeqStepState:
  match r:
    case Fail{e}: SeqErr{e}
    case Done{CodeInfo{ml_val_base, ml_eb}}:
      SeqCtx{rb, _, _, _, lits, lits_left, r1, r2, r3, out, rem_blk, rem_exp} = ctx
      seq_read_of_extra(rev_read(rb, of_code), of_code, ml_val_base, ml_eb, ll_val_base, ll_eb, win_size, more, ll_nb, ll_base, ml_nb, ml_base, of_nb, of_base, tbls, lits, lits_left, r1, r2, r3, out, rem_blk, rem_exp)

def seq_after_ll_info(r: W.R(CodeInfo), of_ok: Bool, of_code: U32, ml_code: U32, win_size: U32, more: Bool, ll_nb: U32, ll_base: U32, ml_nb: U32, ml_base: U32, of_nb: U32, of_base: U32, tbls: SeqTables, ctx: SeqCtx) -> SeqStepState:
  match r of_ok:
    case Fail{e} _: SeqErr{e}
    case Done{_} False{}: SeqErr{(22, "Parquet: ZSTD offset code exceeds 31")}
    case Done{CodeInfo{ll_val_base, ll_eb}} True{}:
      seq_after_ml_info(ml_code_info(ml_code), ll_val_base, ll_eb, of_code, win_size, more, ll_nb, ll_base, ml_nb, ml_base, of_nb, of_base, tbls, ctx)

def seq_after_ml_get(r: FseTable & U32, ll_tbl: FseTable, of_tbl: FseTable, +ll_e: U32, +of_e: U32, win_size: U32, more: Bool, ctx: SeqCtx) -> SeqStepState:
  (ml_tbl, ml_e0) = r
  +ml_e = {ml_e0 : U32}
  ll_code = (ll_e .&. 255 : U32)
  ll_nb = ((ll_e >> 8n) .&. 255 : U32)
  ll_base = (ll_e >> 16n : U32)
  +of_code = (of_e .&. 255 : U32)
  of_nb = ((of_e >> 8n) .&. 255 : U32)
  of_base = (of_e >> 16n : U32)
  ml_code = (ml_e .&. 255 : U32)
  ml_nb = ((ml_e >> 8n) .&. 255 : U32)
  ml_base = (ml_e >> 16n : U32)
  seq_after_ll_info(ll_code_info(ll_code), U32.is_le(of_code, 31), of_code, ml_code, win_size, more, ll_nb, ll_base, ml_nb, ml_base, of_nb, of_base, SeqTables{ll_tbl, of_tbl, ml_tbl}, ctx)

def seq_after_of_get(r: FseTable & U32, ll_tbl: FseTable, ml_tbl: FseTable, ll_e: U32, ml_st: U32, win_size: U32, more: Bool, ctx: SeqCtx) -> SeqStepState:
  (of_tbl, of_e) = r
  seq_after_ml_get(fse_table_get(ml_tbl, ml_st), ll_tbl, of_tbl, ll_e, of_e, win_size, more, ctx)

def seq_after_ll_get(r: FseTable & U32, of_tbl: FseTable, ml_tbl: FseTable, of_st: U32, ml_st: U32, win_size: U32, more: Bool, ctx: SeqCtx) -> SeqStepState:
  (ll_tbl, ll_e) = r
  seq_after_of_get(fse_table_get(of_tbl, of_st), ll_tbl, ml_tbl, ll_e, ml_st, win_size, more, ctx)

def seq_one_step(tbls: SeqTables, +ctx: SeqCtx, win_size: U32, more: Bool) -> SeqStepState:
  SeqTables{ll_tbl, of_tbl, ml_tbl} = tbls
  SeqCtx{_, ll_st, of_st, ml_st, _, _, _, _, _, _, _, _} = ctx
  seq_after_ll_get(fse_table_get(ll_tbl, ll_st), of_tbl, ml_tbl, of_st, ml_st, win_size, more, ctx)

def seq_is_more(p: Nat) -> Bool:
  match p:
    case 0n: False{}
    case 1n+_: True{}

def seq_finish_tail(r: W.R(W.Bytes & Output), tbls: SeqTables, r1: U32, r2: U32, r3: U32, rem_exp: U32) -> W.R(SeqLoopRes):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (leftover, out2) = pair
      match leftover:
        case Nil{}: Done{SeqRes{tbls, r1, r2, r3, out2, rem_exp}}
        case _ <> _: W.fail(SeqLoopRes, "ZSTD trailing literals length mismatch")

def seq_finish_chk(ok: Bool, tbls: SeqTables, lits: W.Bytes, +lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_exp: U32) -> W.R(SeqLoopRes):
  match ok:
    case False{}: W.fail(SeqLoopRes, "ZSTD sequence bitstream trailing bits or literal overflow")
    case True{}: seq_finish_tail(out_emit_take(lits, lits_left, out), tbls, r1, r2, r3, (rem_exp - lits_left : U32))

def seq_loop(fuel: Nat, +win_size: U32, st: SeqStepState) -> W.R(SeqLoopRes):
  match fuel st:
    case _ SeqErr{e}: Fail{e}
    case 0n SeqCont{tbls, SeqCtx{rb, _, _, _, lits, +lits_left, r1, r2, r3, out, rem_blk, +rem_exp}}:
      ok = U32.is_zero(rev_left(rb)) && U32.is_le(lits_left, rem_blk) && U32.is_le(lits_left, rem_exp)
      seq_finish_chk(ok, tbls, lits, lits_left, r1, r2, r3, out, rem_exp)
    case 1n+ +p SeqCont{tbls, ctx}:
      more = seq_is_more(p)
      seq_loop(p, win_size, seq_one_step(tbls, ctx, win_size, more))

def seq_init_ml(r: W.R(RevBits & U32), nb_seqs: U32, ll_st: U32, of_st: U32, tbls: SeqTables, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32, win_size: U32) -> W.R(SeqLoopRes):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rb3, ml_st) = pair
      seq_loop(U32.to_nat(nb_seqs), win_size, SeqCont{tbls, SeqCtx{rb3, ll_st, of_st, ml_st, lits, lits_left, r1, r2, r3, out, rem_blk, rem_exp}})

def seq_init_of(r: W.R(RevBits & U32), nb_seqs: U32, ll_st: U32, ml_al: U32, tbls: SeqTables, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32, win_size: U32) -> W.R(SeqLoopRes):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rb2, of_st) = pair
      seq_init_ml(rev_read(rb2, ml_al), nb_seqs, ll_st, of_st, tbls, lits, lits_left, r1, r2, r3, out, rem_blk, rem_exp, win_size)

def seq_init_ll(r: W.R(RevBits & U32), nb_seqs: U32, of_al: U32, ml_al: U32, tbls: SeqTables, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32, win_size: U32) -> W.R(SeqLoopRes):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rb1, ll_st) = pair
      seq_init_of(rev_read(rb1, of_al), nb_seqs, ll_st, ml_al, tbls, lits, lits_left, r1, r2, r3, out, rem_blk, rem_exp, win_size)

def seq_init_rb(r: W.R(RevBits), nb_seqs: U32, ll_tbl: FseTable, of_tbl: FseTable, ml_tbl: FseTable, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32, win_size: U32) -> W.R(SeqLoopRes):
  match r:
    case Fail{e}: Fail{e}
    case Done{rb}:
      FseTable{+ll_al, ll_e} = ll_tbl
      FseTable{+of_al, of_e} = of_tbl
      FseTable{+ml_al, ml_e} = ml_tbl
      seq_init_ll(rev_read(rb, ll_al), nb_seqs, of_al, ml_al, SeqTables{FseTable{ll_al, ll_e}, FseTable{of_al, of_e}, FseTable{ml_al, ml_e}}, lits, lits_left, r1, r2, r3, out, rem_blk, rem_exp, win_size)

# =============================================================================
# 12. Block and Frame decoder (decode)
# =============================================================================

type FrameState is Type:
  FrameState{
    huff: Maybe<&1, HuffTable>,
    ll: Maybe<&1, FseTable>,
    of: Maybe<&1, FseTable>,
    ml: Maybe<&1, FseTable>,
    r1: U32,
    r2: U32,
    r3: U32,
    out: Output,
    rem_exp: U32
  }

def seq_after_loop(r: W.R(SeqLoopRes), huff: Maybe<&1, HuffTable>) -> W.R(FrameState):
  match r:
    case Fail{e}: Fail{e}
    case Done{SeqRes{SeqTables{ll, of, ml}, r1, r2, r3, out, rem_exp}}:
      Done{FrameState{huff, Some{ll}, Some{of}, Some{ml}, r1, r2, r3, out, rem_exp}}

def seq_after_ml_tbl(r: W.R(W.Bytes & FseTable), nb_seqs: U32, ll_tbl: FseTable, of_tbl: FseTable, huff: Maybe<&1, HuffTable>, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32, win_size: U32) -> W.R(FrameState):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (stream0, ml_tbl) = pair
      +stream = {stream0 : W.Bytes}
      slen = W.count(U32, stream)
      seq_after_loop(seq_init_rb(rev_init(stream, slen), nb_seqs, ll_tbl, of_tbl, ml_tbl, lits, lits_left, r1, r2, r3, out, rem_blk, rem_exp, win_size), huff)

def seq_after_of_tbl(r: W.R(W.Bytes & FseTable), ml_mode: U32, nb_seqs: U32, ll_tbl: FseTable, prev_ml: Maybe<&1, FseTable>, huff: Maybe<&1, HuffTable>, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32, win_size: U32) -> W.R(FrameState):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rest, of_tbl) = pair
      seq_after_ml_tbl(decode_seq_table(ml_mode, rest, 52, 9, 6, predef_ml_probs(), prev_ml), nb_seqs, ll_tbl, of_tbl, huff, lits, lits_left, r1, r2, r3, out, rem_blk, rem_exp, win_size)

def seq_after_ll_tbl(r: W.R(W.Bytes & FseTable), of_mode: U32, ml_mode: U32, nb_seqs: U32, prev_of: Maybe<&1, FseTable>, prev_ml: Maybe<&1, FseTable>, huff: Maybe<&1, HuffTable>, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32, win_size: U32) -> W.R(FrameState):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rest, ll_tbl) = pair
      seq_after_of_tbl(decode_seq_table(of_mode, rest, 31, 8, 5, predef_of_probs(), prev_of), ml_mode, nb_seqs, ll_tbl, prev_ml, huff, lits, lits_left, r1, r2, r3, out, rem_blk, rem_exp, win_size)

def seq_with_modes(res_ok: Bool, ll_mode: U32, of_mode: U32, ml_mode: U32, nb_seqs: U32, rest: W.Bytes, prev_ll: Maybe<&1, FseTable>, prev_of: Maybe<&1, FseTable>, prev_ml: Maybe<&1, FseTable>, huff: Maybe<&1, HuffTable>, lits: W.Bytes, lits_left: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32, win_size: U32) -> W.R(FrameState):
  match res_ok:
    case False{}: W.fail(FrameState, "ZSTD sequences reserved mode bits nonzero")
    case True{}:
      seq_after_ll_tbl(decode_seq_table(ll_mode, rest, 35, 9, 6, predef_ll_probs(), prev_ll), of_mode, ml_mode, nb_seqs, prev_of, prev_ml, huff, lits, lits_left, r1, r2, r3, out, rem_blk, rem_exp, win_size)

def seq_zero_chk(ok: Bool, lits: W.Bytes, lits_len: U32, prev_ll: Maybe<&1, FseTable>, prev_of: Maybe<&1, FseTable>, prev_ml: Maybe<&1, FseTable>, huff: Maybe<&1, HuffTable>, r1: U32, r2: U32, r3: U32, out: Output, rem_exp: U32) -> W.R(FrameState):
  match ok:
    case False{}: W.fail(FrameState, "ZSTD zero-sequence block exceeds limit or has trailing bytes")
    case True{}:
      Done{FrameState{huff, prev_ll, prev_of, prev_ml, r1, r2, r3, out_emit_list(lits, out), (rem_exp - lits_len : U32)}}

def seq_run_nonzero(nb_seqs: U32, rest: W.Bytes, prev_ll: Maybe<&1, FseTable>, prev_of: Maybe<&1, FseTable>, prev_ml: Maybe<&1, FseTable>, huff: Maybe<&1, HuffTable>, lits: W.Bytes, lits_len: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32, win_size: U32) -> W.R(FrameState):
  match rest:
    case Nil{}: W.fail(FrameState, "truncated ZSTD sequence compression modes byte")
    case +modes <> more:
      ll_m = ((modes >> 6n) .&. 3 : U32)
      of_m = ((modes >> 4n) .&. 3 : U32)
      ml_m = ((modes >> 2n) .&. 3 : U32)
      res_ok = U32.is_zero((modes .&. 3 : U32))
      seq_with_modes(res_ok, ll_m, of_m, ml_m, nb_seqs, more, prev_ll, prev_of, prev_ml, huff, lits, lits_len, r1, r2, r3, out, rem_blk, rem_exp, win_size)

def seq_parse_2byte_chk(ok: Bool, nb: U32, more: W.Bytes, prev_ll: Maybe<&1, FseTable>, prev_of: Maybe<&1, FseTable>, prev_ml: Maybe<&1, FseTable>, huff: Maybe<&1, HuffTable>, lits: W.Bytes, lits_len: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32, win_size: U32) -> W.R(FrameState):
  match ok:
    case False{}: W.fail(FrameState, "invalid ZSTD 2-byte zero sequence count")
    case True{}: seq_run_nonzero(nb, more, prev_ll, prev_of, prev_ml, huff, lits, lits_len, r1, r2, r3, out, rem_blk, rem_exp, win_size)

def seq_parse_count_hi(is_255: Bool, b0: U32, rest: W.Bytes, prev_ll: Maybe<&1, FseTable>, prev_of: Maybe<&1, FseTable>, prev_ml: Maybe<&1, FseTable>, huff: Maybe<&1, HuffTable>, lits: W.Bytes, lits_len: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32, win_size: U32) -> W.R(FrameState):
  match is_255 rest:
    case False{} b1 <> more:
      +nb = (((b0 - 128) << 8n) + b1 : U32)
      seq_parse_2byte_chk(U32.is_gt(nb, 0), nb, more, prev_ll, prev_of, prev_ml, huff, lits, lits_len, r1, r2, r3, out, rem_blk, rem_exp, win_size)
    case True{} b1 <> b2 <> more:
      nb = (b1 + (b2 << 8n) + 32512 : U32)
      seq_run_nonzero(nb, more, prev_ll, prev_of, prev_ml, huff, lits, lits_len, r1, r2, r3, out, rem_blk, rem_exp, win_size)
    case _ _: W.fail(FrameState, "truncated ZSTD sequence count")

def seq_parse_count_nz(lt128: Bool, +b0: U32, rest: W.Bytes, prev_ll: Maybe<&1, FseTable>, prev_of: Maybe<&1, FseTable>, prev_ml: Maybe<&1, FseTable>, huff: Maybe<&1, HuffTable>, lits: W.Bytes, lits_len: U32, r1: U32, r2: U32, r3: U32, out: Output, rem_blk: U32, rem_exp: U32, win_size: U32) -> W.R(FrameState):
  match lt128:
    case True{}: seq_run_nonzero(b0, rest, prev_ll, prev_of, prev_ml, huff, lits, lits_len, r1, r2, r3, out, rem_blk, rem_exp, win_size)
    case False{}: seq_parse_count_hi(U32.is_eq(b0, 255), b0, rest, prev_ll, prev_of, prev_ml, huff, lits, lits_len, r1, r2, r3, out, rem_blk, rem_exp, win_size)

def decode_sequences_section(seq_bs: W.Bytes, prev_ll: Maybe<&1, FseTable>, prev_of: Maybe<&1, FseTable>, prev_ml: Maybe<&1, FseTable>, huff: Maybe<&1, HuffTable>, lits: W.Bytes, +lits_len: U32, r1: U32, r2: U32, r3: U32, out: Output, +rem_blk: U32, +rem_exp: U32, win_size: U32) -> W.R(FrameState):
  match seq_bs:
    case Nil{}: W.fail(FrameState, "truncated ZSTD sequences section")
    case 0 <> rest:
      ok = W.empty(U32, rest) && U32.is_le(lits_len, rem_blk) && U32.is_le(lits_len, rem_exp)
      seq_zero_chk(ok, lits, lits_len, prev_ll, prev_of, prev_ml, huff, r1, r2, r3, out, rem_exp)
    case +b0 <> rest:
      seq_parse_count_nz(U32.is_lt(b0, 128), b0, rest, prev_ll, prev_of, prev_ml, huff, lits, lits_len, r1, r2, r3, out, rem_blk, rem_exp, win_size)

def block_comp_after_lits(r: W.R(LitOut), prev_ll: Maybe<&1, FseTable>, prev_of: Maybe<&1, FseTable>, prev_ml: Maybe<&1, FseTable>, r1: U32, r2: U32, r3: U32, out: Output, max_blk: U32, rem_exp: U32, win_size: U32) -> W.R(FrameState):
  match r:
    case Fail{e}: Fail{e}
    case Done{LitOut{seq_bs, lits, lit_len, nhuff}}:
      decode_sequences_section(seq_bs, prev_ll, prev_of, prev_ml, nhuff, lits, lit_len, r1, r2, r3, out, max_blk, rem_exp, win_size)

def block_pair_res(r: W.R(FrameState), rest: W.Bytes) -> W.R(W.Bytes & FrameState):
  match r:
    case Fail{e}: Fail{e}
    case Done{fs}: Done{(rest, fs)}

def block_comp_after_take(r: W.R(W.Bytes & W.Bytes), fs: FrameState, +max_blk: U32, win_size: U32) -> W.R(W.Bytes & FrameState):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rest, blk_bs) = pair
      FrameState{huff, ll, of, ml, r1, r2, r3, out, rem_exp} = fs
      block_pair_res(block_comp_after_lits(decode_literals(blk_bs, max_blk, huff), ll, of, ml, r1, r2, r3, out, max_blk, rem_exp, win_size), rest)

def block_comp_chk(ok: Bool, bsize: U32, bs: W.Bytes, fs: FrameState, max_blk: U32, win_size: U32) -> W.R(W.Bytes & FrameState):
  match ok:
    case False{}: W.fail(W.Bytes & FrameState, "ZSTD compressed block size exceeds limit")
    case True{}: block_comp_after_take(W.take_go(bs, bsize, Nil{}), fs, max_blk, win_size)

def block_raw_after(r: W.R(W.Bytes & Output), bsize: U32, huff: Maybe<&1, HuffTable>, ll: Maybe<&1, FseTable>, of: Maybe<&1, FseTable>, ml: Maybe<&1, FseTable>, r1: U32, r2: U32, r3: U32, rem_exp: U32) -> W.R(W.Bytes & FrameState):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rest, out2) = pair
      Done{(rest, FrameState{huff, ll, of, ml, r1, r2, r3, out2, (rem_exp - bsize : U32)})}

def block_raw_chk(ok: Bool, +bsize: U32, bs: W.Bytes, fs: FrameState) -> W.R(W.Bytes & FrameState):
  match ok:
    case False{}: W.fail(W.Bytes & FrameState, "ZSTD raw block exceeds limit")
    case True{}:
      FrameState{huff, ll, of, ml, r1, r2, r3, out, rem_exp} = fs
      block_raw_after(out_emit_take(bs, bsize, out), bsize, huff, ll, of, ml, r1, r2, r3, rem_exp)

def block_rle_chk(ok: Bool, +bsize: U32, bs: W.Bytes, fs: FrameState) -> W.R(W.Bytes & FrameState):
  match ok bs:
    case False{} _: W.fail(W.Bytes & FrameState, "ZSTD RLE block exceeds limit")
    case True{} Nil{}: W.fail(W.Bytes & FrameState, "truncated ZSTD RLE block byte")
    case True{} b <> rest:
      FrameState{huff, ll, of, ml, r1, r2, r3, out, rem_exp} = fs
      out2 = out_emit_rle(U32.to_nat(bsize), b, out)
      Done{(rest, FrameState{huff, ll, of, ml, r1, r2, r3, out2, (rem_exp - bsize : U32)})}

def block_dispatch(btype: U32, +bsize: U32, bs: W.Bytes, fs: FrameState, +max_blk: U32, win_size: U32) -> W.R(W.Bytes & FrameState):
  match btype fs:
    case 0 FrameState{huff, ll, of, ml, r1, r2, r3, out, +rem_exp}:
      block_raw_chk(U32.is_le(bsize, max_blk) && U32.is_le(bsize, rem_exp), bsize, bs, FrameState{huff, ll, of, ml, r1, r2, r3, out, rem_exp})
    case 1 FrameState{huff, ll, of, ml, r1, r2, r3, out, +rem_exp}:
      block_rle_chk(U32.is_le(bsize, max_blk) && U32.is_le(bsize, rem_exp), bsize, bs, FrameState{huff, ll, of, ml, r1, r2, r3, out, rem_exp})
    case 2 fs2:
      block_comp_chk(U32.is_le(bsize, 131072), bsize, bs, fs2, max_blk, win_size)
    case _ _: W.fail(W.Bytes & FrameState, "reserved ZSTD block type")

type BlockLoopState is Type:
  BlDone{res: W.R(W.Bytes & (Output & U32))}
  BlCont{bs: W.Bytes, fs: FrameState}

def blk_after_one_done(is_last: Bool, pair: W.Bytes & FrameState) -> BlockLoopState:
  match is_last pair:
    case True{} Tuple{rest, FrameState{_, _, _, _, _, _, _, out, rem_exp}}:
      BlDone{Done{(rest, (out, rem_exp))}}
    case False{} Tuple{rest, fs2}:
      BlCont{rest, fs2}

def blk_after_one(r: W.R(W.Bytes & FrameState), is_last: Bool) -> BlockLoopState:
  match r:
    case Fail{e}: BlDone{Fail{e}}
    case Done{pair}: blk_after_one_done(is_last, pair)

def blk_step_hdr(r: W.R(W.Bytes & U32), fs: FrameState, max_blk: U32, win_size: U32) -> BlockLoopState:
  match r:
    case Fail{e}: BlDone{Fail{e}}
    case Done{pair}:
      (rest, hdr0) = pair
      +hdr = {hdr0 : U32}
      is_last = U32.is_ne((hdr .&. 1 : U32), 0)
      btype = ((hdr >> 1n) .&. 3 : U32)
      bsize = (hdr >> 3n : U32)
      blk_after_one(block_dispatch(btype, bsize, rest, fs, max_blk, win_size), is_last)

def blocks_loop(fuel: Nat, +max_blk: U32, +win_size: U32, st: BlockLoopState) -> W.R(W.Bytes & (Output & U32)):
  match fuel st:
    case _ BlDone{res}: res
    case 0n BlCont{_, _}: W.fail(W.Bytes & (Output & U32), "ZSTD frame block limit exceeded")
    case 1n+p BlCont{bs, fs}:
      blocks_loop(p, max_blk, win_size, blk_step_hdr(le24(bs), fs, max_blk, win_size))

# Frame header parsing
type FrameHdr is Data:
  FrameHdr{
    rest: W.Bytes,
    win_size: U32,
    fcs: Maybe<&2, U32>,
    has_cksum: Bool
  }

def win_desc_go(huge: Bool, wlog: U32, mant: U32) -> U32:
  match huge:
    case True{}: 4294967295
    case False{}:
      +base = shl(1, wlog)
      (base + ((base >> 3n) * mant) : U32)

def win_desc_size(+wd: U32) -> U32:
  +wlog = ((wd >> 3n) + 10 : U32)
  win_desc_go(U32.is_ge(wlog, 31), wlog, (wd .&. 7 : U32))

def fcs8_hi_chk(ok: Bool, +lo: U32, rest: W.Bytes, single: Bool, win_size: U32, has_cksum: Bool) -> W.R(FrameHdr):
  match ok single:
    case False{} _: W.fail(FrameHdr, "ZSTD 64-bit frame content size exceeds 32-bit range")
    case True{} True{}: Done{FrameHdr{rest, lo, Some{lo}, has_cksum}}
    case True{} False{}: Done{FrameHdr{rest, win_size, Some{lo}, has_cksum}}

def fcs8_hi(r: W.R(W.Bytes & U32), lo: U32, single: Bool, win_size: U32, has_cksum: Bool) -> W.R(FrameHdr):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rest, hi) = pair
      fcs8_hi_chk(U32.is_zero(hi), lo, rest, single, win_size, has_cksum)

def fcs8_lo(r: W.R(W.Bytes & U32), single: Bool, win_size: U32, has_cksum: Bool) -> W.R(FrameHdr):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rest, lo) = pair
      fcs8_hi(W.le32(rest), lo, single, win_size, has_cksum)

def fcs4_pick(single: Bool, rest: W.Bytes, +v: U32, win_size: U32, has_cksum: Bool) -> W.R(FrameHdr):
  match single:
    case True{}: Done{FrameHdr{rest, v, Some{v}, has_cksum}}
    case False{}: Done{FrameHdr{rest, win_size, Some{v}, has_cksum}}

def fcs4_fin(r: W.R(W.Bytes & U32), single: Bool, win_size: U32, has_cksum: Bool) -> W.R(FrameHdr):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rest, v0) = pair
      fcs4_pick(single, rest, {v0 : U32}, win_size, has_cksum)

def fcs2_fin(r: W.R(W.Bytes & U32), single: Bool, win_size: U32, has_cksum: Bool) -> W.R(FrameHdr):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rest, v0) = pair
      fcs4_pick(single, rest, ({v0 : U32} + 256 : U32), win_size, has_cksum)

def parse_fcs(fcs_flag: U32, single: Bool, win_size: U32, has_cksum: Bool, bs: W.Bytes) -> W.R(FrameHdr):
  match fcs_flag single bs:
    case 0 False{} rest: Done{FrameHdr{rest, win_size, None{}, has_cksum}}
    case 0 True{} Nil{}: W.fail(FrameHdr, "truncated ZSTD 1-byte frame content size")
    case 0 True{} +b <> rest: Done{FrameHdr{rest, b, Some{b}, has_cksum}}
    case 1 s rest: fcs2_fin(le16(rest), s, win_size, has_cksum)
    case 2 s rest: fcs4_fin(W.le32(rest), s, win_size, has_cksum)
    case _ s rest: fcs8_lo(W.le32(rest), s, win_size, has_cksum)

def parse_win_and_fcs(single: Bool, fcs_flag: U32, has_cksum: Bool, bs: W.Bytes) -> W.R(FrameHdr):
  match single bs:
    case True{} rest: parse_fcs(fcs_flag, True{}, 0, has_cksum, rest)
    case False{} Nil{}: W.fail(FrameHdr, "truncated ZSTD window descriptor")
    case False{} wd <> rest: parse_fcs(fcs_flag, False{}, win_desc_size(wd), has_cksum, rest)

def parse_fhd_chk(flags_ok: Bool, dict_ok: Bool, fcs_flag: U32, single: Bool, has_cksum: Bool, rest: W.Bytes) -> W.R(FrameHdr):
  match flags_ok dict_ok:
    case False{} _: W.fail(FrameHdr, "ZSTD reserved or unused frame header bit nonzero")
    case True{} False{}: W.fail(FrameHdr, "ZSTD dictionary frames are not supported")
    case True{} True{}: parse_win_and_fcs(single, fcs_flag, has_cksum, rest)

def parse_frame_hdr(bs: W.Bytes) -> W.R(FrameHdr):
  match bs:
    case Nil{}: W.fail(FrameHdr, "truncated ZSTD frame header descriptor")
    case +fhd <> rest:
      fcs_flag = ((fhd >> 6n) .&. 3 : U32)
      single = U32.is_ne(((fhd >> 5n) .&. 1 : U32), 0)
      unused_ok = U32.is_zero(((fhd >> 4n) .&. 1 : U32))
      reserved_ok = U32.is_zero(((fhd >> 3n) .&. 1 : U32))
      has_cksum = U32.is_ne(((fhd >> 2n) .&. 1 : U32), 0)
      dict_ok = U32.is_zero((fhd .&. 3 : U32))
      parse_fhd_chk(unused_ok && reserved_ok, dict_ok, fcs_flag, single, has_cksum, rest)

# Frame checksum & FCS verification
type FrameOut is Data:
  FrameOut{rest: W.Bytes, bytes: W.Bytes, rem_exp: U32}

def frame_cksum_chk(ok: Bool, rest: W.Bytes, bytes: W.Bytes, rem_exp: U32) -> W.R(FrameOut):
  match ok:
    case False{}: W.fail(FrameOut, "ZSTD content checksum mismatch")
    case True{}: Done{FrameOut{rest, bytes, rem_exp}}

def frame_cksum_read(r: W.R(W.Bytes & U32), +bytes: W.Bytes, rem_exp: U32) -> W.R(FrameOut):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rest, expected_ck) = pair
      frame_cksum_chk(U32.is_eq(xxh64_low32(bytes), expected_ck), rest, bytes, rem_exp)

def frame_verify_cksum(has_cksum: Bool, rest: W.Bytes, bytes: W.Bytes, rem_exp: U32) -> W.R(FrameOut):
  match has_cksum:
    case False{}: Done{FrameOut{rest, bytes, rem_exp}}
    case True{}: frame_cksum_read(W.le32(rest), bytes, rem_exp)

def frame_verify_fcs_chk(ok: Bool, has_cksum: Bool, rest: W.Bytes, bytes: W.Bytes, rem_exp: U32) -> W.R(FrameOut):
  match ok:
    case False{}: W.fail(FrameOut, "ZSTD decoded size differs from Frame_Content_Size")
    case True{}: frame_verify_cksum(has_cksum, rest, bytes, rem_exp)

def frame_verify_fcs(fcs: Maybe<&2, U32>, actual_len: U32, has_cksum: Bool, rest: W.Bytes, bytes: W.Bytes, rem_exp: U32) -> W.R(FrameOut):
  match fcs:
    case None{}: frame_verify_cksum(has_cksum, rest, bytes, rem_exp)
    case Some{decl}: frame_verify_fcs_chk(U32.is_eq(decl, actual_len), has_cksum, rest, bytes, rem_exp)

def frame_after_blocks(r: W.R(W.Bytes & (Output & U32)), fcs: Maybe<&2, U32>, has_cksum: Bool) -> W.R(FrameOut):
  match r:
    case Fail{e}: Fail{e}
    case Done{pair}:
      (rest, pair2) = pair
      (out0, rem_exp) = pair2
      +out = {out0 : Output}
      frame_verify_fcs(fcs, out_size(out), has_cksum, rest, out_bytes(out), rem_exp)

def frame_fcs_ok(fcs: Maybe<&2, U32>, rem_exp: U32) -> Bool:
  match fcs:
    case None{}: True{}
    case Some{v}: U32.is_le(v, rem_exp)

def frame_after_hdr_chk(ok: Bool, +rest: W.Bytes, +win_size: U32, fcs: Maybe<&2, U32>, has_cksum: Bool, rem_exp: U32) -> W.R(FrameOut):
  match ok:
    case False{}: W.fail(FrameOut, "ZSTD Frame_Content_Size exceeds expected page size")
    case True{}:
      max_blk = U32.min(win_size, 131072)
      # Each block header is at least 3 bytes, so count(rest)+1 is a strict upper bound.
      bfuel = U32.to_nat((W.count(U32, rest) + 1 : U32))
      init_fs = {FrameState{None{}, None{}, None{}, None{}, 1, 4, 8, out_empty(), rem_exp} : FrameState}
      frame_after_blocks(blocks_loop(bfuel, max_blk, win_size, BlCont{rest, init_fs}), fcs, has_cksum)

def frame_after_hdr(r: W.R(FrameHdr), +rem_exp: U32) -> W.R(FrameOut):
  match r:
    case Fail{e}: Fail{e}
    case Done{FrameHdr{rest, win_size, +fcs, has_cksum}}:
      frame_after_hdr_chk(frame_fcs_ok(fcs, rem_exp), rest, win_size, fcs, has_cksum, rem_exp)

def decode_zstd_frame(bs: W.Bytes, rem_exp: U32) -> W.R(FrameOut):
  frame_after_hdr(parse_frame_hdr(bs), rem_exp)

# Top-level concatenated frames loop (standard + skippable frames)
type FramesState is Type:
  FsDone{res: W.R(W.Bytes)}
  FsCont{bs: W.Bytes, acc_rev: W.Bytes, rem_exp: U32}

def frames_finish_chk(ok: Bool, acc_rev: W.Bytes) -> FramesState:
  match ok:
    case False{}: FsDone{W.fail(W.Bytes, "ZSTD decoded size differs from expected length")}
    case True{}: FsDone{Done{List.reverse(&2, U32, acc_rev)}}

def frames_after_one(r: W.R(FrameOut), acc_rev: W.Bytes) -> FramesState:
  match r:
    case Fail{e}: FsDone{Fail{e}}
    case Done{FrameOut{rest, frame_bs, +rem_exp}}:
      match rest:
        case Nil{}: frames_finish_chk(U32.is_zero(rem_exp), rev_append(frame_bs, acc_rev))
        case h <> t: FsCont{h <> t, rev_append(frame_bs, acc_rev), rem_exp}

def frames_after_skip_body(r: W.R(W.Bytes), acc_rev: W.Bytes, +rem_exp: U32) -> FramesState:
  match r:
    case Fail{e}: FsDone{Fail{e}}
    case Done{Nil{}}: frames_finish_chk(U32.is_zero(rem_exp), acc_rev)
    case Done{h <> t}: FsCont{h <> t, acc_rev, rem_exp}

def frames_after_skip_len(r: W.R(W.Bytes & U32), acc_rev: W.Bytes, rem_exp: U32) -> FramesState:
  match r:
    case Fail{e}: FsDone{Fail{e}}
    case Done{pair}:
      (rest, slen) = pair
      frames_after_skip_body(W.skip(slen, rest), acc_rev, rem_exp)

def frames_dispatch_magic(is_std: Bool, is_skip: Bool, rest: W.Bytes, acc_rev: W.Bytes, rem_exp: U32) -> FramesState:
  match is_std is_skip:
    case True{} _: frames_after_one(decode_zstd_frame(rest, rem_exp), acc_rev)
    case False{} True{}: frames_after_skip_len(W.le32(rest), acc_rev, rem_exp)
    case False{} False{}: FsDone{W.fail(W.Bytes, "invalid ZSTD frame magic")}

def frames_step(r: W.R(W.Bytes & U32), acc_rev: W.Bytes, rem_exp: U32) -> FramesState:
  match r:
    case Fail{e}: FsDone{Fail{e}}
    case Done{pair}:
      (rest, magic0) = pair
      +magic = {magic0 : U32}
      is_std = U32.is_eq(magic, 4247762216)
      is_skip = U32.is_eq((magic .&. 4294967280 : U32), 407710288)
      frames_dispatch_magic(is_std, is_skip, rest, acc_rev, rem_exp)

def frames_loop(fuel: Nat, st: FramesState) -> W.R(W.Bytes):
  match fuel st:
    case _ FsDone{res}: res
    case 0n FsCont{_, _, _}: W.fail(W.Bytes, "ZSTD frame count limit exceeded")
    case 1n+p FsCont{bs, acc_rev, rem_exp}:
      frames_loop(p, frames_step(W.le32(bs), acc_rev, rem_exp))

def decode(+expected: U32, bytes: W.Bytes) -> W.R(W.Bytes):
  match bytes:
    case Nil{}: W.fail(W.Bytes, "empty ZSTD input")
    case +h <> +t:
      +all = {h <> t : W.Bytes}
      fuel = U32.to_nat((W.count(U32, all) + 1 : U32))
      frames_loop(fuel, FsCont{all, Nil{}, expected})





# =============================================================================
# 13. Forward LSB-first BitWriter and FSE Compression Table (FseCTable)
# =============================================================================

type BitWriter is Data:
  BitWriter{rev: W.Bytes, buf: U32, bits: U32}

def bw_empty() -> BitWriter:
  BitWriter{Nil{}, 0, 0}

def bw_flush_step(fuel: Nat, more: Bool, rev: W.Bytes, +buf: U32, +bits: U32) -> BitWriter:
  match fuel more:
    case 0n _: BitWriter{rev, buf, bits}
    case _ False{}: BitWriter{rev, buf, bits}
    case 1n+p True{}:
      +nbits = (bits - 8 : U32)
      bw_flush_step(p, U32.is_ge(nbits, 8), (buf .&. 255 : U32) <> rev, (buf >> 8n : U32), nbits)

def bw_write_small(bw: BitWriter, val: U32, +n: U32) -> BitWriter:
  BitWriter{rev, buf, +bits} = bw
  +nbuf = (buf .|. shl((val .&. mask_bits(n) : U32), bits) : U32)
  +nbits = (bits + n : U32)
  bw_flush_step(3n, U32.is_ge(nbits, 8), rev, nbuf, nbits)

def bw_write_split(big: Bool, bw: BitWriter, +val: U32, +n: U32) -> BitWriter:
  match big:
    case False{}: bw_write_small(bw, val, n)
    case True{}:
      bw1 = bw_write_small(bw, (val .&. 65535 : U32), 16)
      bw_write_small(bw1, (val >> 16n : U32), (n - 16 : U32))

def bw_write(bw: BitWriter, val: U32, +n: U32) -> BitWriter:
  match n:
    case 0: bw
    case +k: bw_write_split(U32.is_gt(k, 16), bw, val, k)

def bw_finish_tail(bw: BitWriter) -> W.Bytes:
  BitWriter{rev, buf, bits} = bw
  match bits:
    case 0: List.reverse(&2, U32, rev)
    case _: List.reverse(&2, U32, (buf .&. 255 : U32) <> rev)

def bw_finish(bw: BitWriter) -> W.Bytes:
  bw_finish_tail(bw_write_small(bw, 1, 1))

# FSE Compression Table built directly from (al, probs) matching our DTable.
type FseCTable is Type:
  FseCTable{al: U32, sym_info: Array<U32>, sym_states: Array<U32>}

type CInfoBuild is Type:
  CInfoBuild{sym_info: Array<U32>, cursor: Array<U32>, offset: U32}

def cinfo_put(+s: U32, +c: U32, +al: U32, st: CInfoBuild) -> CInfoBuild:
  CInfoBuild{sym_info, cursor, +off} = st
  +max_b = (al - highbit(c) : U32)
  thresh = shl(c, max_b)
  info = (off .|. (c << 6n) .|. (max_b << 13n) .|. (thresh << 17n) : U32)
  sym_info[s] <- info
  cursor[s] <- off
  CInfoBuild{sym_info, cursor, (off + c : U32)}

def cinfo_step(p: U32, s: U32, al: U32, st: CInfoBuild) -> CInfoBuild:
  match p:
    case 0: cinfo_put(s, 1, al, st)
    case 1: st
    case k: cinfo_put(s, (k - 1 : U32), al, st)

def cinfo_loop(probs: List<&2, U32>, +s: U32, +al: U32, st: CInfoBuild) -> CInfoBuild:
  match probs:
    case Nil{}: st
    case p <> tail: cinfo_loop(tail, (s + 1 : U32), al, cinfo_step(p, s, al, st))

type CStatesBuild is Type:
  CStatesBuild{sym_arr: Array<U32>, cursor: Array<U32>, sym_states: Array<U32>}

def cstates_put(u: U32, +s: U32, sym_arr: Array<U32>, cr: Array<U32> & U32, sym_states: Array<U32>) -> CStatesBuild:
  (cursor, idx0) = cr
  +idx = {idx0 : U32}
  cursor[s] <- (idx + 1 : U32)
  sym_states[idx] <- u
  CStatesBuild{sym_arr, cursor, sym_states}

def cstates_step(u: U32, sar: Array<U32> & U32, cursor: Array<U32>, sym_states: Array<U32>) -> CStatesBuild:
  (sym_arr, s0) = sar
  +s = {s0 : U32}
  cstates_put(u, s, sym_arr, cursor[s], sym_states)

def cstates_loop(fuel: Nat, +u: U32, st: CStatesBuild) -> Array<U32>:
  match fuel st:
    case 0n CStatesBuild{_, _, sym_states}: sym_states
    case 1n+p CStatesBuild{sym_arr, cursor, sym_states}:
      cstates_loop(p, (u + 1 : U32), cstates_step(u, sym_arr[u], cursor, sym_states))

def ctable_after_cinfo(ci: CInfoBuild, +al: U32, tsize: U32, sym_arr: Array<U32>) -> FseCTable:
  CInfoBuild{sym_info, cursor, _} = ci
  sym_states = cstates_loop(U32.to_nat(tsize), 0, CStatesBuild{sym_arr, cursor, Array.new(U32, U32.to_nat(al), 0)})
  FseCTable{al, sym_info, sym_states}

def ctable_from_spread(r: U32 & Array<U32>, +al: U32, tsize: U32, probs: List<&2, U32>) -> FseCTable:
  (_, sym_arr) = r
  ci = cinfo_loop(probs, 0, al, CInfoBuild{Array.new(U32, 6n, 0), Array.new(U32, 6n, 0), 0})
  ctable_after_cinfo(ci, al, tsize, sym_arr)

def ctable_after_p1(r: W.R(FsePhase1), +al: U32, +tsize: U32, +probs: List<&2, U32>) -> FseCTable:
  match r:
    case Fail{_}: FseCTable{al, Array.new(U32, 6n, 0), Array.new(U32, U32.to_nat(al), 0)}
    case Done{Fp1{sym_arr, _, high_next}}:
      step = ((tsize >> 1n) + (tsize >> 3n) + 3 : U32)
      mask = (tsize - 1 : U32)
      ctable_from_spread(fse_p2_loop(probs, 0, tsize, step, mask, high_next, (0, sym_arr)), al, tsize, probs)

def build_fse_ctable(+al: U32, +probs: List<&2, U32>) -> FseCTable:
  +tsize = shl(1, al)
  sym_arr = Array.new(U32, U32.to_nat(al), 0)
  sym_next = Array.new(U32, 6n, 0)
  ctable_after_p1(fse_p1_loop(probs, 0, Done{Fp1{sym_arr, sym_next, tsize}}), al, tsize, probs)

def fse_ct_init_st(al: U32, sym_info: Array<U32>, sr: Array<U32> & U32) -> (FseCTable & U32):
  (sym_states, st) = sr
  (FseCTable{al, sym_info, sym_states}, st)

def fse_ct_init_info(al: U32, ir: Array<U32> & U32, sym_states: Array<U32>) -> (FseCTable & U32):
  (sym_info, info) = ir
  base_idx = (info .&. 63 : U32)
  fse_ct_init_st(al, sym_info, sym_states[base_idx])

def fse_ct_init(ct: FseCTable, sym: U32) -> (FseCTable & U32):
  FseCTable{al, sym_info, sym_states} = ct
  fse_ct_init_info(al, sym_info[sym], sym_states)

type FseEncOut is Type:
  FseEncOut{ct: FseCTable, state: U32, bits: U32, nb: U32}

def fse_ct_enc_st(al: U32, sym_info: Array<U32>, sr: Array<U32> & U32, bits: U32, nb: U32) -> FseEncOut:
  (sym_states, prev_st) = sr
  FseEncOut{FseCTable{al, sym_info, sym_states}, prev_st, bits, nb}

def fse_ct_enc_info(+al: U32, ir: Array<U32> & U32, sym_states: Array<U32>, target: U32) -> FseEncOut:
  (sym_info, info0) = ir
  +info = {info0 : U32}
  base_idx = (info .&. 63 : U32)
  +c = ((info >> 6n) .&. 127 : U32)
  +max_b = ((info >> 13n) .&. 15 : U32)
  thresh = ((info >> 17n) .&. 255 : U32)
  +x = (target + shl(1, al) : U32)
  +nb = Bool.pick(U32, U32.is_ge(x, thresh), max_b, (max_b - 1 : U32))
  ns = shr(x, nb)
  bits = (x .&. mask_bits(nb) : U32)
  idx = (base_idx + (ns - c) : U32)
  fse_ct_enc_st(al, sym_info, sym_states[idx], bits, nb)

def fse_ct_encode(ct: FseCTable, sym: U32, target: U32) -> FseEncOut:
  FseCTable{al, sym_info, sym_states} = ct
  fse_ct_enc_info(al, sym_info[sym], sym_states, target)

# =============================================================================
# 14. Inverse LL / ML / OF code mappers and Sequence stream encoder
# =============================================================================

type EncCode is Data:
  EncCode{code: U32, extra: U32, nb: U32}

def enc_ll_ge64(+ll: U32) -> EncCode:
  +nb = highbit(ll)
  EncCode{(nb + 19 : U32), (ll - shl(1, nb) : U32), nb}

def enc_ll_48(le63: Bool, +ll: U32) -> EncCode:
  match le63:
    case True{}: EncCode{24, (ll - 48 : U32), 4}
    case False{}: enc_ll_ge64(ll)

def enc_ll_32(le47: Bool, +ll: U32) -> EncCode:
  match le47:
    case True{}:
      +d = ((ll - 32) >> 3n : U32)
      EncCode{(22 + d : U32), (ll - (32 + (d << 3n)) : U32), 3}
    case False{}: enc_ll_48(U32.is_le(ll, 63), ll)

def enc_ll_24(le31: Bool, +ll: U32) -> EncCode:
  match le31:
    case True{}:
      +d = ((ll - 24) >> 2n : U32)
      EncCode{(20 + d : U32), (ll - (24 + (d << 2n)) : U32), 2}
    case False{}: enc_ll_32(U32.is_le(ll, 47), ll)

def enc_ll_16(le23: Bool, +ll: U32) -> EncCode:
  match le23:
    case True{}:
      +d = ((ll - 16) >> 1n : U32)
      EncCode{(16 + d : U32), (ll - (16 + (d << 1n)) : U32), 1}
    case False{}: enc_ll_24(U32.is_le(ll, 31), ll)

def enc_ll_go(le15: Bool, +ll: U32) -> EncCode:
  match le15:
    case True{}: EncCode{ll, 0, 0}
    case False{}: enc_ll_16(U32.is_le(ll, 23), ll)

def encode_ll(+ll: U32) -> EncCode:
  enc_ll_go(U32.is_le(ll, 15), ll)

def enc_ml_ge128(+m: U32) -> EncCode:
  +nb = highbit(m)
  EncCode{(nb + 36 : U32), (m - shl(1, nb) : U32), nb}

def enc_ml_96(le127: Bool, +m: U32) -> EncCode:
  match le127:
    case True{}: EncCode{42, (m - 96 : U32), 5}
    case False{}: enc_ml_ge128(m)

def enc_ml_64(le95: Bool, +m: U32) -> EncCode:
  match le95:
    case True{}:
      +d = ((m - 64) >> 4n : U32)
      EncCode{(40 + d : U32), (m - (64 + (d << 4n)) : U32), 4}
    case False{}: enc_ml_96(U32.is_le(m, 127), m)

def enc_ml_48(le63: Bool, +m: U32) -> EncCode:
  match le63:
    case True{}:
      +d = ((m - 48) >> 3n : U32)
      EncCode{(38 + d : U32), (m - (48 + (d << 3n)) : U32), 3}
    case False{}: enc_ml_64(U32.is_le(m, 95), m)

def enc_ml_40(le47: Bool, +m: U32) -> EncCode:
  match le47:
    case True{}:
      +d = ((m - 40) >> 2n : U32)
      EncCode{(36 + d : U32), (m - (40 + (d << 2n)) : U32), 2}
    case False{}: enc_ml_48(U32.is_le(m, 63), m)

def enc_ml_32(le39: Bool, +m: U32) -> EncCode:
  match le39:
    case True{}:
      +d = ((m - 32) >> 1n : U32)
      EncCode{(32 + d : U32), (m - (32 + (d << 1n)) : U32), 1}
    case False{}: enc_ml_40(U32.is_le(m, 47), m)

def enc_ml_go(le31: Bool, +m: U32) -> EncCode:
  match le31:
    case True{}: EncCode{m, 0, 0}
    case False{}: enc_ml_32(U32.is_le(m, 39), m)

def encode_ml(ml: U32) -> EncCode:
  +m = (ml - 3 : U32)
  enc_ml_go(U32.is_le(m, 31), m)

def encode_of(+off_val: U32) -> EncCode:
  +c = highbit(off_val)
  EncCode{c, (off_val - shl(1, c) : U32), c}

type EncSeq is Data:
  EncSeq{lit_len: U32, off_val: U32, match_len: U32}

type SeqCTables is Type:
  SeqCTables{ll: FseCTable, of: FseCTable, ml: FseCTable}

type SeqEncState is Type:
  SeqEncState{cts: SeqCTables, bw: BitWriter, ll_st: U32, of_st: U32, ml_st: U32}

def seq_enc_write_extras(bw: BitWriter, ll_ex: U32, ll_nb: U32, ml_ex: U32, ml_nb: U32, of_ex: U32, of_nb: U32) -> BitWriter:
  bw1 = bw_write(bw, ll_ex, ll_nb)
  bw2 = bw_write(bw1, ml_ex, ml_nb)
  bw_write(bw2, of_ex, of_nb)

def seq_enc_after_ll(ell: FseEncOut, of_ct: FseCTable, ml_ct: FseCTable, bw: BitWriter, nof_st: U32, nml_st: U32, ll_ex: U32, ll_nb: U32, ml_ex: U32, ml_nb: U32, of_ex: U32, of_nb: U32) -> SeqEncState:
  FseEncOut{ll_ct, nll_st, ll_bits, ll_bnb} = ell
  bw1 = bw_write(bw, ll_bits, ll_bnb)
  bw2 = seq_enc_write_extras(bw1, ll_ex, ll_nb, ml_ex, ml_nb, of_ex, of_nb)
  SeqEncState{SeqCTables{ll_ct, of_ct, ml_ct}, bw2, nll_st, nof_st, nml_st}

def seq_enc_after_ml(eml: FseEncOut, ll_ct: FseCTable, of_ct: FseCTable, bw: BitWriter, ll_st: U32, nof_st: U32, ll_c: U32, ll_ex: U32, ll_nb: U32, ml_ex: U32, ml_nb: U32, of_ex: U32, of_nb: U32) -> SeqEncState:
  FseEncOut{ml_ct, nml_st, ml_bits, ml_bnb} = eml
  bw1 = bw_write(bw, ml_bits, ml_bnb)
  seq_enc_after_ll(fse_ct_encode(ll_ct, ll_c, ll_st), of_ct, ml_ct, bw1, nof_st, nml_st, ll_ex, ll_nb, ml_ex, ml_nb, of_ex, of_nb)

def seq_enc_after_of(eof: FseEncOut, ll_ct: FseCTable, ml_ct: FseCTable, bw: BitWriter, ll_st: U32, ml_st: U32, ll_c: U32, ll_ex: U32, ll_nb: U32, ml_c: U32, ml_ex: U32, ml_nb: U32, of_ex: U32, of_nb: U32) -> SeqEncState:
  FseEncOut{of_ct, nof_st, of_bits, of_bnb} = eof
  bw1 = bw_write(bw, of_bits, of_bnb)
  seq_enc_after_ml(fse_ct_encode(ml_ct, ml_c, ml_st), ll_ct, of_ct, bw1, ll_st, nof_st, ll_c, ll_ex, ll_nb, ml_ex, ml_nb, of_ex, of_nb)

def seq_enc_step_codes(llc: EncCode, mlc: EncCode, ofc: EncCode, st: SeqEncState) -> SeqEncState:
  EncCode{ll_c, ll_ex, ll_nb} = llc
  EncCode{ml_c, ml_ex, ml_nb} = mlc
  EncCode{of_c, of_ex, of_nb} = ofc
  SeqEncState{SeqCTables{ll_ct, of_ct, ml_ct}, bw, ll_st, of_st, ml_st} = st
  seq_enc_after_of(fse_ct_encode(of_ct, of_c, of_st), ll_ct, ml_ct, bw, ll_st, ml_st, ll_c, ll_ex, ll_nb, ml_c, ml_ex, ml_nb, of_ex, of_nb)

def seq_enc_step(seq: EncSeq, st: SeqEncState) -> SeqEncState:
  EncSeq{lit_len, off_val, match_len} = seq
  seq_enc_step_codes(encode_ll(lit_len), encode_ml(match_len), encode_of(off_val), st)

def seq_enc_loop(seqs: List<&2, EncSeq>, st: SeqEncState) -> SeqEncState:
  match seqs:
    case Nil{}: st
    case s <> tail: seq_enc_loop(tail, seq_enc_step(s, st))

def seq_enc_finish(st: SeqEncState) -> (SeqCTables & W.Bytes):
  SeqEncState{cts, bw1, fll, fof, fml} = st
  bw2 = bw_write(bw1, fml, 6)
  bw3 = bw_write(bw2, fof, 5)
  bw4 = bw_write(bw3, fll, 6)
  (cts, bw_finish(bw4))

def seq_enc_init_ml(r: FseCTable & U32, ll_ct: FseCTable, of_ct: FseCTable, ll_st: U32, of_st: U32, ll_ex: U32, ll_nb: U32, ml_ex: U32, ml_nb: U32, of_ex: U32, of_nb: U32, tail: List<&2, EncSeq>) -> (SeqCTables & W.Bytes):
  (ml_ct, ml_st) = r
  bw0 = seq_enc_write_extras(bw_empty(), ll_ex, ll_nb, ml_ex, ml_nb, of_ex, of_nb)
  seq_enc_finish(seq_enc_loop(tail, SeqEncState{SeqCTables{ll_ct, of_ct, ml_ct}, bw0, ll_st, of_st, ml_st}))

def seq_enc_init_of(r: FseCTable & U32, ll_ct: FseCTable, ml_ct: FseCTable, ll_st: U32, ml_c: U32, ll_ex: U32, ll_nb: U32, ml_ex: U32, ml_nb: U32, of_ex: U32, of_nb: U32, tail: List<&2, EncSeq>) -> (SeqCTables & W.Bytes):
  (of_ct, of_st) = r
  seq_enc_init_ml(fse_ct_init(ml_ct, ml_c), ll_ct, of_ct, ll_st, of_st, ll_ex, ll_nb, ml_ex, ml_nb, of_ex, of_nb, tail)

def seq_enc_init_ll(r: FseCTable & U32, of_ct: FseCTable, ml_ct: FseCTable, of_c: U32, ml_c: U32, ll_ex: U32, ll_nb: U32, ml_ex: U32, ml_nb: U32, of_ex: U32, of_nb: U32, tail: List<&2, EncSeq>) -> (SeqCTables & W.Bytes):
  (ll_ct, ll_st) = r
  seq_enc_init_of(fse_ct_init(of_ct, of_c), ll_ct, ml_ct, ll_st, ml_c, ll_ex, ll_nb, ml_ex, ml_nb, of_ex, of_nb, tail)

def seq_enc_first(llc: EncCode, mlc: EncCode, ofc: EncCode, tail: List<&2, EncSeq>, cts: SeqCTables) -> (SeqCTables & W.Bytes):
  EncCode{ll_c, ll_ex, ll_nb} = llc
  EncCode{ml_c, ml_ex, ml_nb} = mlc
  EncCode{of_c, of_ex, of_nb} = ofc
  SeqCTables{ll_ct, of_ct, ml_ct} = cts
  seq_enc_init_ll(fse_ct_init(ll_ct, ll_c), of_ct, ml_ct, of_c, ml_c, ll_ex, ll_nb, ml_ex, ml_nb, of_ex, of_nb, tail)

def encode_sequences_stream(seqs_rev: List<&2, EncSeq>, cts: SeqCTables) -> (SeqCTables & W.Bytes):
  match seqs_rev cts:
    case Nil{} c: (c, Nil{})
    case EncSeq{lit_len, off_val, match_len} <> tail c:
      seq_enc_first(encode_ll(lit_len), encode_ml(match_len), encode_of(off_val), tail, c)

# =============================================================================
# 15. LZ77 Hash-Table Matcher, Block Encoder, and Frame Encoder (encode)
# =============================================================================

def all_same_go(bs: W.Bytes, ok: Bool, +target: U32) -> Bool:
  match bs ok:
    case _ False{}: False{}
    case Nil{} True{}: True{}
    case h <> t True{}: all_same_go(t, U32.is_eq(h, target), target)

def is_all_equal_pick(same: Bool, h: U32) -> Maybe<&2, U32>:
  match same:
    case True{}: Some{h}
    case False{}: None{}

def is_all_equal(bs: W.Bytes) -> Maybe<&2, U32>:
  match bs:
    case Nil{}: None{}
    case +h <> t: is_all_equal_pick(all_same_go(t, True{}, h), h)

def fill_buf(bs: W.Bytes, +i: U32, buf: Array<U32>) -> Array<U32>:
  match bs:
    case Nil{}: buf
    case h <> t:
      buf[i] <- h
      fill_buf(t, (i + 1 : U32), buf)

def emit_slice_step(r: Array<U32> & U32, acc: W.Bytes) -> (Array<U32> & W.Bytes):
  (buf, b) = r
  (buf, b <> acc)

def emit_slice_rev(fuel: Nat, +pos: U32, st: Array<U32> & W.Bytes) -> (Array<U32> & W.Bytes):
  match fuel st:
    case 0n s: s
    case 1n+p Tuple{buf, acc}:
      emit_slice_rev(p, (pos + 1 : U32), emit_slice_step(buf[pos], acc))

type ExtState is Type:
  ExtDone{buf: Array<U32>, ml: U32}
  ExtCont{buf: Array<U32>, cpos: U32, ppos: U32, ml: U32}

def ext_cmp(eq: Bool, buf: Array<U32>, cpos: U32, ppos: U32, ml: U32) -> ExtState:
  match eq:
    case False{}: ExtDone{buf, ml}
    case True{}: ExtCont{buf, (cpos + 1 : U32), (ppos + 1 : U32), (ml + 1 : U32)}

def ext_step2(r: Array<U32> & U32, b1: U32, cpos: U32, ppos: U32, ml: U32) -> ExtState:
  (buf, b2) = r
  ext_cmp(U32.is_eq(b1, b2), buf, cpos, ppos, ml)

def ext_step1(r: Array<U32> & U32, cpos: U32, +ppos: U32, ml: U32) -> ExtState:
  (buf, b1) = r
  ext_step2(buf[ppos], b1, cpos, ppos, ml)

def ext_loop(fuel: Nat, st: ExtState) -> (Array<U32> & U32):
  match fuel st:
    case _ ExtDone{buf, ml}: (buf, ml)
    case 0n ExtCont{buf, _, _, ml}: (buf, ml)
    case 1n+p ExtCont{buf, +cpos, ppos, ml}:
      ext_loop(p, ext_step1(buf[cpos], cpos, ppos, ml))

type EncRep is Data:
  EncRep{off_val: U32, r1: U32, r2: U32, r3: U32}

def enc_rep_zero_r1m1(hit: Bool, +dist: U32, +r1: U32, r2: U32) -> EncRep:
  match hit:
    case True{}: EncRep{3, dist, r1, r2}
    case False{}: EncRep{(dist + 3 : U32), dist, r1, r2}

def enc_rep_zero_r3(hit: Bool, +dist: U32, +r1: U32, r2: U32, +r3: U32) -> EncRep:
  match hit:
    case True{}: EncRep{2, r3, r1, r2}
    case False{}: enc_rep_zero_r1m1(U32.is_gt(r1, 1) && U32.is_eq(dist, (r1 - 1 : U32)), dist, r1, r2)

def enc_rep_zero_r2(hit: Bool, +dist: U32, +r1: U32, +r2: U32, +r3: U32) -> EncRep:
  match hit:
    case True{}: EncRep{1, r2, r1, r3}
    case False{}: enc_rep_zero_r3(U32.is_eq(dist, r3), dist, r1, r2, r3)

def enc_rep_nz_r3(hit: Bool, +dist: U32, +r1: U32, r2: U32, +r3: U32) -> EncRep:
  match hit:
    case True{}: EncRep{3, r3, r1, r2}
    case False{}: EncRep{(dist + 3 : U32), dist, r1, r2}

def enc_rep_nz_r2(hit: Bool, +dist: U32, +r1: U32, +r2: U32, +r3: U32) -> EncRep:
  match hit:
    case True{}: EncRep{2, r2, r1, r3}
    case False{}: enc_rep_nz_r3(U32.is_eq(dist, r3), dist, r1, r2, r3)

def enc_rep_nz_r1(hit: Bool, +dist: U32, +r1: U32, +r2: U32, r3: U32) -> EncRep:
  match hit:
    case True{}: EncRep{1, r1, r2, r3}
    case False{}: enc_rep_nz_r2(U32.is_eq(dist, r2), dist, r1, r2, r3)

def enc_rep_go(is_zero: Bool, +dist: U32, +r1: U32, +r2: U32, r3: U32) -> EncRep:
  match is_zero:
    case True{}: enc_rep_zero_r2(U32.is_eq(dist, r2), dist, r1, r2, r3)
    case False{}: enc_rep_nz_r1(U32.is_eq(dist, r1), dist, r1, r2, r3)

def encode_rep_offset(lit_len: U32, dist: U32, r1: U32, r2: U32, r3: U32) -> EncRep:
  enc_rep_go(U32.is_zero(lit_len), dist, r1, r2, r3)

# LZ77 block scanner
type LzState is Type:
  LzDone{lits_rev: W.Bytes, lit_len: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32, r1: U32, r2: U32, r3: U32}
  LzCont{buf: Array<U32>, ht: Array<U32>, pos: U32, anchor: U32, r1: U32, r2: U32, r3: U32, lits_rev: W.Bytes, lit_len: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32}

def lz_emit_match_fin(er: EncRep, +lit_len: U32, +ml: U32, +pos: U32, buf: Array<U32>, ht: Array<U32>, lits_rev: W.Bytes, lit_sum: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32) -> LzState:
  EncRep{off_val, nr1, nr2, nr3} = er
  +npos = (pos + ml : U32)
  LzCont{buf, ht, npos, npos, nr1, nr2, nr3, lits_rev, (lit_sum + lit_len : U32), EncSeq{lit_len, off_val, ml} <> seqs_rev, (nb_seqs + 1 : U32)}

def lz_after_lits(sr: Array<U32> & W.Bytes, +lit_len: U32, ml: U32, dist: U32, pos: U32, ht: Array<U32>, r1: U32, r2: U32, r3: U32, lit_sum: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32) -> LzState:
  (buf, nlits_rev) = sr
  lz_emit_match_fin(encode_rep_offset(lit_len, dist, r1, r2, r3), lit_len, ml, pos, buf, ht, nlits_rev, lit_sum, seqs_rev, nb_seqs)

def lz_after_ext(er: Array<U32> & U32, dist: U32, +pos: U32, +anchor: U32, ht: Array<U32>, r1: U32, r2: U32, r3: U32, lits_rev: W.Bytes, lit_sum: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32) -> LzState:
  (buf, ml) = er
  +lit_len = (pos - anchor : U32)
  lz_after_lits(emit_slice_rev(U32.to_nat(lit_len), anchor, (buf, lits_rev)), lit_len, ml, dist, pos, ht, r1, r2, r3, lit_sum, seqs_rev, nb_seqs)

def lz_chk_match(hit: Bool, +cand: U32, +pos: U32, n: U32, anchor: U32, buf: Array<U32>, ht: Array<U32>, r1: U32, r2: U32, r3: U32, lits_rev: W.Bytes, lit_sum: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32) -> LzState:
  match hit:
    case False{}: LzCont{buf, ht, (pos + 1 : U32), anchor, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs}
    case True{}:
      dist = (pos - cand : U32)
      max_ext = (n - (pos + 4) : U32)
      lz_after_ext(ext_loop(U32.to_nat(max_ext), ExtCont{buf, (cand + 4 : U32), (pos + 4 : U32), 4}), dist, pos, anchor, ht, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs)

def lz_read_c3(r: Array<U32> & U32, c0: U32, c1: U32, c2: U32, b0: U32, b1: U32, b2: U32, b3: U32, cand: U32, pos: U32, n: U32, anchor: U32, ht: Array<U32>, r1: U32, r2: U32, r3: U32, lits_rev: W.Bytes, lit_sum: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32) -> LzState:
  (buf, c3) = r
  hit = U32.is_eq(c0, b0) && U32.is_eq(c1, b1) && U32.is_eq(c2, b2) && U32.is_eq(c3, b3)
  lz_chk_match(hit, cand, pos, n, anchor, buf, ht, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs)

def lz_read_c2(r: Array<U32> & U32, c0: U32, c1: U32, b0: U32, b1: U32, b2: U32, b3: U32, +cand: U32, pos: U32, n: U32, anchor: U32, ht: Array<U32>, r1: U32, r2: U32, r3: U32, lits_rev: W.Bytes, lit_sum: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32) -> LzState:
  (buf, c2) = r
  lz_read_c3(buf[(cand + 3 : U32)], c0, c1, c2, b0, b1, b2, b3, cand, pos, n, anchor, ht, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs)

def lz_read_c1(r: Array<U32> & U32, c0: U32, b0: U32, b1: U32, b2: U32, b3: U32, +cand: U32, pos: U32, n: U32, anchor: U32, ht: Array<U32>, r1: U32, r2: U32, r3: U32, lits_rev: W.Bytes, lit_sum: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32) -> LzState:
  (buf, c1) = r
  lz_read_c2(buf[(cand + 2 : U32)], c0, c1, b0, b1, b2, b3, cand, pos, n, anchor, ht, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs)

def lz_read_c0(r: Array<U32> & U32, b0: U32, b1: U32, b2: U32, b3: U32, +cand: U32, pos: U32, n: U32, anchor: U32, ht: Array<U32>, r1: U32, r2: U32, r3: U32, lits_rev: W.Bytes, lit_sum: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32) -> LzState:
  (buf, c0) = r
  lz_read_c1(buf[(cand + 1 : U32)], c0, b0, b1, b2, b3, cand, pos, n, anchor, ht, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs)

def lz_after_ht(r: Array<U32> & U32, b0: U32, b1: U32, b2: U32, b3: U32, pos: U32, n: U32, anchor: U32, buf: Array<U32>, r1: U32, r2: U32, r3: U32, lits_rev: W.Bytes, lit_sum: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32) -> LzState:
  (ht, prev) = r
  match prev:
    case 0: LzCont{buf, ht, (pos + 1 : U32), anchor, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs}
    case p1:
      +cand = (p1 - 1 : U32)
      lz_read_c0(buf[cand], b0, b1, b2, b3, cand, pos, n, anchor, ht, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs)

def lz_read_b3(r: Array<U32> & U32, +b0: U32, +b1: U32, +b2: U32, +pos: U32, n: U32, anchor: U32, ht: Array<U32>, r1: U32, r2: U32, r3: U32, lits_rev: W.Bytes, lit_sum: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32) -> LzState:
  (buf, b30) = r
  +b3 = {b30 : U32}
  w = (b0 .|. (b1 << 8n) .|. (b2 << 16n) .|. (b3 << 24n) : U32)
  h = (((w * 2654435761) >> 18n) .&. 16383 : U32)
  lz_after_ht(Array.swap(U32, ht, h, (pos + 1 : U32)), b0, b1, b2, b3, pos, n, anchor, buf, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs)

def lz_read_b2(r: Array<U32> & U32, b0: U32, b1: U32, +pos: U32, n: U32, anchor: U32, ht: Array<U32>, r1: U32, r2: U32, r3: U32, lits_rev: W.Bytes, lit_sum: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32) -> LzState:
  (buf, b2) = r
  lz_read_b3(buf[(pos + 3 : U32)], b0, b1, b2, pos, n, anchor, ht, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs)

def lz_read_b1(r: Array<U32> & U32, b0: U32, +pos: U32, n: U32, anchor: U32, ht: Array<U32>, r1: U32, r2: U32, r3: U32, lits_rev: W.Bytes, lit_sum: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32) -> LzState:
  (buf, b1) = r
  lz_read_b2(buf[(pos + 2 : U32)], b0, b1, pos, n, anchor, ht, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs)

def lz_read_b0(r: Array<U32> & U32, +pos: U32, n: U32, anchor: U32, ht: Array<U32>, r1: U32, r2: U32, r3: U32, lits_rev: W.Bytes, lit_sum: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32) -> LzState:
  (buf, b0) = r
  lz_read_b1(buf[(pos + 1 : U32)], b0, pos, n, anchor, ht, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs)

def lz_finish_tail(sr: Array<U32> & W.Bytes, lit_total: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32, r1: U32, r2: U32, r3: U32) -> LzState:
  (_, lits_rev) = sr
  LzDone{lits_rev, lit_total, seqs_rev, nb_seqs, r1, r2, r3}

def lz_step_chk(in_bounds: Bool, buf: Array<U32>, ht: Array<U32>, +pos: U32, +n: U32, +anchor: U32, r1: U32, r2: U32, r3: U32, lits_rev: W.Bytes, lit_sum: U32, seqs_rev: List<&2, EncSeq>, nb_seqs: U32) -> LzState:
  match in_bounds:
    case False{}:
      +tail_len = (n - anchor : U32)
      lz_finish_tail(emit_slice_rev(U32.to_nat(tail_len), anchor, (buf, lits_rev)), (lit_sum + tail_len : U32), seqs_rev, nb_seqs, r1, r2, r3)
    case True{}:
      lz_read_b0(buf[pos], pos, n, anchor, ht, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs)

def lz_loop(fuel: Nat, +n: U32, st: LzState) -> LzState:
  match fuel st:
    case _ LzDone{lits, ll, seqs, nb, r1, r2, r3}: LzDone{lits, ll, seqs, nb, r1, r2, r3}
    case 0n LzCont{buf, _, _, +anchor, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs}:
      +tail_len = (n - anchor : U32)
      lz_finish_tail(emit_slice_rev(U32.to_nat(tail_len), anchor, (buf, lits_rev)), (lit_sum + tail_len : U32), seqs_rev, nb_seqs, r1, r2, r3)
    case 1n+p LzCont{buf, ht, +pos, anchor, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs}:
      lz_loop(p, n, lz_step_chk(U32.is_le((pos + 4 : U32), n), buf, ht, pos, n, anchor, r1, r2, r3, lits_rev, lit_sum, seqs_rev, nb_seqs))

# Block section encoders
def push_lit_hdr_hi(lt4096: Bool, ltype: U32, +len: U32, acc: W.Bytes) -> (W.Bytes & U32):
  match lt4096:
    case True{}:
      b0 = (ltype .|. 4 .|. ((len .&. 15) << 4n) : U32)
      b1 = (len >> 4n : U32)
      (b1 <> b0 <> acc, 2)
    case False{}:
      b0 = (ltype .|. 12 .|. ((len .&. 15) << 4n) : U32)
      b1 = ((len >> 4n) .&. 255 : U32)
      b2 = (len >> 12n : U32)
      (b2 <> b1 <> b0 <> acc, 3)

def push_lit_hdr_go(lt32: Bool, ltype: U32, +len: U32, acc: W.Bytes) -> (W.Bytes & U32):
  match lt32:
    case True{}: (((ltype .|. (len << 3n)) : U32) <> acc, 1)
    case False{}: push_lit_hdr_hi(U32.is_lt(len, 4096), ltype, len, acc)

def push_lit_hdr(ltype: U32, +len: U32, acc: W.Bytes) -> (W.Bytes & U32):
  push_lit_hdr_go(U32.is_lt(len, 32), ltype, len, acc)

def push_nb_seqs_hi(lt32512: Bool, +nb: U32, acc: W.Bytes) -> (W.Bytes & U32):
  match lt32512:
    case True{}:
      b0 = (128 + (nb >> 8n) : U32)
      b1 = (nb .&. 255 : U32)
      (b1 <> b0 <> acc, 2)
    case False{}:
      +d = (nb - 32512 : U32)
      b1 = (d .&. 255 : U32)
      b2 = (d >> 8n : U32)
      (b2 <> b1 <> 255 <> acc, 3)

def push_nb_seqs_go(lt128: Bool, +nb: U32, acc: W.Bytes) -> (W.Bytes & U32):
  match lt128:
    case True{}: (nb <> acc, 1)
    case False{}: push_nb_seqs_hi(U32.is_lt(nb, 32512), nb, acc)

def push_nb_seqs(+nb: U32, acc: W.Bytes) -> (W.Bytes & U32):
  push_nb_seqs_go(U32.is_lt(nb, 128), nb, acc)

type LitSecOut is Data:
  LitSecOut{rev: W.Bytes, len: U32}

def build_lit_sec_rle_fin(hr: W.Bytes & U32, b: U32) -> LitSecOut:
  (hrev, hlen) = hr
  LitSecOut{b <> hrev, (hlen + 1 : U32)}

def build_lit_sec_raw_fin(hr: W.Bytes & U32, lits_fwd: W.Bytes, lit_len: U32) -> LitSecOut:
  (hrev, hlen) = hr
  LitSecOut{rev_append(lits_fwd, hrev), (hlen + lit_len : U32)}

def build_lit_sec_pick(rle_val: Maybe<&2, U32>, lits_fwd: W.Bytes, +lit_len: U32) -> LitSecOut:
  match rle_val:
    case Some{b}: build_lit_sec_rle_fin(push_lit_hdr(1, lit_len, Nil{}), b)
    case None{}: build_lit_sec_raw_fin(push_lit_hdr(0, lit_len, Nil{}), lits_fwd, lit_len)

def build_lit_sec_chk(try_rle: Bool, +lits_fwd: W.Bytes, +lit_len: U32) -> LitSecOut:
  match try_rle:
    case True{}: build_lit_sec_pick(is_all_equal(lits_fwd), lits_fwd, lit_len)
    case False{}: build_lit_sec_raw_fin(push_lit_hdr(0, lit_len, Nil{}), lits_fwd, lit_len)

def build_lit_sec(lits_rev: W.Bytes, +lit_len: U32) -> LitSecOut:
  build_lit_sec_chk(U32.is_gt(lit_len, 4), List.reverse(&2, U32, lits_rev), lit_len)

type EncBlockOut is Type:
  EncBlockOut{cts: SeqCTables, r1: U32, r2: U32, r3: U32, out_rev: W.Bytes}

def emit_raw_block(last_flag: U32, +n: U32, chunk: W.Bytes, cts: SeqCTables, r1: U32, r2: U32, r3: U32, out_rev: W.Bytes) -> EncBlockOut:
  hdr = (last_flag .|. (n << 3n) : U32)
  EncBlockOut{cts, r1, r2, r3, rev_append(chunk, push_le24(hdr, out_rev))}

def emit_comp_or_raw(smaller: Bool, last_flag: U32, n: U32, chunk: W.Bytes, comp_size: U32, lit_sec_rev: W.Bytes, seq_sec_rev: W.Bytes, cts: SeqCTables, old_r1: U32, old_r2: U32, old_r3: U32, new_r1: U32, new_r2: U32, new_r3: U32, out_rev: W.Bytes) -> EncBlockOut:
  match smaller:
    case False{}: emit_raw_block(last_flag, n, chunk, cts, old_r1, old_r2, old_r3, out_rev)
    case True{}:
      hdr = (last_flag .|. 4 .|. (comp_size << 3n) : U32)
      o1 = push_le24(hdr, out_rev)
      o2 = rev_append(List.reverse(&2, U32, lit_sec_rev), o1)
      o3 = rev_append(List.reverse(&2, U32, seq_sec_rev), o2)
      EncBlockOut{cts, new_r1, new_r2, new_r3, o3}

def enc_blk_after_nb_hdr(nr: W.Bytes & U32, +seq_stream: W.Bytes, lit_sec: LitSecOut, last_flag: U32, +n: U32, chunk: W.Bytes, cts: SeqCTables, old_r1: U32, old_r2: U32, old_r3: U32, new_r1: U32, new_r2: U32, new_r3: U32, out_rev: W.Bytes) -> EncBlockOut:
  (nb_rev, nb_len) = nr
  LitSecOut{lit_rev, lit_len} = lit_sec
  +ss_len = W.count(U32, seq_stream)
  # modes byte = 0x00 (Predefined LL/OF/ML)
  seq_sec_rev = rev_append(seq_stream, 0 <> nb_rev)
  +comp_size = (lit_len + nb_len + 1 + ss_len : U32)
  emit_comp_or_raw(U32.is_lt(comp_size, n), last_flag, n, chunk, comp_size, lit_rev, seq_sec_rev, cts, old_r1, old_r2, old_r3, new_r1, new_r2, new_r3, out_rev)

def enc_blk_after_seq_enc(sr: SeqCTables & W.Bytes, nb_seqs: U32, lits_rev: W.Bytes, lit_len: U32, last_flag: U32, n: U32, chunk: W.Bytes, old_r1: U32, old_r2: U32, old_r3: U32, new_r1: U32, new_r2: U32, new_r3: U32, out_rev: W.Bytes) -> EncBlockOut:
  (cts2, seq_stream) = sr
  enc_blk_after_nb_hdr(push_nb_seqs(nb_seqs, Nil{}), seq_stream, build_lit_sec(lits_rev, lit_len), last_flag, n, chunk, cts2, old_r1, old_r2, old_r3, new_r1, new_r2, new_r3, out_rev)

def enc_blk_after_lz(lz: LzState, last_flag: U32, n: U32, chunk: W.Bytes, cts: SeqCTables, old_r1: U32, old_r2: U32, old_r3: U32, out_rev: W.Bytes) -> EncBlockOut:
  match lz:
    case LzDone{lits_rev, lit_len, seqs_rev, nb_seqs, nr1, nr2, nr3}:
      match nb_seqs:
        case 0: emit_raw_block(last_flag, n, chunk, cts, old_r1, old_r2, old_r3, out_rev)
        case +k:
          enc_blk_after_seq_enc(encode_sequences_stream(seqs_rev, cts), k, lits_rev, lit_len, last_flag, n, chunk, old_r1, old_r2, old_r3, nr1, nr2, nr3, out_rev)
    case LzCont{_, _, _, _, _, _, _, _, _, _, _}:
      emit_raw_block(last_flag, n, chunk, cts, old_r1, old_r2, old_r3, out_rev)

def enc_blk_try_comp(big: Bool, last_flag: U32, +n: U32, +chunk: W.Bytes, cts: SeqCTables, +r1: U32, +r2: U32, +r3: U32, out_rev: W.Bytes) -> EncBlockOut:
  match big:
    case False{}: emit_raw_block(last_flag, n, chunk, cts, r1, r2, r3, out_rev)
    case True{}:
      buf = fill_buf(chunk, 0, Array.new(U32, 17n, 0))
      ht = Array.new(U32, 14n, 0)
      lz = lz_loop(U32.to_nat(n), n, LzCont{buf, ht, 0, 0, r1, r2, r3, Nil{}, 0, Nil{}, 0})
      enc_blk_after_lz(lz, last_flag, n, chunk, cts, r1, r2, r3, out_rev)

def enc_blk_check_rle(rle_val: Maybe<&2, U32>, last_flag: U32, +n: U32, chunk: W.Bytes, cts: SeqCTables, r1: U32, r2: U32, r3: U32, out_rev: W.Bytes) -> EncBlockOut:
  match rle_val:
    case Some{b}:
      hdr = (last_flag .|. 2 .|. (n << 3n) : U32)
      EncBlockOut{cts, r1, r2, r3, b <> push_le24(hdr, out_rev)}
    case None{}:
      enc_blk_try_comp(U32.is_ge(n, 16), last_flag, n, chunk, cts, r1, r2, r3, out_rev)

def encode_block(last_flag: U32, n: U32, +chunk: W.Bytes, cts: SeqCTables, r1: U32, r2: U32, r3: U32, out_rev: W.Bytes) -> EncBlockOut:
  enc_blk_check_rle(is_all_equal(chunk), last_flag, n, chunk, cts, r1, r2, r3, out_rev)

# Multi-block loop
type EncLoopState is Type:
  ElDone{out_rev: W.Bytes}
  ElCont{rem: W.Bytes, cts: SeqCTables, r1: U32, r2: U32, r3: U32, out_rev: W.Bytes}

def enc_loop_after_blk(eb: EncBlockOut, rest: W.Bytes) -> EncLoopState:
  EncBlockOut{cts, r1, r2, r3, out_rev} = eb
  match rest:
    case Nil{}: ElDone{out_rev}
    case h <> t: ElCont{h <> t, cts, r1, r2, r3, out_rev}

def enc_loop_take(tr: W.Bytes & (W.Bytes & U32), cts: SeqCTables, r1: U32, r2: U32, r3: U32, out_rev: W.Bytes) -> EncLoopState:
  (rest0, pair) = tr
  (chunk, n) = pair
  +rest = {rest0 : W.Bytes}
  last_flag = Bool.to_u32(W.empty(U32, rest))
  enc_loop_after_blk(encode_block(last_flag, n, chunk, cts, r1, r2, r3, out_rev), rest)

def enc_blocks_loop(fuel: Nat, st: EncLoopState) -> W.Bytes:
  match fuel st:
    case _ ElDone{out_rev}: out_rev
    case 0n ElCont{_, _, _, _, _, out_rev}: out_rev
    case 1n+p ElCont{rem, cts, r1, r2, r3, out_rev}:
      enc_blocks_loop(p, enc_loop_take(take_len_go(rem, 131072, Nil{}, 0), cts, r1, r2, r3, out_rev))

# Frame header: Magic + Single_Segment=1 + Content_Checksum=1 + exact FCS
def push_frame_hdr_hi(le65791: Bool, +total_len: U32, acc: W.Bytes) -> W.Bytes:
  match le65791:
    case True{}: push_le16((total_len - 256 : U32), 100 <> acc)
    case False{}: push_le32(total_len, 164 <> acc)

def push_frame_hdr_go(le255: Bool, +total_len: U32, acc: W.Bytes) -> W.Bytes:
  match le255:
    case True{}: total_len <> 36 <> acc
    case False{}: push_frame_hdr_hi(U32.is_le(total_len, 65791), total_len, acc)

def push_frame_hdr(+total_len: U32) -> W.Bytes:
  # Magic 0xFD2FB528 in LE: 0x28, 0xB5, 0x2F, 0xFD
  magic_rev = push_le32(4247762216, Nil{})
  push_frame_hdr_go(U32.is_le(total_len, 255), total_len, magic_rev)

def encode_body(total_len: U32, bytes: W.Bytes, cksum: U32, hdr_rev: W.Bytes) -> W.Bytes:
  match total_len:
    case 0:
      # Single empty last Raw block: 0x01, 0x00, 0x00 + checksum
      List.reverse(&2, U32, push_le32(cksum, push_le24(1, hdr_rev)))
    case +n:
      ll_ct = build_fse_ctable(6, predef_ll_probs())
      of_ct = build_fse_ctable(5, predef_of_probs())
      ml_ct = build_fse_ctable(6, predef_ml_probs())
      fuel = U32.to_nat(((n >> 17n) + 2 : U32))
      body_rev = enc_blocks_loop(fuel, ElCont{bytes, SeqCTables{ll_ct, of_ct, ml_ct}, 1, 4, 8, hdr_rev})
      List.reverse(&2, U32, push_le32(cksum, body_rev))

def encode(+bytes: W.Bytes) -> W.Bytes:
  +total_len = W.count(U32, bytes)
  cksum = xxh64_low32(bytes)
  hdr_rev = push_frame_hdr(total_len)
  encode_body(total_len, bytes, cksum, hdr_rev)

