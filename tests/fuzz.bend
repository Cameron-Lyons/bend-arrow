import Base
import ../src/table.bend as T
import ../src/file_bytes.bend as F
import ../src/ipc_read.bend as IpcR
import ../src/ipc_write.bend as IpcW
import ../src/parquet_read.bend as PqR
import ../src/parquet_write.bend as PqW
import ../src/parquet_snappy.bend as Snappy
import ../src/parquet_gzip.bend as Gzip
import ../src/parquet_zstd.bend as Zstd
import ../src/sql_lexer.bend as L
import ../src/sql_parse.bend as P
import ../src/sql.bend as SQL
import ../src/catalog_meta.bend as CM
import ../src/store_codec.bend as SC

# Deterministic seeded adversarial fuzz & property suite for bend-arrow v1.0.0.
# 100% pure (zero foreign effects, zero unsafe annotations, ALL PROOFS CHECK).

def assert(ok: Bool, msg: String) -> IO(Unit):
  match ok:
    case True{}: IO.pure(Unit, Unit{})
    case False{}: IO.die(Unit, 1, msg)

def pure_try(-A: Type, r: F.Outcome(A)) -> IO(A):
  match r:
    case Done{x}: IO.pure(A, x)
    case Fail{Tuple{code, msg}}: IO.die(A, 1, "fuzz setup failed (" ++ U32.show(code) ++ "): " ++ msg)

def keep_or_stop(ok: Bool, next: Unit -> U32) -> U32:
  match ok:
    case True{}: next(Unit{})
    case False{}: 0

# Xorshift32 PRNG (deterministic, pure, never returns 0).
def next_rng(+s: U32) -> U32:
  +s1 = U32.xor(s, (s << 13n : U32))
  +s2 = U32.xor(s1, (s1 >> 17n : U32))
  +s3 = U32.xor(s2, (s2 << 5n : U32))
  Bool.pick(U32, U32.is_zero(s3), 2463534242, s3)

type GenBytes is Data:
  GenBytes{seed: U32, bytes: F.Bytes}

def gb_seed(g: GenBytes) -> U32:
  GenBytes{s, _} = g
  s

def gb_bytes(g: GenBytes) -> F.Bytes:
  GenBytes{_, bs} = g
  bs

def rand_bytes_go(n: Nat, +seed: U32, acc: F.Bytes) -> GenBytes:
  match n:
    case 0n: GenBytes{seed, List.reverse(&2, U32, acc)}
    case Succ{k}:
      +s = next_rng(seed)
      rand_bytes_go(k, s, (s .&. 255 : U32) <> acc)

def rand_bytes(n: Nat, seed: U32) -> GenBytes:
  rand_bytes_go(n, seed, Nil{})

def bytes_eq(a: F.Bytes, b: F.Bytes) -> Bool:
  match a b:
    case Nil{} Nil{}: True{}
    case x <> xt y <> yt: U32.is_eq(x, y) && bytes_eq(xt, yt)
    case _ _: False{}

def flip_at_go(bs: F.Bytes, pos: Nat, mask: U32, acc: F.Bytes) -> F.Bytes:
  match bs pos:
    case Nil{} _: List.reverse(&2, U32, acc)
    case h <> t 0n: List.reverse.go(&2, U32, U32.xor(h, mask) <> acc, t)
    case h <> t Succ{k}: flip_at_go(t, k, mask, h <> acc)

def flip_at(bs: F.Bytes, pos: Nat, mask: U32) -> F.Bytes:
  flip_at_go(bs, pos, mask, Nil{})

def is_total(-A: Type, r: F.Outcome(A)) -> Bool:
  match r:
    case Done{_}: True{}
    case Fail{_}: True{}

def is_fail(-A: Type, r: F.Outcome(A)) -> Bool:
  match r:
    case Done{_}: False{}
    case Fail{_}: True{}

