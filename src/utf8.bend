import Base

def continuation(n: U32) -> U32:
  ((n .&. 63) .|. 128 : U32)

def is_scalar(+n: U32) -> Bool:
  U32.is_le(n, 1114111) && (U32.is_lt(n, 55296) || U32.is_gt(n, 57343))

def valid(s: String) -> Bool:
  match s:
    case SNil{}: True{}
    case SCon{Chr{n}, tail}: is_scalar(n) && valid(tail)

def push_scalar(+n: U32, acc: List<&2, U32>, ascii: Bool, two: Bool, three: Bool, ok: Bool) -> Result<&1, &1, (U32 & String), List<&2, U32>>:
  match ascii two three ok:
    case _ _ _ False{}: Fail{(22, "Invalid Unicode scalar in string")}
    case True{} _ _ _: Done{n <> acc}
    case _ True{} _ _: Done{continuation(n) <> ((n >> 6n) .|. 192 : U32) <> acc}
    case _ _ True{} _:
      Done{continuation(n) <> continuation((n >> 6n : U32)) <> ((n >> 12n) .|. 224 : U32) <> acc}
    case _ _ _ _:
      Done{continuation(n) <> continuation((n >> 6n : U32)) <> continuation((n >> 12n : U32)) <> ((n >> 18n) .|. 240 : U32) <> acc}

def encode_step(+n: U32, acc: List<&2, U32>, ascii: Bool) -> Result<&1, &1, (U32 & String), List<&2, U32>>:
  match ascii:
    case True{}: Done{n <> acc}
    case False{}: push_scalar(n, acc, False{}, U32.is_lt(n, 2048), U32.is_lt(n, 65536), is_scalar(n))

def encode_go(s: String, state: Result<&1, &1, (U32 & String), List<&2, U32>>) -> Result<&1, &1, (U32 & String), List<&2, U32>>:
  match s state:
    case _ Fail{err}: Fail{err}
    case SNil{} Done{acc}: Done{List.reverse(&2, U32, acc)}
    case SCon{Chr{+n}, tail} Done{acc}:
      encode_go(tail, encode_step(n, acc, U32.is_lt(n, 128)))

def encode(s: String) -> Result<&1, &1, (U32 & String), List<&2, U32>>:
  encode_go(s, Done{Nil{}})

def decode.check(ok: Bool, msg: String) -> Result<&1, &1, (U32 & String), Unit>:
  match ok:
    case True{}: Done{Unit{}}
    case False{}: Fail{(22, msg)}

type DecodeState is Data:
  Lead{}
  Cont{left: U32, word: U32, minimum: U32}

type DecodeAcc is Data:
  DecodeAcc{state: DecodeState, acc: String}

def decode.start(+h: U32, acc: String, two: Bool, three: Bool) -> Result<&1, &1, (U32 & String), DecodeAcc>:
  match two three:
    case True{} _:
      do Result<&1, &1, (U32 & String), DecodeAcc>:
        decode.check(U32.is_ge(h, 194), "invalid UTF-8 leading byte")
        return DecodeAcc{Cont{1, U32.and(h, 31), 128}, acc}
    case _ True{}: Done{DecodeAcc{Cont{2, U32.and(h, 15), 2048}, acc}}
    case _ _:
      do Result<&1, &1, (U32 & String), DecodeAcc>:
        decode.check(U32.is_le(h, 244), "invalid UTF-8 leading byte")
        return DecodeAcc{Cont{3, U32.and(h, 7), 65536}, acc}

def decode.lead_step(+h: U32, acc: String, ascii: Bool) -> Result<&1, &1, (U32 & String), DecodeAcc>:
  match ascii:
    case True{}: Done{DecodeAcc{Lead{}, SCon{Chr{h}, acc}}}
    case False{}: decode.start(h, acc, U32.is_lt(h, 224), U32.is_lt(h, 240))

def decode.cont_done(left: U32, +word: U32, minimum: U32, acc: String) -> Result<&1, &1, (U32 & String), DecodeAcc>:
  match left:
    case 1:
      do Result<&1, &1, (U32 & String), DecodeAcc>:
        decode.check(U32.is_ge(word, minimum) && U32.is_le(word, 1114111) && (U32.is_lt(word, 55296) || U32.is_gt(word, 57343)), "invalid UTF-8 code point")
        return DecodeAcc{Lead{}, SCon{Chr{word}, acc}}
    case k: Done{DecodeAcc{Cont{(k - 1 : U32), word, minimum}, acc}}

def decode.cont_step(+h: U32, left: U32, word: U32, minimum: U32, acc: String) -> Result<&1, &1, (U32 & String), DecodeAcc>:
  do Result<&1, &1, (U32 & String), DecodeAcc>:
    decode.check(U32.is_eq(U32.and(h, 192), 128), "invalid UTF-8 continuation")
    decode.cont_done(left, (word * 64 + (h .&. 63) : U32), minimum, acc)

# Decode text strictly, including checks for overlong forms and surrogate code points.
def decode.go(bs: List<&2, U32>, state: Result<&1, &1, (U32 & String), DecodeAcc>) -> Result<&1, &1, (U32 & String), String>:
  match bs state:
    case _ Fail{err}: Fail{err}
    case Nil{} Done{DecodeAcc{Lead{}, acc}}: Done{String.reverse(acc)}
    case Nil{} Done{DecodeAcc{Cont{_, _, _}, _}}: Fail{(22, "truncated UTF-8")}
    case +h <> t Done{DecodeAcc{Lead{}, acc}}:
      decode.go(t, decode.lead_step(h, acc, U32.is_lt(h, 128)))
    case h <> t Done{DecodeAcc{Cont{left, word, minimum}, acc}}:
      decode.go(t, decode.cont_step(h, left, word, minimum, acc))

def decode(bs: List<&2, U32>) -> Result<&1, &1, (U32 & String), String>:
  decode.go(bs, Done{DecodeAcc{Lead{}, ""}})
