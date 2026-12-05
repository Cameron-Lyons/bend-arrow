import Base
import ./parquet_wire.bend as W
import ./random_access_list.bend as Index

# Pure Bend RFC 1951 DEFLATE and RFC 1952 GZIP codec (decode and encode).

# ==============================================================================
# IEEE 802.3 CRC-32 (reflected polynomial 0xEDB88320)
# ==============================================================================

def crc_pick(b1: Bool, b0: Bool, v0: U32, v1: U32, v2: U32, v3: U32) -> U32:
  match b1 b0:
    case False{} False{}: v0
    case False{} True{}: v1
    case True{} False{}: v2
    case True{} True{}: v3

def crc_quad(b3: Bool, b2: Bool, b1: Bool, b0: Bool) -> U32:
  match b3 b2:
    case False{} False{}: crc_pick(b1, b0, 0, 498536548, 997073096, 651767980)
    case False{} True{}: crc_pick(b1, b0, 1994146192, 1802195444, 1303535960, 1342533948)
    case True{} False{}: crc_pick(b1, b0, 3988292384, 4027552580, 3604390888, 3412177804)
    case True{} True{}: crc_pick(b1, b0, 2607071920, 2262029012, 2685067896, 3183342108)

def crc_table(+nibble: U32) -> U32:
  crc_quad(U32.is_ne((nibble .&. 8 : U32), 0), U32.is_ne((nibble .&. 4 : U32), 0),
    U32.is_ne((nibble .&. 2 : U32), 0), U32.is_ne((nibble .&. 1 : U32), 0))

def crc_nibble(+v: U32) -> U32:
  U32.xor((v >> 4n : U32), crc_table((v .&. 15 : U32)))

def crc_byte(crc: U32, b: U32) -> U32:
  crc_nibble(crc_nibble(U32.xor(crc, (b .&. 255 : U32))))

def crc32(bytes: W.Bytes, crc: U32) -> U32:
  match bytes:
    case Nil{}: U32.xor(crc, 4294967295)
    case b <> tail: crc32(tail, crc_byte(crc, b))

def crc_and_len_go(bytes: W.Bytes, crc: U32, len: U32) -> U32 & U32:
  match bytes:
    case Nil{}: (U32.xor(crc, 4294967295), len)
    case b <> tail: crc_and_len_go(tail, crc_byte(crc, b), (len + 1 : U32))

# ==============================================================================
# Shared RFC 1951 Length / Distance Code Arithmetic
# ==============================================================================

type CodeSpec is Data:
  CodeSpec{base: U32, extra: U32}

def len_spec_small(small: Bool, +idx: U32) -> CodeSpec:
  match small:
    case True{}: CodeSpec{(3 + idx : U32), 0}
    case False{}:
      +extra = ((idx - 4) >> 2n : U32)
      rem = (idx .&. 3 : U32)
      CodeSpec{(3 + ((4 + rem) << U32.to_nat(extra)) : U32), extra}

def len_spec_285(is_max: Bool, +idx: U32) -> CodeSpec:
  match is_max:
    case True{}: CodeSpec{258, 0}
    case False{}: len_spec_small(U32.is_lt(idx, 8), idx)

def len_spec(sym: U32) -> CodeSpec:
  +idx = (sym - 257 : U32)
  len_spec_285(U32.is_eq(idx, 28), idx)

def dist_spec_small(small: Bool, +dsym: U32) -> CodeSpec:
  match small:
    case True{}: CodeSpec{(1 + dsym : U32), 0}
    case False{}:
      +extra = ((dsym - 2) >> 1n : U32)
      rem = (dsym .&. 1 : U32)
      CodeSpec{(1 + ((2 + rem) << U32.to_nat(extra)) : U32), extra}

def dist_spec(+dsym: U32) -> CodeSpec:
  dist_spec_small(U32.is_lt(dsym, 4), dsym)

# ==============================================================================
# Checkpointed Output Window (DEFLATE 32 KiB LZ77 sliding window + member CRC)
# ==============================================================================

type Output is Data:
  Out{
    size: U32,
    member_start: U32,
    crc: U32,
    checkpoints: Index.Index(W.Bytes),
    reversed: W.Bytes
  }

def remember(n: U32, mstart: U32, crc: U32, checkpoints: Index.Index(W.Bytes), +rev: W.Bytes, boundary: Bool) -> Output:
  match boundary:
    case True{}: Out{n, mstart, crc, Index.push(W.Bytes, rev, checkpoints), rev}
    case False{}: Out{n, mstart, crc, checkpoints, rev}

def emit(+b: U32, out: Output) -> Output:
  Out{n, mstart, crc, checkpoints, rev} = out
  +byte = (b .&. 255 : U32)
  +size = (n + 1 : U32)
  remember(size, mstart, crc_byte(crc, byte), checkpoints, byte <> rev, U32.is_zero((size .&. 63 : U32)))

def from_checkpoint(found: Maybe<&2, W.Bytes>, skip: U32) -> W.R(W.Bytes):
  match found:
    case None{}: W.fail(W.Bytes, "DEFLATE copy outside decoded prefix")
    case Some{rev}: W.skip(skip, rev)

def history(out: Output, +end: U32, recent: Bool) -> W.R(W.Bytes):
  Out{size, _, _, checkpoints, rev} = out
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
    case Nil{} _: W.fail(W.Bytes, "truncated DEFLATE copy source")

def replay(n: Nat, bytes: W.Bytes, +cycle: W.Bytes, out: Output) -> W.R(Output):
  match n:
    case 0n: Done{out}
    case 1n+k:
      match bytes:
        case h <> t: replay(k, t, cycle, emit(h, out))
        case Nil{}:
          match cycle:
            case +h <> +t: replay(k, t, h <> t, emit(h, out))
            case Nil{}: W.fail(Output, "empty DEFLATE copy source")

def copy_checked(ok: Bool, +n: U32, +offset: U32, +out: Output) -> W.R(Output):
  match ok:
    case False{}: W.fail(Output, "invalid DEFLATE back-reference")
    case True{}:
      Out{+size, _, _, _, _} = out
      +span = U32.min(n, offset)
      +end = (size - offset + span : U32)
      do W.R<Output>:
        source : W.Bytes <- history(out, end, U32.is_lt((size - end : U32), 64))
        +bytes : W.Bytes <- window(source, span, Nil{})
        replay(U32.to_nat(n), bytes, bytes, out)

def copy(+n: U32, +offset: U32, +expected: U32, +out: Output) -> W.R(Output):
  Out{+size, mstart, _, _, _} = out
  +mwritten = (size - mstart : U32)
  +left = (expected - size : U32)
  ok = U32.is_ne(offset, 0) && U32.is_le(offset, 32768) && U32.is_le(offset, mwritten) && U32.is_le(n, left)
  copy_checked(ok, n, offset, out)

# ==============================================================================
# DEFLATE Bit Reader (LSB-first within bytes, no over-reading)
# ==============================================================================

type Bits is Data:
  Bits{bytes: W.Bytes, buf: U32, avail: U32}

type BitVal is Data:
  BitVal{bits: Bits, val: U32}

def bv_bits(bv: BitVal) -> Bits:
  BitVal{b, _} = bv
  b

def bv_val(bv: BitVal) -> U32:
  BitVal{_, v} = bv
  v

def bit_mask(n: U32) -> U32:
  match n:
    case 32: 4294967295
    case k: ((1 << U32.to_nat(k)) - 1 : U32)

def read_bit(bits: Bits) -> W.R(BitVal):
  match bits:
    case Bits{Nil{}, _, 0}: W.fail(BitVal, "unexpected end of DEFLATE stream")
    case Bits{+h <> t, _, 0}:
      Done{BitVal{Bits{t, ((h .&. 255) >> 1n : U32), 7}, (h .&. 1 : U32)}}
    case Bits{bs, +buf, avail}:
      Done{BitVal{Bits{bs, (buf >> 1n : U32), (avail - 1 : U32)}, (buf .&. 1 : U32)}}

def read_bits_go(n: Nat, bits: Bits, acc: U32, +shift: U32) -> W.R(BitVal):
  match n:
    case 0n: Done{BitVal{bits, acc}}
    case 1n+k:
      match bits:
        case Bits{Nil{}, _, 0}: W.fail(BitVal, "unexpected end of DEFLATE stream")
        case Bits{+h <> t, _, 0}:
          read_bits_go(k, Bits{t, ((h .&. 255) >> 1n : U32), 7}, (acc .|. ((h .&. 1) << U32.to_nat(shift)) : U32), (shift + 1 : U32))
        case Bits{bs, +buf, avail}:
          read_bits_go(k, Bits{bs, (buf >> 1n : U32), (avail - 1 : U32)}, (acc .|. ((buf .&. 1) << U32.to_nat(shift)) : U32), (shift + 1 : U32))