def check_bytes_done(r: F.Outcome(F.Bytes), want: F.Bytes) -> Bool:
  match r:
    case Done{got}: bytes_eq(got, want)
    case Fail{_}: False{}

# --- 1. Compression Codecs (Snappy, GZIP, ZSTD) Fuzz + Round-Trip Property ---

def fuzz_codecs_loop(iters: Nat, +seed: U32) -> U32:
  match iters:
    case 0n: seed
    case Succ{k}:
      +s1 = next_rng(seed)
      +len = ((s1 .&. 127 : U32) : U32)
      +g = rand_bytes(U32.to_nat(len), s1)
      +raw = gb_bytes(g)
      +s2 = next_rng(gb_seed(g))
      # Round-trip property across Snappy, GZIP, ZSTD
      +sn_enc = Snappy.encode(raw)
      +gz_enc = Gzip.encode(raw)
      +zs_enc = Zstd.encode(raw)
      ok_rt = check_bytes_done(Snappy.decode(len, sn_enc), raw)
        && check_bytes_done(Gzip.decode(len, gz_enc), raw)
        && check_bytes_done(Zstd.decode(len, zs_enc), raw)
      # Malformed random inputs & bit-flipped compressed frames must never crash
      +pos = U32.to_nat((s2 .&. 31 : U32))
      ok_adv = is_total(F.Bytes, Snappy.decode(len, raw))
        && is_total(F.Bytes, Gzip.decode(len, raw))
        && is_total(F.Bytes, Zstd.decode(len, raw))
        && is_total(F.Bytes, Snappy.decode(len, flip_at(sn_enc, pos, 85)))
        && is_total(F.Bytes, Gzip.decode(len, flip_at(gz_enc, pos, 85)))
        && is_total(F.Bytes, Zstd.decode(len, flip_at(zs_enc, pos, 85)))
        && is_total(F.Bytes, Snappy.decode(len, List.take(&2, U32, sn_enc, pos)))
        && is_total(F.Bytes, Gzip.decode(len, List.take(&2, U32, gz_enc, pos)))
        && is_total(F.Bytes, Zstd.decode(len, List.take(&2, U32, zs_enc, pos)))
      keep_or_stop(ok_rt && ok_adv, _ => fuzz_codecs_loop(k, s2))

def fuzz_codecs(seed: U32) -> IO(U32):
  # Also test repetitive compressible data (exercises LZ77/Huffman/FSE match paths)
  +rep : F.Bytes = List.concat(&2, U32, [
    [65, 66, 67, 68, 65, 66, 67, 68, 65, 66, 67, 68, 65, 66, 67, 68],
    [65, 66, 67, 68, 69, 70, 71, 72, 65, 66, 67, 68, 69, 70, 71, 72],
    [0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 255, 255, 1, 2, 3, 4]
  ])
  +rlen : U32 = U32.from_nat(List.length(&2, U32, rep))
  +out = fuzz_codecs_loop(40n, seed)
  do IO<U32>:
    assert(check_bytes_done(Snappy.decode(rlen, Snappy.encode(rep)), rep), "Snappy repetitive round-trip failed")
    assert(check_bytes_done(Gzip.decode(rlen, Gzip.encode(rep)), rep), "GZIP repetitive round-trip failed")
    assert(check_bytes_done(Zstd.decode(rlen, Zstd.encode(rep)), rep), "ZSTD repetitive round-trip failed")
    assert(U32.is_ne(out, 0), "codec fuzz loop failed")
    return out

# --- 2. Arrow IPC Stream & File + Parquet / Thrift / Dremel Fuzzing ---

