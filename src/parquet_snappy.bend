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

@unsafe def window(n: U32, bs: W.Bytes, acc: W.Bytes) -> W.R(W.Bytes):
  match n:
    case 0: Done{acc}
    case k:
      match bs:
        case h <> t: window((k - 1 : U32), t, h <> acc)
        case Nil{}: W.fail(W.Bytes, "truncated Snappy copy source")

# An overlapping copy repeats the original source bytes. A Snappy command
# emits at most 64 bytes, so its forward-ordered window is small.
@unsafe def replay(n: U32, bytes: W.Bytes, +cycle: W.Bytes, out: Output) -> W.R(Output):
  match n:
    case 0: Done{out}
    case k:
      match bytes:
        case h <> t: replay((k - 1 : U32), t, cycle, emit(h, out))
        case Nil{}:
          match cycle:
            case +h <> +t: replay((k - 1 : U32), t, h <> t, emit(h, out))
            case Nil{}: W.fail(Output, "empty Snappy copy source")

def copy(+n: U32, +offset: U32, +out: Output) -> W.R(Output):
  Out{+size, _, _} = out
  +span = U32.min(n, offset)
  +end = (size - offset + span : U32)
  do W.R<Output>:
    source : W.Bytes <- history(out, end, U32.is_lt((size - end : U32), 64))
    +bytes : W.Bytes <- window(span, source, Nil{})
    replay(n, bytes, bytes, out)

@unsafe def emit_literals(n: U32, bs: W.Bytes, out: Output) -> W.R(W.Bytes & Output):
  match n:
    case 0: Done{(bs, out)}
    case k:
      match bs:
        case Nil{}: W.fail(W.Bytes & Output, "truncated byte span")
        case h <> t: emit_literals((k - 1 : U32), t, emit(h, out))

def emit_literals_checked(ok: Bool, n: U32, bs: W.Bytes, out: Output) -> W.R(W.Bytes & Output):
  match ok:
    case True{}: emit_literals(n, bs, out)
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

@unsafe def commands_next(r: W.R(W.Bytes & Output), size: U32) -> W.R(W.Bytes):
  match r:
    case Fail{err}: Fail{err}
    case Done{pair}:
      (rest, next_out) = pair
      commands(rest, size, next_out)

def finish_block(ok: Bool, rev: W.Bytes) -> W.R(W.Bytes):
  match ok:
    case True{}: Done{List.reverse(&2, U32, rev)}
    case False{}: W.fail(W.Bytes, "truncated Snappy block")

@unsafe def commands(bs: W.Bytes, +size: U32, out: Output) -> W.R(W.Bytes):
  match bs:
    case Nil{}:
      Out{n, _, rev} = out
      finish_block(U32.is_eq(n, size), rev)
    case +tag <> tail:
      Out{+n, checkpoints, rev} = out
      commands_next(command((tag .&. 3 : U32), tag, (size - n : U32), Out{n, checkpoints, rev}, tail), size)

def decode(+expected: U32, bytes: W.Bytes) -> W.R(W.Bytes):
  do W.R<W.Bytes>:
    +step : W.Step<U32> <- W.step(U32, W.uint(bytes))
    W.check(U32.is_eq(expected, W.parsed(U32, step)), "Snappy length differs from page size")
    commands(W.rest(U32, step), expected, Out{0, Nil{}, Nil{}})