def read_bits(need: U32, bits: Bits) -> W.R(BitVal):
  read_bits_go(U32.to_nat(need), bits, 0, 0)

def read_bits_msb(n: Nat, bits: Bits, acc: U32) -> W.R(BitVal):
  match n:
    case 0n: Done{BitVal{bits, acc}}
    case 1n+k:
      match bits:
        case Bits{Nil{}, _, 0}: W.fail(BitVal, "unexpected end of DEFLATE stream")
        case Bits{+h <> t, _, 0}:
          read_bits_msb(k, Bits{t, ((h .&. 255) >> 1n : U32), 7}, ((acc << 1n) .|. (h .&. 1) : U32))
        case Bits{bs, +buf, avail}:
          read_bits_msb(k, Bits{bs, (buf >> 1n : U32), (avail - 1 : U32)}, ((acc << 1n) .|. (buf .&. 1) : U32))

def align_byte(bits: Bits) -> W.Bytes:
  Bits{bs, _, _} = bits
  bs

# ==============================================================================
# Canonical Huffman Tree Builder and Decoder
# ==============================================================================

type Huff is Data:
  HEmpty{}
  HLeaf{sym: U32}
  HBranch{zero: Huff, one: Huff}

type HuffKind is Data:
  HKindCode{}
  HKindLit{}
  HKindDist{}

def huff_insert_go(depth: Nat, +code: U32, +mask: U32, sym: U32, tree: Huff, go_one: Bool) -> Huff:
  match depth tree go_one:
    case 0n _ _: HLeaf{sym}
    case 1n+p HBranch{z, o} False{}:
      +nm = (mask >> 1n : U32)
      HBranch{huff_insert_go(p, code, nm, sym, z, U32.is_ne((code .&. nm : U32), 0)), o}
    case 1n+p HBranch{z, o} True{}:
      +nm = (mask >> 1n : U32)
      HBranch{z, huff_insert_go(p, code, nm, sym, o, U32.is_ne((code .&. nm : U32), 0))}
    case 1n+p _ False{}:
      +nm = (mask >> 1n : U32)
      HBranch{huff_insert_go(p, code, nm, sym, HEmpty{}, U32.is_ne((code .&. nm : U32), 0)), HEmpty{}}
    case 1n+p _ True{}:
      +nm = (mask >> 1n : U32)
      HBranch{HEmpty{}, huff_insert_go(p, code, nm, sym, HEmpty{}, U32.is_ne((code .&. nm : U32), 0))}

def huff_insert(+len: U32, +code: U32, sym: U32, tree: Huff) -> Huff:
  +mask = (1 << U32.to_nat((len - 1 : U32)) : U32)
  huff_insert_go(U32.to_nat(len), code, mask, sym, tree, U32.is_ne((code .&. mask : U32), 0))

def huff_step(z: Huff, o: Huff, bit: Bool) -> Huff:
  match bit:
    case False{}: z
    case True{}: o

def huff_decode_go(fuel: Nat, tree: Huff, bits: Bits) -> W.R(BitVal):
  match fuel tree:
    case _ HEmpty{}: W.fail(BitVal, "invalid DEFLATE Huffman code")
    case _ HLeaf{sym}: Done{BitVal{bits, sym}}
    case 0n _: W.fail(BitVal, "DEFLATE Huffman code exceeds 15 bits")
    case 1n+p HBranch{z, o}:
      match bits:
        case Bits{Nil{}, _, 0}: W.fail(BitVal, "unexpected end of DEFLATE stream")
        case Bits{+h <> t, _, 0}:
          huff_decode_go(p, huff_step(z, o, U32.is_ne((h .&. 1 : U32), 0)), Bits{t, ((h .&. 255) >> 1n : U32), 7})
        case Bits{bs, +buf, avail}:
          huff_decode_go(p, huff_step(z, o, U32.is_ne((buf .&. 1 : U32), 0)), Bits{bs, (buf >> 1n : U32), (avail - 1 : U32)})

def huff_decode(tree: Huff, bits: Bits) -> W.R(BitVal):
  huff_decode_go(16n, tree, bits)

# Count code-length frequencies in a 16-slot Array<U32>.
type CountState is Type:
  CountSt{counts: Array<U32>, max_len: U32, total: U32, eob_ok: Bool}

def arr_inc_fin(idx: U32, r: Array<U32> & U32) -> Array<U32>:
  (arr, old) = r
  Array.set(U32, arr, idx, (old + 1 : U32))

def arr_inc(arr: Array<U32>, +idx: U32) -> Array<U32>:
  arr_inc_fin(idx, Array.get(U32, arr, idx))

def count_step(nonzero: Bool, +len: U32, idx: U32, st: CountState) -> CountState:
  match nonzero st:
    case False{} s: s
    case True{} CountSt{counts, max_len, total, eob_ok}:
      CountSt{arr_inc(counts, len), U32.max(max_len, len), (total + 1 : U32), eob_ok || U32.is_eq(idx, 256)}

def count_lens_go(lens: W.Bytes, +idx: U32, st: CountState) -> CountState:
  match lens:
    case Nil{}: st
    case +len <> rest:
      count_lens_go(rest, (idx + 1 : U32), count_step(U32.is_ne(len, 0), len, idx, st))

# Compute canonical next_code[1..max_bits] and check over-subscription / completeness.
type CodeGenState is Type:
  CGOver{}
  CGCont{counts: Array<U32>, next_codes: Array<U32>, len: U32, left: U32, code: U32, prev_cnt: U32}

def cg_update(over: Bool, counts: Array<U32>, next_codes: Array<U32>, +len: U32, left2: U32, +cnt: U32, code: U32, prev_cnt: U32) -> CodeGenState:
  match over:
    case True{}: CGOver{}
    case False{}:
      +ncode = ((code + prev_cnt) << 1n : U32)
      CGCont{counts, Array.set(U32, next_codes, len, ncode), (len + 1 : U32), (left2 - cnt : U32), ncode, cnt}

def cg_with_cnt(next_codes: Array<U32>, len: U32, left: U32, code: U32, prev_cnt: U32, r: Array<U32> & U32) -> CodeGenState:
  (counts, +cnt) = r
  +left2 = (left << 1n : U32)
  cg_update(U32.is_lt(left2, cnt), counts, next_codes, len, left2, cnt, code, prev_cnt)

def cg_loop(fuel: Nat, st: CodeGenState) -> CodeGenState:
  match fuel st:
    case _ CGOver{}: CGOver{}
    case 0n s: s
    case 1n+k CGCont{counts, next_codes, +len, left, code, prev_cnt}:
      cg_loop(k, cg_with_cnt(next_codes, len, left, code, prev_cnt, Array.get(U32, counts, len)))

type InsState is Type:
  InsSt{next_codes: Array<U32>, tree: Huff}

def ins_with_code(+len: U32, sym: U32, tree: Huff, r: Array<U32> & U32) -> InsState:
  (nc, +code) = r
  InsSt{Array.set(U32, nc, len, (code + 1 : U32)), huff_insert(len, code, sym, tree)}

def ins_step(nonzero: Bool, +len: U32, sym: U32, st: InsState) -> InsState:
  match nonzero st:
    case False{} s: s
    case True{} InsSt{nc, tree}: ins_with_code(len, sym, tree, Array.get(U32, nc, len))

def ins_lens_go(lens: W.Bytes, +sym: U32, st: InsState) -> Huff:
  match lens:
    case Nil{}:
      InsSt{_, tree} = st
      tree
    case +len <> rest:
      ins_lens_go(rest, (sym + 1 : U32), ins_step(U32.is_ne(len, 0), len, sym, st))

def finish_huff_checked(ok: Bool, err: String, lens: W.Bytes, nc: Array<U32>) -> W.R(Huff):
  match ok:
    case False{}: W.fail(Huff, err)
    case True{}: Done{ins_lens_go(lens, 0, InsSt{nc, HEmpty{}})}

def finish_huff_dist(empty: Bool, left: U32, max_len: U32, total: U32, lens: W.Bytes, nc: Array<U32>) -> W.R(Huff):
  match empty:
    case True{}: Done{HEmpty{}}
    case False{}:
      ok = U32.is_zero(left) || (U32.is_eq(max_len, 1) && U32.is_eq(total, 1))
      finish_huff_checked(ok, "incomplete DEFLATE distance Huffman tree", lens, nc)