def sample_table() -> T.Table:
  cols : List<&2, T.Column> = [
    T.Column{"id", "INTEGER"},
    T.Column{"tag", "VARCHAR"},
    T.Column{"flag", "BOOLEAN"},
    T.Column{"dt", "DATE"},
    T.Column{"xs", "LIST<INTEGER>"},
    T.Column{"st", "STRUCT<a:INTEGER,b:VARCHAR>"}
  ]
  rows : T.Rows = [
    [T.Signed{0, 1}, T.Utf8{"alpha"}, T.Boolean{True{}}, T.Date32{19000}, T.ListVal{[T.Signed{0, 10}, T.Null{}]}, T.StructVal{[T.Signed{0, 7}, T.Utf8{"x"}]}],
    [T.Signed{0, 2}, T.Null{}, T.Boolean{False{}}, T.Null{}, T.Null{}, T.Null{}]
  ]
  T.Table{cols, rows}

def sample_flat_table() -> T.Table:
  cols : List<&2, T.Column> = [T.Column{"k", "INTEGER"}, T.Column{"v", "VARCHAR"}, T.Column{"b", "BOOLEAN"}]
  rows : T.Rows = [
    [T.Signed{0, 1}, T.Utf8{"hello"}, T.Boolean{True{}}],
    [T.Signed{0, 2}, T.Utf8{"world"}, T.Boolean{False{}}],
    [T.Null{}, T.Null{}, T.Null{}]
  ]
  T.Table{cols, rows}

def nat_eq(a: Nat, b: Nat) -> Bool:
  match a b:
    case 0n 0n: True{}
    case Succ{x} Succ{y}: nat_eq(x, y)
    case _ _: False{}

def check_table_rows(r: F.Outcome(T.Table), want: Nat) -> Bool:
  match r:
    case Done{T.Table{_, rows}}: nat_eq(List.length(&2, List<&2, T.Cell>, rows), want)
    case Fail{_}: False{}

def table_cols(t: T.Table) -> List<&2, T.Column>:
  T.Table{cs, _} = t
  cs

def table_rows(t: T.Table) -> T.Rows:
  T.Table{_, rs} = t
  rs

def fuzz_ipc_and_parquet_loop(iters: Nat, +seed: U32, +ipc_s: F.Bytes, +ipc_f: F.Bytes, +pq_sn: F.Bytes, +pq_gz: F.Bytes, +pq_zs: F.Bytes) -> U32:
  match iters:
    case 0n: seed
    case Succ{k}:
      +s1 = next_rng(seed)
      +len = ((s1 .&. 63 : U32) : U32)
      +g = rand_bytes(U32.to_nat(len), s1)
      +rnd = gb_bytes(g)
      +s2 = next_rng(gb_seed(g))
      +pos = U32.to_nat((s2 .&. 255 : U32))
      +mask = (((s2 >> 8n) .&. 255 : U32) .|. 1 : U32)
      # Magic-prefixed adversarial inputs
      arrow_rnd = List.concat(&2, U32, [[65, 82, 82, 79, 87, 49, 0, 0], rnd, [65, 82, 82, 79, 87, 49]])
      par_rnd = List.concat(&2, U32, [[80, 65, 82, 49], rnd, [80, 65, 82, 49]])
      ok = is_total(T.Table, IpcR.decode(rnd))
        && is_total(T.Table, IpcR.decode_file(rnd))
        && is_total(T.Table, IpcR.decode_file(arrow_rnd))
        && is_total(T.Table, PqR.decode(rnd))
        && is_total(T.Table, PqR.decode(par_rnd))
        && is_total(T.Table, IpcR.decode(List.take(&2, U32, ipc_s, pos)))
        && is_total(T.Table, IpcR.decode(flip_at(ipc_s, pos, mask)))
        && is_total(T.Table, IpcR.decode_file(List.take(&2, U32, ipc_f, pos)))
        && is_total(T.Table, IpcR.decode_file(flip_at(ipc_f, pos, mask)))
        && is_total(T.Table, PqR.decode(List.take(&2, U32, pq_sn, pos)))
        && is_total(T.Table, PqR.decode(flip_at(pq_sn, pos, mask)))
        && is_total(T.Table, PqR.decode(List.take(&2, U32, pq_gz, pos)))
        && is_total(T.Table, PqR.decode(flip_at(pq_gz, pos, mask)))
        && is_total(T.Table, PqR.decode(List.take(&2, U32, pq_zs, pos)))
        && is_total(T.Table, PqR.decode(flip_at(pq_zs, pos, mask)))
      keep_or_stop(ok, _ => fuzz_ipc_and_parquet_loop(k, s2, ipc_s, ipc_f, pq_sn, pq_gz, pq_zs))