def finish_huff_kind(kind: HuffKind, left: U32, max_len: U32, +total: U32, eob_ok: Bool, lens: W.Bytes, nc: Array<U32>) -> W.R(Huff):
  match kind:
    case HKindCode{}:
      finish_huff_checked(U32.is_zero(left), "incomplete DEFLATE code-length Huffman tree", lens, nc)
    case HKindLit{}:
      ok = eob_ok && (U32.is_zero(left) || (U32.is_eq(max_len, 1) && U32.is_eq(total, 1)))
      finish_huff_checked(ok, "invalid DEFLATE lit/len Huffman tree", lens, nc)
    case HKindDist{}:
      finish_huff_dist(U32.is_zero(total), left, max_len, total, lens, nc)

def finish_huff(kind: HuffKind, max_len: U32, total: U32, eob_ok: Bool, lens: W.Bytes, cg: CodeGenState) -> W.R(Huff):
  match cg:
    case CGOver{}: W.fail(Huff, "oversubscribed DEFLATE Huffman tree")
    case CGCont{_, nc, _, left, _, _}:
      finish_huff_kind(kind, left, max_len, total, eob_ok, lens, nc)

def build_huff_from_counts(kind: HuffKind, max_bits: U32, lens: W.Bytes, cst: CountState) -> W.R(Huff):
  CountSt{counts, max_len, total, eob_ok} = cst
  cg = cg_loop(U32.to_nat(max_bits), CGCont{counts, [0 : U32^4n], 1, 1, 0, 0})
  finish_huff(kind, max_len, total, eob_ok, lens, cg)

def build_huff(kind: HuffKind, max_bits: U32, +lens: W.Bytes) -> W.R(Huff):
  build_huff_from_counts(kind, max_bits, lens, count_lens_go(lens, 0, CountSt{[0 : U32^4n], 0, 0, False{}}))

# ==============================================================================
# Fixed and Dynamic Huffman Tables
# ==============================================================================

type LitTable is Data:
  FixedLit{}
  DynLit{tree: Huff}

type DistTable is Data:
  FixedDist{}
  DynDist{tree: Huff}

def fixed_lit_9(bits: Bits, v8: U32) -> W.R(BitVal):
  do W.R<BitVal>:
    +r : BitVal <- read_bit(bits)
    v9 : U32 = ((v8 << 1n) .|. bv_val(r) : U32)
    return BitVal{bv_bits(r), (144 + (v9 - 400) : U32)}

def fixed_lit_8_hi(in_280: Bool, bits: Bits, v8: U32) -> W.R(BitVal):
  match in_280:
    case True{}: Done{BitVal{bits, (280 + (v8 - 192) : U32)}}
    case False{}: fixed_lit_9(bits, v8)

def fixed_lit_8_branch(in_lo: Bool, bits: Bits, +v8: U32) -> W.R(BitVal):
  match in_lo:
    case True{}: Done{BitVal{bits, (v8 - 48 : U32)}}
    case False{}: fixed_lit_8_hi(U32.is_le(v8, 199), bits, v8)

def fixed_lit_8(bits: Bits, v7: U32) -> W.R(BitVal):
  do W.R<BitVal>:
    +r : BitVal <- read_bit(bits)
    +v8 : U32 = ((v7 << 1n) .|. bv_val(r) : U32)
    fixed_lit_8_branch(U32.is_le(v8, 191), bv_bits(r), v8)

def fixed_lit_7_branch(is_7: Bool, bits: Bits, v7: U32) -> W.R(BitVal):
  match is_7:
    case True{}: Done{BitVal{bits, (256 + v7 : U32)}}
    case False{}: fixed_lit_8(bits, v7)

def decode_lit_sym(tab: LitTable, bits: Bits) -> W.R(BitVal):
  match tab:
    case DynLit{tree}: huff_decode(tree, bits)
    case FixedLit{}:
      do W.R<BitVal>:
        +r : BitVal <- read_bits_msb(7n, bits, 0)
        +v7 : U32 = bv_val(r)
        fixed_lit_7_branch(U32.is_le(v7, 23), bv_bits(r), v7)

def decode_dist_sym(tab: DistTable, bits: Bits) -> W.R(BitVal):
  match tab:
    case DynDist{tree}: huff_decode(tree, bits)
    case FixedDist{}: read_bits_msb(5n, bits, 0)

# Dynamic Huffman header (BTYPE=2)

def clen_order() -> W.Bytes:
  [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

type ClenState is Type:
  ClenSt{bits: Bits, arr: Array<U32>}

def read_clen_step(sym: U32, arr: Array<U32>, r: W.R(BitVal)) -> W.R(ClenState):
  match r:
    case Fail{e}: Fail{e}
    case Done{BitVal{bits, v}}: Done{ClenSt{bits, Array.set(U32, arr, sym, v)}}

def read_clens_go(n: Nat, order: W.Bytes, st: W.R(ClenState)) -> W.R(ClenState):
  match n order st:
    case _ _ Fail{e}: Fail{e}
    case 0n _ Done{s}: Done{s}
    case 1n+k sym <> rest Done{ClenSt{bits, arr}}:
      read_clens_go(k, rest, read_clen_step(sym, arr, read_bits(3, bits)))
    case _ Nil{} Done{s}: Done{s}

def arr_to_rev_go(n: Nat, +idx: U32, acc: W.Bytes, r: Array<U32> & U32) -> W.Bytes:
  match n r:
    case 0n Tuple{_, v}: v <> acc
    case 1n+k Tuple{arr, v}:
      +next = (idx + 1 : U32)
      arr_to_rev_go(k, next, v <> acc, Array.get(U32, arr, next))

def clen_arr_to_list(arr: Array<U32>) -> W.Bytes:
  List.reverse(&2, U32, arr_to_rev_go(18n, 0, Nil{}, Array.get(U32, arr, 0)))

def repeat_u32(n: Nat, +v: U32, acc: W.Bytes) -> W.Bytes:
  match n:
    case 0n: acc
    case 1n+k: repeat_u32(k, v, v <> acc)

type RleState is Data:
  RleSt{bits: Bits, rem: U32, prev: U32, has_prev: Bool, rev: W.Bytes}

def rle_emit(ok: Bool, +count: U32, +val: U32, bits: Bits, rem: U32, rev: W.Bytes) -> W.R(RleState):
  match ok:
    case False{}: W.fail(RleState, "DEFLATE code-length RLE overflow")
    case True{}:
      Done{RleSt{bits, (rem - count : U32), val, True{}, repeat_u32(U32.to_nat(count), val, rev)}}

def rle_repeat_prev(has_prev: Bool, prev: U32, bits: Bits, +rem: U32, rev: W.Bytes) -> W.R(RleState):
  match has_prev:
    case False{}: W.fail(RleState, "DEFLATE code-length repeat 16 without previous length")
    case True{}:
      do W.R<RleState>:
        +bv : BitVal <- read_bits(2, bits)
        +cnt : U32 = (bv_val(bv) + 3 : U32)
        rle_emit(U32.is_le(cnt, rem), cnt, prev, bv_bits(bv), rem, rev)

def rle_special(sym: U32, bits: Bits, +rem: U32, prev: U32, has_prev: Bool, rev: W.Bytes) -> W.R(RleState):
  match sym:
    case 16: rle_repeat_prev(has_prev, prev, bits, rem, rev)
    case 17:
      do W.R<RleState>:
        +bv : BitVal <- read_bits(3, bits)
        +cnt : U32 = (bv_val(bv) + 3 : U32)
        rle_emit(U32.is_le(cnt, rem), cnt, 0, bv_bits(bv), rem, rev)
    case 18:
      do W.R<RleState>:
        +bv : BitVal <- read_bits(7, bits)
        +cnt : U32 = (bv_val(bv) + 11 : U32)
        rle_emit(U32.is_le(cnt, rem), cnt, 0, bv_bits(bv), rem, rev)
    case _: W.fail(RleState, "invalid DEFLATE code-length symbol")

def rle_dispatch(is_lit: Bool, +sym: U32, bits: Bits, rem: U32, prev: U32, has_prev: Bool, rev: W.Bytes) -> W.R(RleState):
  match is_lit:
    case True{}: Done{RleSt{bits, (rem - 1 : U32), sym, True{}, sym <> rev}}
    case False{}: rle_special(sym, bits, rem, prev, has_prev, rev)

def rle_step(clen_tree: Huff, st: RleState) -> W.R(RleState):
  RleSt{bits, rem, prev, has_prev, rev} = st
  do W.R<RleState>:
    +bv : BitVal <- huff_decode(clen_tree, bits)
    +sym : U32 = bv_val(bv)
    rle_dispatch(U32.is_lt(sym, 16), sym, bv_bits(bv), rem, prev, has_prev, rev)

def rle_loop(fuel: Nat, +clen_tree: Huff, st: W.R(RleState)) -> W.R(Bits & W.Bytes):
  match fuel st:
    case _ Fail{e}: Fail{e}
    case _ Done{RleSt{bits, 0, _, _, rev}}: Done{(bits, List.reverse(&2, U32, rev))}
    case 0n Done{_}: W.fail(Bits & W.Bytes, "DEFLATE code-length RLE exceeded count")
    case 1n+k Done{s}: rle_loop(k, clen_tree, rle_step(clen_tree, s))

type DynTables is Data:
  DynTables{bits: Bits, lit: LitTable, dist: DistTable}

def split_lens_go(bs: W.Bytes, n: U32, acc: W.Bytes) -> W.R(W.Bytes & W.Bytes):
  match bs n:
    case rest 0: Done{(List.reverse(&2, U32, acc), rest)}
    case h <> t k: split_lens_go(t, (k - 1 : U32), h <> acc)
    case Nil{} _: W.fail(W.Bytes & W.Bytes, "truncated DEFLATE code lengths")

def build_dyn_trees(b2: Bits, parts: W.Bytes & W.Bytes) -> W.R(DynTables):
  (lit_lens, dist_lens) = parts
  do W.R<DynTables>:
    lit_tree : Huff <- build_huff(HKindLit{}, 15, lit_lens)
    dist_tree : Huff <- build_huff(HKindDist{}, 15, dist_lens)
    return DynTables{b2, DynLit{lit_tree}, DynDist{dist_tree}}

def split_dyn_lens(num_lit: U32, rle_res: Bits & W.Bytes) -> W.R(DynTables):
  (b2, all_lens) = rle_res
  do W.R<DynTables>:
    parts : W.Bytes & W.Bytes <- split_lens_go(all_lens, num_lit, Nil{})
    build_dyn_trees(b2, parts)

def decode_dyn_finish(+num_lit: U32, num_dist: U32, clen_st: ClenState) -> W.R(DynTables):
  ClenSt{bits, arr} = clen_st
  +total = (num_lit + num_dist : U32)
  do W.R<DynTables>:
    clen_tree : Huff <- build_huff(HKindCode{}, 7, clen_arr_to_list(arr))
    rle_res : Bits & W.Bytes <- rle_loop(U32.to_nat(total), clen_tree, Done{RleSt{bits, total, 0, False{}, Nil{}}})
    split_dyn_lens(num_lit, rle_res)

def decode_dyn_tables(bits: Bits) -> W.R(DynTables):
  do W.R<DynTables>:
    +bv1 : BitVal <- read_bits(5, bits)
    +bv2 : BitVal <- read_bits(5, bv_bits(bv1))
    +bv3 : BitVal <- read_bits(4, bv_bits(bv2))
    +num_lit : U32 = (bv_val(bv1) + 257 : U32)
    num_dist : U32 = (bv_val(bv2) + 1 : U32)
    num_clen : U32 = (bv_val(bv3) + 4 : U32)
    W.check(U32.is_le(num_lit, 286), "DEFLATE HLIT exceeds 286")
    clen_st : ClenState <- read_clens_go(U32.to_nat(num_clen), clen_order(), Done{ClenSt{bv_bits(bv3), [0 : U32^5n]}})
    decode_dyn_finish(num_lit, num_dist, clen_st)

# ==============================================================================
# DEFLATE Block Decoders (Stored, Fixed, Dynamic)
# ==============================================================================

type BlockState is Data:
  BlockSt{bits: Bits, out: Output}

type SymState is Data:
  SymCont{bits: Bits, out: Output}
  SymDone{bits: Bits, out: Output}

def decode_match_dist_spec(spec: CodeSpec, match_len: U32, bits: Bits, expected: U32, out: Output) -> W.R(SymState):
  CodeSpec{dbase, dextra} = spec
  do W.R<SymState>:
    +d_bv : BitVal <- read_bits(dextra, bits)
    out2 : Output <- copy(match_len, (dbase + bv_val(d_bv) : U32), expected, out)
    return SymCont{bv_bits(d_bv), out2}

def decode_match_dist(ok: Bool, match_len: U32, dsym: U32, bits: Bits, expected: U32, out: Output) -> W.R(SymState):
  match ok:
    case False{}: W.fail(SymState, "invalid DEFLATE distance symbol")
    case True{}: decode_match_dist_spec(dist_spec(dsym), match_len, bits, expected, out)

def decode_match_spec(spec: CodeSpec, dist_tab: DistTable, bits: Bits, expected: U32, out: Output) -> W.R(SymState):
  CodeSpec{lbase, lextra} = spec
  do W.R<SymState>:
    +l_bv : BitVal <- read_bits(lextra, bits)
    +d_bv : BitVal <- decode_dist_sym(dist_tab, bv_bits(l_bv))
    +dsym : U32 = bv_val(d_bv)
    decode_match_dist(U32.is_lt(dsym, 30), (lbase + bv_val(l_bv) : U32), dsym, bv_bits(d_bv), expected, out)

def decode_match(sym: U32, dist_tab: DistTable, bits: Bits, expected: U32, out: Output) -> W.R(SymState):
  decode_match_spec(len_spec(sym), dist_tab, bits, expected, out)

def decode_lit_emit(ok: Bool, sym: U32, bits: Bits, out: Output) -> W.R(SymState):
  match ok:
    case False{}: W.fail(SymState, "GZIP decoded output exceeds expected length")
    case True{}: Done{SymCont{bits, emit(sym, out)}}

def decode_sym_match(ok: Bool, sym: U32, dist_tab: DistTable, bits: Bits, expected: U32, out: Output) -> W.R(SymState):
  match ok:
    case True{}: decode_match(sym, dist_tab, bits, expected, out)
    case False{}: W.fail(SymState, "invalid DEFLATE literal/length symbol")

def decode_sym_nonlit(is_eob: Bool, +sym: U32, dist_tab: DistTable, bits: Bits, expected: U32, out: Output) -> W.R(SymState):
  match is_eob:
    case True{}: Done{SymDone{bits, out}}
    case False{}: decode_sym_match(U32.is_le(sym, 285), sym, dist_tab, bits, expected, out)

def decode_sym_dispatch(is_lit: Bool, +sym: U32, dist_tab: DistTable, bits: Bits, +expected: U32, +out: Output) -> W.R(SymState):
  match is_lit:
    case True{}:
      Out{size, _, _, _, _} = out
      decode_lit_emit(U32.is_lt(size, expected), sym, bits, out)
    case False{}: decode_sym_nonlit(U32.is_eq(sym, 256), sym, dist_tab, bits, expected, out)

def decode_sym_step(lit_tab: LitTable, dist_tab: DistTable, expected: U32, bits: Bits, out: Output) -> W.R(SymState):
  do W.R<SymState>:
    +bv : BitVal <- decode_lit_sym(lit_tab, bits)
    +sym : U32 = bv_val(bv)
    decode_sym_dispatch(U32.is_lt(sym, 256), sym, dist_tab, bv_bits(bv), expected, out)

def decode_syms_loop(fuel: Nat, +lit_tab: LitTable, +dist_tab: DistTable, +expected: U32, st: W.R(SymState)) -> W.R(BlockState):
  match fuel st:
    case _ Fail{e}: Fail{e}
    case _ Done{SymDone{bits, out}}: Done{BlockSt{bits, out}}
    case 0n Done{_}: W.fail(BlockState, "DEFLATE block exceeded expected output")
    case 1n+k Done{SymCont{bits, out}}:
      decode_syms_loop(k, lit_tab, dist_tab, expected, decode_sym_step(lit_tab, dist_tab, expected, bits, out))

def decode_huff_block(lit_tab: LitTable, dist_tab: DistTable, +expected: U32, bits: Bits, +out: Output) -> W.R(BlockState):
  Out{size, _, _, _, _} = out
  left = (expected - size : U32)
  decode_syms_loop(1n+U32.to_nat(left), lit_tab, dist_tab, expected, Done{SymCont{bits, out}})

def emit_stored_go(bs: W.Bytes, n: U32, out: Output) -> W.R(BlockState):
  match bs n:
    case rest 0: Done{BlockSt{Bits{rest, 0, 0}, out}}
    case h <> t k: emit_stored_go(t, (k - 1 : U32), emit(h, out))
    case Nil{} _: W.fail(BlockState, "truncated DEFLATE stored block")

def decode_stored_checked(ok: Bool, len: U32, rest: W.Bytes, out: Output) -> W.R(BlockState):
  match ok:
    case False{}: W.fail(BlockState, "GZIP stored block exceeds expected length")
    case True{}: emit_stored_go(rest, len, out)

def decode_stored_hdr(bs: W.Bytes, expected: U32, +out: Output) -> W.R(BlockState):
  match bs:
    case l0 <> l1 <> n0 <> n1 <> rest:
      Out{size, _, _, _, _} = out
      +len = ((l0 .&. 255) .|. ((l1 .&. 255) << 8n) : U32)
      nlen = ((n0 .&. 255) .|. ((n1 .&. 255) << 8n) : U32)
      do W.R<BlockState>:
        W.check(U32.is_eq(U32.xor(len, nlen), 65535), "DEFLATE stored block NLEN mismatch")
        decode_stored_checked(U32.is_le(len, (expected - size : U32)), len, rest, out)
    case _: W.fail(BlockState, "truncated DEFLATE stored block header")

def decode_dyn_block(dt: DynTables, expected: U32, out: Output) -> W.R(BlockState):
  DynTables{b2, lit, dist} = dt
  decode_huff_block(lit, dist, expected, b2, out)

def decode_block_type(btype: U32, expected: U32, bits: Bits, out: Output) -> W.R(BlockState):
  match btype:
    case 0: decode_stored_hdr(align_byte(bits), expected, out)
    case 1: decode_huff_block(FixedLit{}, FixedDist{}, expected, bits, out)
    case 2:
      do W.R<BlockState>:
        dt : DynTables <- decode_dyn_tables(bits)
        decode_dyn_block(dt, expected, out)
    case _: W.fail(BlockState, "invalid DEFLATE block type 3")

type DeflateState is Data:
  DefCont{bits: Bits, out: Output}
  DefDone{bits: Bits, out: Output}

def deflate_wrap(is_final: Bool, st: BlockState) -> DeflateState:
  match is_final st:
    case True{} BlockSt{bits, out}: DefDone{bits, out}
    case False{} BlockSt{bits, out}: DefCont{bits, out}

def deflate_step(expected: U32, bits: Bits, out: Output) -> W.R(DeflateState):
  do W.R<DeflateState>:
    +bv1 : BitVal <- read_bit(bits)
    +bv2 : BitVal <- read_bits(2, bv_bits(bv1))
    st : BlockState <- decode_block_type(bv_val(bv2), expected, bv_bits(bv2), out)
    return deflate_wrap(U32.is_ne(bv_val(bv1), 0), st)

def deflate_loop(fuel: Nat, +expected: U32, st: W.R(DeflateState)) -> W.R(W.Bytes & Output):
  match fuel st:
    case _ Fail{e}: Fail{e}
    case _ Done{DefDone{bits, out}}: Done{(align_byte(bits), out)}
    case 0n Done{_}: W.fail(W.Bytes & Output, "DEFLATE block limit exceeded")
    case 1n+k Done{DefCont{bits, out}}:
      deflate_loop(k, expected, deflate_step(expected, bits, out))

# ==============================================================================
# RFC 1952 GZIP Header, Trailer, and Concatenated Member Decoder
# ==============================================================================

type HdrCursor is Data:
  HdrCur{bytes: W.Bytes, crc: U32}

def hdr_skip_crc(bs: W.Bytes, n: U32, crc: U32) -> W.R(HdrCursor):
  match bs n:
    case rest 0: Done{HdrCur{rest, crc}}
    case h <> t k: hdr_skip_crc(t, (k - 1 : U32), crc_byte(crc, h))
    case Nil{} _: W.fail(HdrCursor, "truncated GZIP FEXTRA field")

def hdr_extra(has_extra: Bool, cur: HdrCursor) -> W.R(HdrCursor):
  match has_extra:
    case False{}: Done{cur}
    case True{}:
      HdrCur{bs, crc} = cur
      match bs:
        case +x0 <> +x1 <> rest:
          xlen = ((x0 .&. 255) .|. ((x1 .&. 255) << 8n) : U32)
          hdr_skip_crc(rest, xlen, crc_byte(crc_byte(crc, x0), x1))
        case _: W.fail(HdrCursor, "truncated GZIP FEXTRA length")

def hdr_zstr_go(bs: W.Bytes, crc: U32) -> W.R(HdrCursor):
  match bs:
    case Nil{}: W.fail(HdrCursor, "truncated GZIP header string")
    case 0 <> rest: Done{HdrCur{rest, crc_byte(crc, 0)}}
    case h <> rest: hdr_zstr_go(rest, crc_byte(crc, h))

def hdr_opt_zstr(present: Bool, cur: HdrCursor) -> W.R(HdrCursor):
  match present:
    case False{}: Done{cur}
    case True{}:
      HdrCur{bs, crc} = cur
      hdr_zstr_go(bs, crc)

def hdr_hcrc(has_hcrc: Bool, cur: HdrCursor) -> W.R(W.Bytes):
  match has_hcrc cur:
    case False{} HdrCur{bs, _}: Done{bs}
    case True{} HdrCur{bs, crc}:
      match bs:
        case c0 <> c1 <> rest:
          want = ((c0 .&. 255) .|. ((c1 .&. 255) << 8n) : U32)
          got = (U32.xor(crc, 4294967295) .&. 65535 : U32)
          do W.R<W.Bytes>:
            W.check(U32.is_eq(want, got), "GZIP header CRC16 mismatch")
            return rest
        case _: W.fail(W.Bytes, "truncated GZIP FHCRC field")

def parse_gzip_header(bs: W.Bytes) -> W.R(W.Bytes):
  match bs:
    case +id1 <> +id2 <> +cm <> +flg <> +m0 <> +m1 <> +m2 <> +m3 <> +xfl <> +os <> rest:
      c0 = crc_byte(crc_byte(crc_byte(crc_byte(crc_byte(4294967295, id1), id2), cm), flg), m0)
      c1 = crc_byte(crc_byte(crc_byte(crc_byte(crc_byte(c0, m1), m2), m3), xfl), os)
      do W.R<W.Bytes>:
        W.check(U32.is_eq(id1, 31) && U32.is_eq(id2, 139), "invalid GZIP magic")
        W.check(U32.is_eq(cm, 8), "unsupported GZIP compression method")
        W.check(U32.is_zero((flg .&. 224 : U32)), "reserved GZIP header flags set")
        h1 : HdrCursor <- hdr_extra(U32.is_ne((flg .&. 4 : U32), 0), HdrCur{rest, c1})
        h2 : HdrCursor <- hdr_opt_zstr(U32.is_ne((flg .&. 8 : U32), 0), h1)
        h3 : HdrCursor <- hdr_opt_zstr(U32.is_ne((flg .&. 16 : U32), 0), h2)
        hdr_hcrc(U32.is_ne((flg .&. 2 : U32), 0), h3)
    case _: W.fail(W.Bytes, "truncated GZIP header")

type MemberState is Data:
  MemCont{bytes: W.Bytes, out: Output}
  MemDone{out: Output}

def verify_trailer(bs: W.Bytes, out: Output) -> W.R(MemberState):
  Out{+size, mstart, crc, checkpoints, rev} = out
  do W.R<MemberState>:
    +s_crc : W.Step<U32> <- W.step(U32, W.le32(bs))
    +s_isize : W.Step<U32> <- W.step(U32, W.le32(W.rest(U32, s_crc)))
    actual_crc : U32 = U32.xor(crc, 4294967295)
    actual_isize : U32 = (size - mstart : U32)
    W.check(U32.is_eq(actual_crc, W.parsed(U32, s_crc)), "GZIP CRC-32 mismatch")
    W.check(U32.is_eq(actual_isize, W.parsed(U32, s_isize)), "GZIP ISIZE mismatch")
    +rest : W.Bytes = W.rest(U32, s_isize)
    +next_out : Output = Out{size, size, 4294967295, checkpoints, rev}
    return Bool.pick(MemberState, W.empty(U32, rest), MemDone{next_out}, MemCont{rest, next_out})

def verify_trailer_pair(res: W.Bytes & Output) -> W.R(MemberState):
  (tail, out2) = res
  verify_trailer(tail, out2)

def decode_member_step(block_fuel: Nat, expected: U32, bs: W.Bytes, out: Output) -> W.R(MemberState):
  do W.R<MemberState>:
    body : W.Bytes <- parse_gzip_header(bs)
    res : W.Bytes & Output <- deflate_loop(block_fuel, expected, Done{DefCont{Bits{body, 0, 0}, out}})
    verify_trailer_pair(res)

def decode_members_loop(fuel: Nat, +block_fuel: Nat, +expected: U32, st: W.R(MemberState)) -> W.R(W.Bytes):
  match fuel st:
    case _ Fail{e}: Fail{e}
    case _ Done{MemDone{Out{size, _, _, _, rev}}}:
      do W.R<W.Bytes>:
        W.check(U32.is_eq(size, expected), "GZIP decoded size differs from expected")
        return List.reverse(&2, U32, rev)
    case 0n Done{_}: W.fail(W.Bytes, "GZIP member limit exceeded")
    case 1n+k Done{MemCont{bs, out}}:
      decode_members_loop(k, block_fuel, expected, decode_member_step(block_fuel, expected, bs, out))

def decode(+expected: U32, +bytes: W.Bytes) -> W.R(W.Bytes):
  +in_len = W.count(U32, bytes)
  +fuel : Nat = 1n+U32.to_nat(in_len)
  do W.R<W.Bytes>:
    W.check(U32.is_ne(in_len, 0), "empty GZIP input")
    decode_members_loop(fuel, fuel, expected, Done{MemCont{bytes, Out{0, 0, 4294967295, Nil{}, Nil{}}}})

# ==============================================================================
# RFC 1951 DEFLATE + RFC 1952 GZIP Encoder (LZ77 + Fixed Huffman / Stored)
# ==============================================================================

type BitWriter is Data:
  BW{buf: U32, bits: U32, rev: W.Bytes, count: U32}

def bw_drain(fuel: Nat, +buf: U32, +bits: U32, rev: W.Bytes, count: U32, has_byte: Bool) -> BitWriter:
  match fuel has_byte:
    case _ False{}: BW{buf, bits, rev, count}
    case 0n True{}: BW{buf, bits, rev, count}
    case 1n+k True{}:
      +nbits = (bits - 8 : U32)
      bw_drain(k, (buf >> 8n : U32), nbits, (buf .&. 255 : U32) <> rev, (count + 1 : U32), U32.is_ge(nbits, 8))

def bw_write(bw: BitWriter, val: U32, nbits: U32) -> BitWriter:
  BW{buf, +bits, rev, count} = bw
  nbuf = (buf .|. (val << U32.to_nat(bits)) : U32)
  +total = (bits + nbits : U32)
  bw_drain(3n, nbuf, total, rev, count, U32.is_ge(total, 8))

def bw_align_if(nonempty: Bool, buf: U32, rev: W.Bytes, count: U32) -> BitWriter:
  match nonempty:
    case False{}: BW{0, 0, rev, count}
    case True{}: BW{0, 0, (buf .&. 255 : U32) <> rev, (count + 1 : U32)}

def bw_align(bw: BitWriter) -> BitWriter:
  BW{buf, +bits, rev, count} = bw
  bw_align_if(U32.is_ne(bits, 0), buf, rev, count)

def rev_bits_16(+x: U32) -> U32:
  +a = (((x .&. 21845) << 1n) .|. ((x >> 1n) .&. 21845) : U32)
  +b = (((a .&. 13107) << 2n) .|. ((a >> 2n) .&. 13107) : U32)
  +c = (((b .&. 3855) << 4n) .|. ((b >> 4n) .&. 3855) : U32)
  (((c .&. 255) << 8n) .|. ((c >> 8n) .&. 255) : U32)

def rev_bits(code: U32, +len: U32) -> U32:
  (rev_bits_16(code) >> U32.to_nat((16 - len : U32)) : U32)

def bw_write_huff(bw: BitWriter, code: U32, +len: U32) -> BitWriter:
  bw_write(bw, rev_bits(code, len), len)

def bw_fixed_lit_hi(is_280: Bool, bw: BitWriter, sym: U32) -> BitWriter:
  match is_280:
    case True{}: bw_write_huff(bw, (192 + (sym - 280) : U32), 8)
    case False{}: bw_write_huff(bw, (sym - 256 : U32), 7)

def bw_fixed_lit_mid(is_byte: Bool, bw: BitWriter, +sym: U32) -> BitWriter:
  match is_byte:
    case True{}: bw_write_huff(bw, (400 + (sym - 144) : U32), 9)
    case False{}: bw_fixed_lit_hi(U32.is_ge(sym, 280), bw, sym)

def bw_fixed_lit_branch(is_lo: Bool, bw: BitWriter, +sym: U32) -> BitWriter:
  match is_lo:
    case True{}: bw_write_huff(bw, (48 + sym : U32), 8)
    case False{}: bw_fixed_lit_mid(U32.is_le(sym, 255), bw, sym)

def bw_fixed_lit(bw: BitWriter, +sym: U32) -> BitWriter:
  bw_fixed_lit_branch(U32.is_le(sym, 143), bw, sym)

# Inverse length and distance coding for Fixed Huffman encoding

def len_extra_bits(+d: U32) -> U32:
  e1 = Bool.pick(U32, U32.is_lt(d, 16), 1, 2)
  e2 = Bool.pick(U32, U32.is_lt(d, 64), 3, Bool.pick(U32, U32.is_lt(d, 128), 4, 5))
  Bool.pick(U32, U32.is_lt(d, 32), e1, e2)

def bw_emit_len_small(small: Bool, bw: BitWriter, +d: U32) -> BitWriter:
  match small:
    case True{}: bw_fixed_lit(bw, (257 + d : U32))
    case False{}:
      +e = len_extra_bits(d)
      rem = ((d >> U32.to_nat(e)) - 4 : U32)
      sym = (261 + (e << 2n) + rem : U32)
      ext = (d .&. bit_mask(e) : U32)
      bw_write(bw_fixed_lit(bw, sym), ext, e)

def bw_emit_len_258(is_258: Bool, bw: BitWriter, len: U32) -> BitWriter:
  match is_258:
    case True{}: bw_fixed_lit(bw, 285)
    case False{}:
      +d = (len - 3 : U32)
      bw_emit_len_small(U32.is_lt(d, 8), bw, d)

def bw_emit_len(bw: BitWriter, +len: U32) -> BitWriter:
  bw_emit_len_258(U32.is_eq(len, 258), bw, len)

def log2_15(+v: U32) -> U32:
  +b8 = U32.is_ge(v, 256)
  +v1 = Bool.pick(U32, b8, (v >> 8n : U32), v)
  +b4 = U32.is_ge(v1, 16)
  +v2 = Bool.pick(U32, b4, (v1 >> 4n : U32), v1)
  +b2 = U32.is_ge(v2, 4)
  +v3 = Bool.pick(U32, b2, (v2 >> 2n : U32), v2)
  b1 = U32.is_ge(v3, 2)
  (Bool.pick(U32, b8, 8, 0) + Bool.pick(U32, b4, 4, 0) + Bool.pick(U32, b2, 2, 0) + Bool.pick(U32, b1, 1, 0) : U32)

def bw_emit_dist_small(small: Bool, bw: BitWriter, +d: U32) -> BitWriter:
  match small:
    case True{}: bw_write_huff(bw, d, 5)
    case False{}:
      +e = (log2_15(d) - 1 : U32)
      rem = ((d >> U32.to_nat(e)) - 2 : U32)
      dsym = (2 + (e << 1n) + rem : U32)
      ext = (d .&. bit_mask(e) : U32)
      bw_write(bw_write_huff(bw, dsym, 5), ext, e)

def bw_emit_dist(bw: BitWriter, dist: U32) -> BitWriter:
  +d = (dist - 1 : U32)
  bw_emit_dist_small(U32.is_lt(d, 4), bw, d)

def bw_emit_match(bw: BitWriter, len: U32, dist: U32) -> BitWriter:
  bw_emit_dist(bw_emit_len(bw, len), dist)

# ==============================================================================
# LZ77 Hash-Chain Matcher over a Chunk (<= 65535 bytes)
# ==============================================================================

def hash3(+b0: U32, b1: U32, b2: U32) -> U32:
  ((((b0 * 31 + b1) * 31 + b2) .^. (b0 << 7n)) .&. 4095 : U32)

def load_chunk_go(bs: W.Bytes, +n: U32, +i: U32, arr: Array<U32>, raw_rev: W.Bytes) -> (W.Bytes & (U32 & W.Bytes)) & Array<U32>:
  match bs n:
    case rest 0: ((rest, (i, raw_rev)), arr)
    case Nil{} _: ((Nil{}, (i, raw_rev)), arr)
    case +h <> t k:
      +byte = (h .&. 255 : U32)
      load_chunk_go(t, (k - 1 : U32), (i + 1 : U32), Array.set(U32, arr, i, byte), byte <> raw_rev)

def cmp_pair_2(x: U32, r: Array<U32> & U32) -> Array<U32> & Bool:
  (buf, y) = r
  (buf, U32.is_eq(x, y))

def cmp_pair_1(j: U32, r: Array<U32> & U32) -> Array<U32> & Bool:
  (buf, x) = r
  cmp_pair_2(x, Array.get(U32, buf, j))

def cmp_pair(buf: Array<U32>, i: U32, j: U32) -> Array<U32> & Bool:
  cmp_pair_1(j, Array.get(U32, buf, i))

def match_len_go(fuel: Nat, +cpos: U32, +pos: U32, +len: U32, r: Array<U32> & Bool) -> Array<U32> & U32:
  match fuel r:
    case _ Tuple{buf, False{}}: (buf, len)
    case 0n Tuple{buf, True{}}: (buf, (len + 1 : U32))
    case 1n+k Tuple{buf, True{}}:
      +nlen = (len + 1 : U32)
      match_len_go(k, cpos, pos, nlen, cmp_pair(buf, (cpos + nlen : U32), (pos + nlen : U32)))

def match_len(buf: Array<U32>, +cpos: U32, +pos: U32, max_len: U32) -> Array<U32> & U32:
  match_len_go(U32.to_nat((max_len - 1 : U32)), cpos, pos, 0, cmp_pair(buf, cpos, pos))

type MatchStep is Type:
  MDone{buf: Array<U32>, prev: Array<U32>, best_len: U32, best_dist: U32}
  MNext{buf: Array<U32>, prev: Array<U32>, cand: U32, best_len: U32, best_dist: U32}

def match_pick_next(stop: Bool, buf: Array<U32>, prev: Array<U32>, next_cand: U32, best_len: U32, best_dist: U32) -> MatchStep:
  match stop:
    case True{}: MDone{buf, prev, best_len, best_dist}
    case False{}: MNext{buf, prev, next_cand, best_len, best_dist}

def match_after_prev(buf: Array<U32>, cand: U32, +max_len: U32, +best_len: U32, best_dist: U32, r: Array<U32> & U32) -> MatchStep:
  (prev, +next_cand) = r
  stop = U32.is_ge(best_len, 64) || U32.is_ge(best_len, max_len) || U32.is_zero(next_cand) || U32.is_ge(next_cand, cand)
  match_pick_next(stop, buf, prev, next_cand, best_len, best_dist)

def match_after_len(prev: Array<U32>, +cand: U32, cpos: U32, dist: U32, max_len: U32, +best_len: U32, best_dist: U32, r: Array<U32> & U32) -> MatchStep:
  (buf, +len) = r
  +better = U32.is_gt(len, best_len)
  nlen = Bool.pick(U32, better, len, best_len)
  ndist = Bool.pick(U32, better, dist, best_dist)
  match_after_prev(buf, cand, max_len, nlen, ndist, Array.get(U32, prev, (cpos .&. 32767 : U32)))

def match_after_quick(prev: Array<U32>, +cand: U32, +cpos: U32, pos: U32, dist: U32, +max_len: U32, +best_len: U32, best_dist: U32, r: Array<U32> & Bool) -> MatchStep:
  match r:
    case Tuple{buf, False{}}:
      match_after_prev(buf, cand, max_len, best_len, best_dist, Array.get(U32, prev, (cpos .&. 32767 : U32)))
    case Tuple{buf, True{}}:
      match_after_len(prev, cand, cpos, dist, max_len, best_len, best_dist, match_len(buf, cpos, pos, max_len))

def match_try_cand(ok: Bool, buf: Array<U32>, prev: Array<U32>, +cand: U32, +pos: U32, max_len: U32, +best_len: U32, best_dist: U32) -> MatchStep:
  match ok:
    case False{}: MDone{buf, prev, best_len, best_dist}
    case True{}:
      +cpos = (cand - 1 : U32)
      dist = (pos - cpos : U32)
      match_after_quick(prev, cand, cpos, pos, dist, max_len, best_len, best_dist,
        cmp_pair(buf, (cpos + best_len : U32), (pos + best_len : U32)))

def find_match_go(fuel: Nat, +pos: U32, +max_len: U32, st: MatchStep) -> MatchStep:
  match fuel st:
    case _ MDone{buf, prev, bl, bd}: MDone{buf, prev, bl, bd}
    case 0n MNext{buf, prev, _, bl, bd}: MDone{buf, prev, bl, bd}
    case 1n+k MNext{buf, prev, +cand, bl, bd}:
      ok = U32.is_ne(cand, 0) && U32.is_le(cand, pos) && U32.is_le((pos + 1 - cand : U32), 32768)
      find_match_go(k, pos, max_len, match_try_cand(ok, buf, prev, cand, pos, max_len, bl, bd))

# Read 3 bytes at pos and update hash tables (head and prev), returning previous head.
type HashInsRes is Type:
  HashIns{buf: Array<U32>, head: Array<U32>, prev: Array<U32>, b0: U32, old_head: U32}

def hash_ins_4(buf: Array<U32>, prev: Array<U32>, pos: U32, b0: U32, r: Array<U32> & U32) -> HashInsRes:
  (head, +old_head) = r
  HashIns{buf, head, Array.set(U32, prev, (pos .&. 32767 : U32), old_head), b0, old_head}

def hash_ins_3(head: Array<U32>, prev: Array<U32>, +pos: U32, +b0: U32, b1: U32, r: Array<U32> & U32) -> HashInsRes:
  (buf, b2) = r
  h = hash3(b0, b1, b2)
  hash_ins_4(buf, prev, pos, b0, Array.swap(U32, head, h, (pos + 1 : U32)))

def hash_ins_2(head: Array<U32>, prev: Array<U32>, +pos: U32, b0: U32, r: Array<U32> & U32) -> HashInsRes:
  (buf, b1) = r
  hash_ins_3(head, prev, pos, b0, b1, Array.get(U32, buf, (pos + 2 : U32)))

def hash_ins_1(head: Array<U32>, prev: Array<U32>, +pos: U32, r: Array<U32> & U32) -> HashInsRes:
  (buf, b0) = r
  hash_ins_2(head, prev, pos, b0, Array.get(U32, buf, (pos + 1 : U32)))

def hash_insert(buf: Array<U32>, head: Array<U32>, prev: Array<U32>, +pos: U32) -> HashInsRes:
  hash_ins_1(head, prev, pos, Array.get(U32, buf, pos))

# Insert intermediate positions for short matches (len <= 32).
type LzState is Type:
  LzSt{buf: Array<U32>, head: Array<U32>, prev: Array<U32>, bw: BitWriter, pos: U32}
  LzDone{bw: BitWriter}

def insert_many_one_res(bw: BitWriter, cur: U32, res: HashInsRes) -> LzState:
  HashIns{buf2, head2, prev2, _, _} = res
  LzSt{buf2, head2, prev2, bw, cur}

def insert_many_one(st: LzState, +pos: U32) -> LzState:
  match st:
    case LzDone{bw}: LzDone{bw}
    case LzSt{buf, head, prev, bw, cur}:
      insert_many_one_res(bw, cur, hash_insert(buf, head, prev, pos))

def insert_many_go(n: Nat, in_range: Bool, +p: U32, +limit: U32, st: LzState) -> LzState:
  match n in_range:
    case 0n _: st
    case _ False{}: st
    case 1n+k True{}:
      +np = (p + 1 : U32)
      insert_many_go(k, U32.is_le((np + 3 : U32), limit), np, limit, insert_many_one(st, p))

def insert_if_short(do_ins: Bool, +start: U32, count: U32, +limit: U32, st: LzState) -> LzState:
  match do_ins:
    case False{}: st
    case True{}: insert_many_go(U32.to_nat(count), U32.is_le((start + 3 : U32), limit), start, limit, st)

def lz_emit_decision(use_match: Bool, buf: Array<U32>, head: Array<U32>, prev: Array<U32>, bw: BitWriter, +pos: U32, chunk_len: U32, b0: U32, +bl: U32, bd: U32) -> LzState:
  match use_match:
    case True{}:
      bw2 = bw_emit_match(bw, bl, bd)
      next_pos = (pos + bl : U32)
      insert_if_short(U32.is_le(bl, 32), (pos + 1 : U32), (bl - 1 : U32), chunk_len, LzSt{buf, head, prev, bw2, next_pos})
    case False{}:
      LzSt{buf, head, prev, bw_fixed_lit(bw, b0), (pos + 1 : U32)}

def lz_after_match(head: Array<U32>, bw: BitWriter, pos: U32, chunk_len: U32, b0: U32, res: MatchStep) -> LzState:
  match res:
    case MDone{buf, prev, +bl, +bd}:
      use_match = U32.is_ge(bl, 4) || (U32.is_eq(bl, 3) && U32.is_le(bd, 4096))
      lz_emit_decision(use_match, buf, head, prev, bw, pos, chunk_len, b0, bl, bd)
    case MNext{buf, prev, _, +bl, +bd}:
      use_match = U32.is_ge(bl, 4) || (U32.is_eq(bl, 3) && U32.is_le(bd, 4096))
      lz_emit_decision(use_match, buf, head, prev, bw, pos, chunk_len, b0, bl, bd)

def lz_lit_tail(head: Array<U32>, prev: Array<U32>, bw: BitWriter, pos: U32, r: Array<U32> & U32) -> LzState:
  (buf, b0) = r
  LzSt{buf, head, prev, bw_fixed_lit(bw, b0), (pos + 1 : U32)}

def lz_after_hash(bw: BitWriter, +pos: U32, +chunk_len: U32, res: HashInsRes) -> LzState:
  HashIns{buf2, head2, prev2, b0, old_head} = res
  max_len = U32.min(258, (chunk_len - pos : U32))
  mres = find_match_go(16n, pos, max_len, MNext{buf2, prev2, old_head, 2, 0})
  lz_after_match(head2, bw, pos, chunk_len, b0, mres)

def lz_step_branch(can_match: Bool, buf: Array<U32>, head: Array<U32>, prev: Array<U32>, bw: BitWriter, +pos: U32, +chunk_len: U32) -> LzState:
  match can_match:
    case False{}: lz_lit_tail(head, prev, bw, pos, Array.get(U32, buf, pos))
    case True{}: lz_after_hash(bw, pos, chunk_len, hash_insert(buf, head, prev, pos))

def lz_step(done: Bool, buf: Array<U32>, head: Array<U32>, prev: Array<U32>, bw: BitWriter, +pos: U32, +chunk_len: U32) -> LzState:
  match done:
    case True{}: LzDone{bw}
    case False{}: lz_step_branch(U32.is_le((pos + 3 : U32), chunk_len), buf, head, prev, bw, pos, chunk_len)

def lz_loop(fuel: Nat, +chunk_len: U32, st: LzState) -> BitWriter:
  match fuel st:
    case _ LzDone{bw}: bw
    case 0n LzSt{_, _, _, bw, _}: bw
    case 1n+k LzSt{buf, head, prev, bw, +pos}:
      lz_loop(k, chunk_len, lz_step(U32.is_ge(pos, chunk_len), buf, head, prev, bw, pos, chunk_len))

def compress_fixed_chunk(buf: Array<U32>, +chunk_len: U32, is_final: Bool, buf0: U32, bits0: U32) -> BitWriter:
  bfinal = Bool.to_u32(is_final)
  bw0 = bw_write(bw_write(BW{buf0, bits0, Nil{}, 0}, bfinal, 1), 1, 2)
  bw1 = lz_loop(U32.to_nat(chunk_len), chunk_len, LzSt{buf, [0 : U32^12n], [0 : U32^15n], bw0, 0})
  bw_fixed_lit(bw1, 256)

# ==============================================================================
# Per-Chunk Stored vs Fixed Huffman Selection and GZIP Framing
# ==============================================================================

def rev_append(chunk_rev: W.Bytes, main_rev: W.Bytes) -> W.Bytes:
  List.reverse.go(&2, U32, List.reverse(&2, U32, chunk_rev), main_rev)

def emit_stored_aligned(+chunk_len: U32, raw_rev: W.Bytes, bw1: BitWriter) -> BitWriter:
  BW{_, _, rev1, cnt1} = bw1
  +nlen = U32.xor(chunk_len, 65535)
  hdr_rev : W.Bytes = ((nlen >> 8n) .&. 255 : U32) <> (nlen .&. 255 : U32) <> ((chunk_len >> 8n) .&. 255 : U32) <> (chunk_len .&. 255 : U32) <> rev1
  BW{0, 0, rev_append(raw_rev, hdr_rev), (cnt1 + 4 + chunk_len : U32)}

def emit_stored_chunk(bw: BitWriter, is_final: Bool, chunk_len: U32, raw_rev: W.Bytes) -> BitWriter:
  emit_stored_aligned(chunk_len, raw_rev, bw_align(bw_write(bw_write(bw, Bool.to_u32(is_final), 1), 0, 2)))

def pick_block(use_huff: Bool, main_bw: BitWriter, huff_bw: BitWriter, is_final: Bool, chunk_len: U32, raw_rev: W.Bytes) -> BitWriter:
  match use_huff:
    case True{}:
      BW{_, _, main_rev, main_cnt} = main_bw
      BW{hbuf, hbits, hrev, hcnt} = huff_bw
      BW{hbuf, hbits, rev_append(hrev, main_rev), (main_cnt + hcnt : U32)}
    case False{}:
      emit_stored_chunk(main_bw, is_final, chunk_len, raw_rev)

def encode_pick_chunk(bw: BitWriter, bits0: U32, +is_final: Bool, +chunk_len: U32, raw_rev: W.Bytes, +huff_bw: BitWriter) -> BitWriter:
  BW{_, +hbits, _, +hcnt} = huff_bw
  huff_bits_raw = (hcnt * 8 + hbits : U32)
  huff_bits_final = ((hcnt + Bool.to_u32(U32.is_ne(hbits, 0))) * 8 : U32)
  huff_cmp = Bool.pick(U32, is_final, huff_bits_final, huff_bits_raw)
  hdr_bytes = Bool.pick(U32, U32.is_le((bits0 + 3 : U32), 8), 1, 2)
  stored_bits = ((hdr_bytes + 4 + chunk_len) * 8 : U32)
  pick_block(U32.is_lt(huff_cmp, stored_bits), bw, huff_bw, is_final, chunk_len, raw_rev)

def encode_loaded_chunk(+bw: BitWriter, loaded: (W.Bytes & (U32 & W.Bytes)) & Array<U32>) -> W.Bytes & BitWriter:
  BW{buf0, +bits0, _, _} = bw
  ((+rest, (+chunk_len, raw_rev)), buf) = loaded
  +is_final = W.empty(U32, rest)
  (rest, encode_pick_chunk(bw, bits0, is_final, chunk_len, raw_rev, compress_fixed_chunk(buf, chunk_len, is_final, buf0, bits0)))

def encode_chunks_go(fuel: Nat, st: W.Bytes & BitWriter) -> BitWriter:
  match fuel st:
    case _ Tuple{Nil{}, bw}: bw_align(bw)
    case 0n Tuple{_, bw}: bw_align(bw)
    case 1n+k Tuple{bs, bw}:
      encode_chunks_go(k, encode_loaded_chunk(bw, load_chunk_go(bs, 65535, 0, [0 : U32^16n], Nil{})))

def append_le32_rev(+w: U32, rev: W.Bytes) -> W.Bytes:
  ((w >> 24n) .&. 255 : U32) <> ((w >> 16n) .&. 255 : U32) <> ((w >> 8n) .&. 255 : U32) <> (w .&. 255 : U32) <> rev

def gzip_header_rev() -> W.Bytes:
  [255, 0, 0, 0, 0, 0, 0, 8, 139, 31]

def encode_finish_frame(crc: U32, len: U32, bw: BitWriter) -> W.Bytes:
  BW{_, _, body_rev, _} = bw
  List.reverse(&2, U32, append_le32_rev(len, append_le32_rev(crc, body_rev)))

def encode_nonempty(is_empty: Bool, bytes: W.Bytes, crc: U32, +len: U32) -> W.Bytes:
  match is_empty:
    case True{}:
      # 10-byte GZIP header + 5-byte final empty stored block + 8-byte zero trailer.
      [31, 139, 8, 0, 0, 0, 0, 0, 0, 255, 1, 0, 0, 255, 255, 0, 0, 0, 0, 0, 0, 0, 0]
    case False{}:
      nchunks = ((len / 65535) + 2 : U32)
      encode_finish_frame(crc, len, encode_chunks_go(U32.to_nat(nchunks), (bytes, BW{0, 0, gzip_header_rev(), 10})))

def encode_with_meta(bytes: W.Bytes, meta: U32 & U32) -> W.Bytes:
  (crc, +len) = meta
  encode_nonempty(U32.is_zero(len), bytes, crc, len)

def encode(+bytes: W.Bytes) -> W.Bytes:
  encode_with_meta(bytes, crc_and_len_go(bytes, 4294967295, 0))