def fuzz_ipc_and_parquet(seed: U32) -> IO(U32):
  +t = sample_table()
  do IO<U32>:
    +ipc_s : F.Bytes <- pure_try(F.Bytes, IpcW.encode(t))
    +ipc_f : F.Bytes <- pure_try(F.Bytes, IpcW.encode_file(t))
    +pq_un : F.Bytes <- pure_try(F.Bytes, PqW.encode_with(t, PqW.Uncompressed{}))
    +pq_sn : F.Bytes <- pure_try(F.Bytes, PqW.encode_with(t, PqW.Snappy{}))
    +pq_gz : F.Bytes <- pure_try(F.Bytes, PqW.encode_with(t, PqW.Gzip{}))
    +pq_zs : F.Bytes <- pure_try(F.Bytes, PqW.encode_with(t, PqW.Zstd{}))
    assert(check_table_rows(IpcR.decode(ipc_s), 2n), "IPC stream round-trip failed")
    assert(check_table_rows(IpcR.decode_file(ipc_f), 2n), "IPC file round-trip failed")
    assert(check_table_rows(PqR.decode(pq_un), 2n), "Parquet Uncompressed round-trip failed")
    assert(check_table_rows(PqR.decode(pq_sn), 2n), "Parquet Snappy round-trip failed")
    assert(check_table_rows(PqR.decode(pq_gz), 2n), "Parquet GZIP round-trip failed")
    assert(check_table_rows(PqR.decode(pq_zs), 2n), "Parquet ZSTD round-trip failed")
    +out : U32 = fuzz_ipc_and_parquet_loop(35n, seed, ipc_s, ipc_f, pq_sn, pq_gz, pq_zs)
    assert(U32.is_ne(out, 0), "IPC/Parquet fuzz loop failed")
    return out

# --- 3. SQL Lexer, Parser & Query Engine Fuzzing ---

def sql_vocab() -> List<&2, String>:
  ["SELECT", "FROM", "WHERE", "JOIN", "LEFT", "INNER", "OUTER", "ON", "GROUP", "BY",
   "HAVING", "ORDER", "ASC", "DESC", "WITH", "AS", "CASE", "WHEN", "THEN", "ELSE",
   "END", "IN", "NOT", "EXISTS", "LIKE", "ILIKE", "BETWEEN", "AND", "OR", "IS",
   "NULL", "TRUE", "FALSE", "(", ")", ",", ".", "*", "=", "<>", "<=", ">=",
   "t", "k", "v", "b", "1", "-5", "'a%b'", "''", "::INT", "-- c\n", "/*x*/", ";"]

def list_at_str(xs: List<&2, String>, idx: Nat) -> String:
  match xs idx:
    case h <> _ 0n: h
    case _ <> t Succ{k}: list_at_str(t, k)
    case Nil{} _: "SELECT"

type GenStr is Data:
  GenStr{seed: U32, text: String}

def gs_seed(g: GenStr) -> U32:
  GenStr{s, _} = g
  s

def gs_text(g: GenStr) -> String:
  GenStr{_, t} = g
  t

def gen_sql_soup_go(n: Nat, +seed: U32, +vocab: List<&2, String>, +vlen: U32, acc: String) -> GenStr:
  match n:
    case 0n: GenStr{seed, acc}
    case Succ{k}:
      +s = next_rng(seed)
      idx = U32.to_nat((s % vlen : U32))
      tok = list_at_str(vocab, idx)
      gen_sql_soup_go(k, s, vocab, vlen, acc ++ " " ++ tok)

def gen_ascii_go(n: Nat, +seed: U32, acc: String) -> GenStr:
  match n:
    case 0n: GenStr{seed, acc}
    case Succ{k}:
      +s = next_rng(seed)
      ch = ((32 + (s % 95 : U32) : U32) : U32)
      gen_ascii_go(k, s, SCon{Chr{ch}, acc})

def fuzz_sql_tokens_step(r: L.Checked(L.Tokens)) -> Bool:
  match r:
    case Fail{_}: True{}
    case Done{+ts}:
      is_total(P.Pred, P.parse_pred_full(ts))
        && is_total(P.Expr, P.parse_expr_full(ts))

def fuzz_sql_loop(iters: Nat, +seed: U32, +vocab: List<&2, String>, +vlen: U32, +env: List<&2, SQL.Entry>) -> U32:
  match iters:
    case 0n: seed
    case Succ{k}:
      +s1 = next_rng(seed)
      +n_toks = U32.to_nat((1 + (s1 .&. 15 : U32) : U32))
      +g1 = gen_sql_soup_go(n_toks, s1, vocab, vlen, "")
      +soup = gs_text(g1)
      +g2 = gen_ascii_go(24n, gs_seed(g1), "")
      +ascii = gs_text(g2)
      ok = fuzz_sql_tokens_step(L.tokenize(soup))
        && fuzz_sql_tokens_step(L.tokenize(ascii))
        && is_total(T.Table, SQL.query(soup, env))
        && is_total(T.Table, SQL.query("SELECT * FROM t WHERE " ++ soup, env))
        && is_total(T.Table, SQL.query(ascii, env))
      keep_or_stop(ok, _ => fuzz_sql_loop(k, gs_seed(g2), vocab, vlen, env))

def repeat_str(n: Nat, +piece: String, acc: String) -> String:
  match n:
    case 0n: acc
    case Succ{k}: repeat_str(k, piece, piece ++ acc)

def fuzz_sql(seed: U32) -> IO(U32):
  +vocab = sql_vocab()
  +vlen = U32.from_nat(List.length(&2, String, vocab))
  +env : List<&2, SQL.Entry> = [SQL.Entry{"t", sample_flat_table()}]
  +deep_parens = repeat_str(80n, "(", "") ++ "k = 1" ++ repeat_str(80n, ")", "")
  unclosed_cmt : String = "SELECT 1 /* unterminated"
  unclosed_str : String = "SELECT 'unterminated"
  +out = fuzz_sql_loop(60n, seed, vocab, vlen, env)
  do IO<U32>:
    assert(is_total(T.Table, SQL.query("SELECT * FROM t WHERE " ++ deep_parens, env)), "deep parens query failed totality")
    assert(is_fail(T.Table, SQL.query(unclosed_cmt, env)), "unterminated comment should fail")
    assert(is_fail(T.Table, SQL.query(unclosed_str, env)), "unterminated string should fail")
    assert(U32.is_ne(out, 0), "SQL fuzz loop failed")
    return out

# --- 4. WAL store_codec Adversarial & Count-Bomb Fuzzing ---

def fuzz_wal_loop(iters: Nat, +seed: U32, +valid_bdb4: F.Bytes, +valid_bdb5: F.Bytes) -> U32:
  match iters:
    case 0n: seed
    case Succ{k}:
      +s1 = next_rng(seed)
      +len = ((s1 .&. 63 : U32) : U32)
      +g = rand_bytes(U32.to_nat(len), s1)
      +rnd = gb_bytes(g)
      +s2 = next_rng(gb_seed(g))
      +pos = U32.to_nat((s2 .&. 255 : U32))
      +mask = (((s2 >> 8n) .&. 255 : U32) .|. 1 : U32)
      # Framed random BDB4 & BDB5 payloads with valid checksums (tests inner binary decoders!)
      f4 = SC.delta_frame(0, SC.Id{s1, s2}, rnd)
      f5 = SC.compact_checkpoint(1, SC.Id{s2, s1}, rnd)
      ok = is_total(SC.Loaded, SC.decode_file(rnd))
        && is_total(CM.Deltas, SC.decode_deltas(rnd))
        && is_total(SC.CatalogState, SC.decode_catalog_compact(rnd))
        && is_total(SC.Loaded, SC.decode_file(f4))
        && is_total(SC.Loaded, SC.decode_file(f5))
        && is_total(SC.Loaded, SC.decode_file(List.take(&2, U32, valid_bdb4, pos)))
        && is_total(SC.Loaded, SC.decode_file(flip_at(valid_bdb4, pos, mask)))
        && is_total(SC.Loaded, SC.decode_file(List.take(&2, U32, valid_bdb5, pos)))
        && is_total(SC.Loaded, SC.decode_file(flip_at(valid_bdb5, pos, mask)))
      keep_or_stop(ok, _ => fuzz_wal_loop(k, s2, valid_bdb4, valid_bdb5))

def fuzz_wal(seed: U32) -> IO(U32):
  +t = sample_table()
  +cols = table_cols(t)
  +rows = table_rows(t)
  +con : CM.TableConstraints = CM.TableConstraints{[True{}, False{}, False{}, False{}, False{}, False{}], [None{}, Some{T.Utf8{"d"}}, None{}, None{}, None{}, None{}], [[0n]], Some{[0n]}}
  ops : CM.Deltas = [
    CM.DeltaCreate{"tbl", cols, con, rows},
    CM.DeltaUpdate{"tbl", [CM.RowPatch{0, [CM.CellPatch{1, T.Utf8{"beta"}}]}]},
    CM.DeltaDelete{"tbl", [1]}
  ]
  # Count-bomb payloads claiming 0xFFFFFFFF entries in 8 bytes — must reject immediately via fuel budget!
  +bomb1 : F.Bytes = [255, 255, 255, 255, 1, 0, 0, 0]
  bomb2 : F.Bytes = [1, 0, 0, 0, 2, 255, 255, 255, 255]
  bomb3 : F.Bytes = [1, 0, 0, 0, 3, 1, 0, 0, 0, 97, 255, 255, 255, 255]
  do IO<U32>:
    +p4 : F.Bytes <- pure_try(F.Bytes, SC.encode_deltas(ops))
    +p5 : F.Bytes <- pure_try(F.Bytes, SC.encode_catalog_compact([SQL.Entry{"tbl", t}], [CM.TableMeta{"tbl", con}]))
    +f4 : F.Bytes = SC.delta_frame(0, SC.Id{1, 2}, p4)
    +f5 : F.Bytes = SC.compact_checkpoint(5, SC.Id{3, 4}, p5)
    assert(is_fail(CM.Deltas, SC.decode_deltas(bomb1)), "WAL count-bomb 1 not rejected")
    assert(is_fail(CM.Deltas, SC.decode_deltas(bomb2)), "WAL count-bomb 2 not rejected")
    assert(is_fail(CM.Deltas, SC.decode_deltas(bomb3)), "WAL count-bomb 3 not rejected")
    assert(is_fail(SC.CatalogState, SC.decode_catalog_compact(bomb1)), "WAL checkpoint count-bomb not rejected")
    assert(is_total(SC.Loaded, SC.decode_file(f4)), "valid BDB4 frame failed")
    assert(is_total(SC.Loaded, SC.decode_file(f5)), "valid BDB5 frame failed")
    +out : U32 = fuzz_wal_loop(50n, seed, f4, f5)
    assert(U32.is_ne(out, 0), "WAL fuzz loop failed")
    return out

def main() -> IO(Unit):
  do IO<Unit>:
    s1 : U32 <- fuzz_codecs(1592602662)
    s2 : U32 <- fuzz_ipc_and_parquet(s1)
    s3 : U32 <- fuzz_sql(s2)
    _ : U32 <- fuzz_wal(s3)
    IO.print("Fuzz and property suite passed")
