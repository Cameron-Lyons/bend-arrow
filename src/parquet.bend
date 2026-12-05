import Base
import ./db.bend as DB
import ./arrow.bend as Arrow
import ./arrow_layout.bend as L
import ./table.bend as T
import ./file_bytes.bend as F
import ./parquet_wire.bend as W
import ./parquet_dremel.bend as D
import ./parquet_write.bend as Writer
import ./parquet_read.bend as Reader

type Codec is Data:
  Uncompressed{}
  Snappy{}
  Gzip{}
  Zstd{}

def to_writer_codec(c: Codec) -> Writer.Codec:
  match c:
    case Uncompressed{}: Writer.Uncompressed{}
    case Snappy{}: Writer.Snappy{}
    case Gzip{}: Writer.Gzip{}
    case Zstd{}: Writer.Zstd{}

# Double single quotes inside a SQL string literal. Backslashes and UTF-8
# characters retain their ordinary meaning in a standard SQL string literal.
def path_literal_go(path: String, acc: String) -> String:
  match path:
    case SNil{}: String.reverse(SCon{Chr{39}, acc})
    case SCon{Chr{39}, t}: path_literal_go(t, SCon{Chr{39}, SCon{Chr{39}, acc}})
    case SCon{c, t}: path_literal_go(t, SCon{c, acc})

def path_literal(path: String) -> String:
  path_literal_go(path, SCon{Chr{39}, SNil{}})

# A table expression for use after FROM.
def scan(path: String) -> String:
  "read_parquet(" ++ path_literal(path) ++ ")"

def select_sql(path: String) -> String:
  "SELECT * FROM " ++ scan(path)

def decode_table(r: F.Outcome(F.Bytes)) -> F.Outcome(T.Table):
  match r:
    case Fail{err}: Fail{err}
    case Done{bs}: Reader.decode(bs)

def read_table(path: String) -> IO(F.Outcome(T.Table)):
  do IO<F.Outcome(T.Table)>:
    bytes : F.Outcome(F.Bytes) <- F.read(path)
    return decode_table(bytes)

def write_bytes_with(table: T.Table, codec: Codec) -> F.Outcome(F.Bytes):
  Writer.encode_with(table, to_writer_codec(codec))

def write_table_with(table: T.Table, path: String, codec: Codec) -> IO(F.Outcome(Unit)):
  F.create(path, write_bytes_with(table, codec))

def write_table(table: T.Table, path: String) -> IO(F.Outcome(Unit)):
  write_table_with(table, path, Uncompressed{})

def read(db: DB.Connection, path: String) -> IO(F.Outcome(T.Table)):
  DB.query(db, select_sql(path))

def read_arrow(db: DB.Connection, path: String) -> IO(F.Outcome(Arrow.Stream)):
  Arrow.query(db, select_sql(path))

def write_result(result: F.Outcome(T.Table), path: String) -> IO(F.Outcome(Unit)):
  match result:
    case Fail{err}: IO.pure(F.Outcome(Unit), Fail{err})
    case Done{table}: write_table(table, path)

def write(db: DB.Connection, query: String, path: String) -> IO(F.Outcome(Unit)):
  do IO<F.Outcome(Unit)>:
    result : F.Outcome(T.Table) <- DB.query(db, query)
    write_result(result, path)

# ============================================================================
# STREAMING PARQUET WRITER (ONE ROW GROUP AT A TIME)
# ============================================================================

type FileWriter is Type:
  FileWriter{
    file: File,
    schema: Writer.CompiledSchema,
    codec: Writer.Codec,
    offset: U32,
    total_rows: U32,
    groups_rev: List<&2, F.Bytes>
  }

def open_writer_written(pair: File & F.Outcome(Unit), schema: Writer.CompiledSchema, codec: Writer.Codec) -> IO(F.Outcome(FileWriter)):
  (file, res) = pair
  match res:
    case Fail{err}:
      do IO<F.Outcome(FileWriter)>:
        File.close(file)
        return Fail{err}
    case Done{_}: IO.pure(F.Outcome(FileWriter), Done{FileWriter{file, schema, codec, 4, 0, Nil{}}})

def open_writer_opened(opened: F.Outcome(File), schema: Writer.CompiledSchema, codec: Writer.Codec) -> IO(F.Outcome(FileWriter)):
  match opened:
    case Fail{err}: IO.pure(F.Outcome(FileWriter), Fail{err})
    case Done{file}:
      do IO<F.Outcome(FileWriter)>:
        pair : File & F.Outcome(Unit) <- File.write_bytes(file, Writer.magic())
        open_writer_written(pair, schema, codec)

def open_writer_compiled(res: F.Outcome(Writer.CompiledSchema), path: String, codec: Writer.Codec) -> IO(F.Outcome(FileWriter)):
  match res:
    case Fail{err}: IO.pure(F.Outcome(FileWriter), Fail{err})
    case Done{schema}:
      do IO<F.Outcome(FileWriter)>:
        opened : F.Outcome(File) <- File.open(path, "x")
        open_writer_opened(opened, schema, codec)

def open_writer(schema: List<&2, T.Column>, path: String, codec: Codec) -> IO(F.Outcome(FileWriter)):
  open_writer_compiled(Writer.compile_schema(schema), path, to_writer_codec(codec))

def cols_match(a: List<&2, T.Column>, b: List<&2, T.Column>) -> Bool:
  match a b:
    case Nil{} Nil{}: True{}
    case T.Column{n1, t1} <> r1 T.Column{n2, t2} <> r2:
      String.eq(n1, n2) && String.eq(t1, t2) && cols_match(r1, r2)
    case _ _: False{}

def schema_cols(cs: Writer.CompiledSchema) -> List<&2, T.Column>:
  Writer.CompiledSchema{cols, _, _, _, _} = cs
  cols

def write_rg_written(pair: File & F.Outcome(Unit), schema: Writer.CompiledSchema, codec: Writer.Codec, next_off: U32, next_rows: U32, groups_rev: List<&2, F.Bytes>) -> IO(F.Outcome(FileWriter)):
  (file, res) = pair
  match res:
    case Fail{err}:
      do IO<F.Outcome(FileWriter)>:
        File.close(file)
        return Fail{err}
    case Done{_}: IO.pure(F.Outcome(FileWriter), Done{FileWriter{file, schema, codec, next_off, next_rows, groups_rev}})

def write_rg_encoded(res: F.Outcome(Writer.RowGroupEncoded), file: File, schema: Writer.CompiledSchema, codec: Writer.Codec, next_rows: U32, groups_rev: List<&2, F.Bytes>) -> IO(F.Outcome(FileWriter)):
  match res:
    case Fail{err}:
      do IO<F.Outcome(FileWriter)>:
        File.close(file)
        return Fail{err}
    case Done{Writer.RowGroupEncoded{pages, gmeta, next_off}}:
      do IO<F.Outcome(FileWriter)>:
        pair : File & F.Outcome(Unit) <- File.write_bytes(file, pages)
        write_rg_written(pair, schema, codec, next_off, next_rows, gmeta <> groups_rev)

def write_rg_bounded(ok: Bool, file: File, +schema: Writer.CompiledSchema, +codec: Writer.Codec, offset: U32, total_rows: U32, nrows: U32, groups_rev: List<&2, F.Bytes>, non_empty: T.Rows) -> IO(F.Outcome(FileWriter)):
  match ok:
    case False{}:
      do IO<F.Outcome(FileWriter)>:
        File.close(file)
        return Fail{(T.err_overflow(), "Parquet row count exceeds 2 GiB limit")}
    case True{}:
      write_rg_encoded(Writer.encode_row_group(schema, non_empty, offset, codec), file, schema, codec, (total_rows + nrows : U32), groups_rev)

def write_rg_nonempty(file: File, +schema: Writer.CompiledSchema, +codec: Writer.Codec, offset: U32, +total_rows: U32, groups_rev: List<&2, F.Bytes>, +rows: T.Rows) -> IO(F.Outcome(FileWriter)):
  match rows:
    case Nil{}: IO.pure(F.Outcome(FileWriter), Done{FileWriter{file, schema, codec, offset, total_rows, groups_rev}})
    case +non_empty:
      +nrows = L.length(List<&2, T.Cell>, non_empty)
      write_rg_bounded(U32.is_le(nrows, (2147483647 - total_rows : U32)), file, schema, codec, offset, total_rows, nrows, groups_rev, non_empty)

def write_rg_checked(same: Bool, file: File, schema: Writer.CompiledSchema, codec: Writer.Codec, offset: U32, total_rows: U32, groups_rev: List<&2, F.Bytes>, rows: T.Rows) -> IO(F.Outcome(FileWriter)):
  match same:
    case False{}:
      do IO<F.Outcome(FileWriter)>:
        File.close(file)
        return Fail{(T.err_inval(), "Parquet: row group schema differs from writer schema")}
    case True{}: write_rg_nonempty(file, schema, codec, offset, total_rows, groups_rev, rows)

def write_row_group(writer: FileWriter, batch: T.Table) -> IO(F.Outcome(FileWriter)):
  FileWriter{file, +schema, codec, offset, total_rows, groups_rev} = writer
  T.Table{bcols, rows} = batch
  write_rg_checked(cols_match(schema_cols(schema), bcols), file, schema, codec, offset, total_rows, groups_rev, rows)

def finish_writer_tail(file: File, tail: F.Outcome(F.Bytes)) -> IO(F.Outcome(Unit)):
  match tail:
    case Fail{err}:
      do IO<F.Outcome(Unit)>:
        File.close(file)
        return Fail{err}
    case Done{bytes}:
      do IO<F.Outcome(Unit)>:
        pair : File & F.Outcome(Unit) <- File.write_bytes(file, bytes)
        F.closed(Unit, pair)

def finish_writer(writer: FileWriter) -> IO(F.Outcome(Unit)):
  FileWriter{file, schema, _, offset, total_rows, groups_rev} = writer
  finish_writer_tail(file, Writer.encode_footer_bytes(schema, total_rows, List.reverse(&2, F.Bytes, groups_rev), offset))

# ============================================================================
# RANDOM-ACCESS PARQUET READER (READ ONE ROW GROUP AT A TIME VIA File.read_at)
# ============================================================================

type FileReader is Type:
  FileReader{file: File, body_size: U32, meta: Reader.FileMetadata}

def close_reader(reader: FileReader) -> IO(Unit):
  FileReader{file, _, _} = reader
  File.close(file)

def row_group_count(reader: FileReader) -> FileReader & U32:
  FileReader{file, body_size, Reader.FileMetadata{nodes, cols, total_rows, +rgs}} = reader
  (FileReader{file, body_size, Reader.FileMetadata{nodes, cols, total_rows, rgs}}, L.length(Reader.RowGroupMeta, rgs))

def reader_schema(reader: FileReader) -> FileReader & List<&2, T.Column>:
  FileReader{file, body_size, Reader.FileMetadata{nodes, +cols, total_rows, rgs}} = reader
  (FileReader{file, body_size, Reader.FileMetadata{nodes, cols, total_rows, rgs}}, cols)

def check_exact(res: F.Outcome(F.Bytes), expected: U32) -> F.Outcome(F.Bytes):
  match res:
    case Fail{err}: Fail{err}
    case Done{+bs}:
      Bool.pick(F.Outcome(F.Bytes), U32.is_eq(L.length(U32, bs), expected), Done{bs},
        Fail{(T.err_inval(), "Parquet: truncated file read")})

def is_par1(bs: F.Bytes) -> Bool:
  match bs:
    case 80 <> 65 <> 82 <> 49 <> Nil{}: True{}
    case _: False{}

def open_reader_meta_parsed(file: File, body_size: U32, r: F.Outcome(Reader.FileMetadata)) -> IO(F.Outcome(FileReader)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{fm}: IO.pure(F.Outcome(FileReader), Done{FileReader{file, body_size, fm}})

def open_reader_foot_checked(file: File, body_size: U32, foot_len: U32, r: F.Outcome(F.Bytes)) -> IO(F.Outcome(FileReader)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{bs}: open_reader_meta_parsed(file, body_size, Reader.parse_metadata(bs, foot_len))

def open_reader_foot_read(pair: File & F.Outcome(F.Bytes), body_size: U32, +foot_len: U32) -> IO(F.Outcome(FileReader)):
  (file, res) = pair
  open_reader_foot_checked(file, body_size, foot_len, check_exact(res, foot_len))

def open_reader_trailer_bounded(ok: Bool, file: File, size: U32, +foot_len: U32) -> IO(F.Outcome(FileReader)):
  match ok:
    case False{}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{(T.err_inval(), "Parquet: footer length outside the file")}
    case True{}:
      +foot_off = (size - 8 - foot_len : U32)
      body_size = (foot_off - 4 : U32)
      do IO<F.Outcome(FileReader)>:
        pair : File & F.Outcome(F.Bytes) <- File.read_at(file, foot_off, foot_len)
        open_reader_foot_read(pair, body_size, foot_len)

def open_reader_trailer_parsed(file: File, r: F.Outcome(U32), +size: U32) -> IO(F.Outcome(FileReader)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{+foot_len}: open_reader_trailer_bounded(U32.is_le(foot_len, (size - 12 : U32)), file, size, foot_len)

def open_reader_trailer_checked(file: File, r: F.Outcome(F.Bytes), size: U32) -> IO(F.Outcome(FileReader)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{bs}: open_reader_trailer_parsed(file, Reader.trailer(bs), size)

def open_reader_trailer_read(pair: File & F.Outcome(F.Bytes), size: U32) -> IO(F.Outcome(FileReader)):
  (file, res) = pair
  open_reader_trailer_checked(file, check_exact(res, 8), size)

def open_reader_magic_ok(ok: Bool, file: File, +size: U32) -> IO(F.Outcome(FileReader)):
  match ok:
    case False{}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{(T.err_inval(), "Parquet: missing PAR1 header")}
    case True{}:
      do IO<F.Outcome(FileReader)>:
        pair : File & F.Outcome(F.Bytes) <- File.read_at(file, (size - 8 : U32), 8)
        open_reader_trailer_read(pair, size)

def open_reader_head_checked(file: File, r: F.Outcome(F.Bytes), size: U32) -> IO(F.Outcome(FileReader)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{bs}: open_reader_magic_ok(is_par1(bs), file, size)

def open_reader_head_read(pair: File & F.Outcome(F.Bytes), size: U32) -> IO(F.Outcome(FileReader)):
  (file, res) = pair
  open_reader_head_checked(file, check_exact(res, 4), size)

def open_reader_size_checked(ok_max: Bool, ok_min: Bool, file: File, size: U32) -> IO(F.Outcome(FileReader)):
  match ok_max ok_min:
    case False{} _:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{(T.err_overflow(), "file exceeds the supported 2 GiB read size")}
    case True{} False{}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{(T.err_inval(), "Parquet: file is too short")}
    case True{} True{}:
      do IO<F.Outcome(FileReader)>:
        pair : File & F.Outcome(F.Bytes) <- File.read_at(file, 0, 4)
        open_reader_head_read(pair, size)

def open_reader_sized(pair: File & F.Outcome(U32)) -> IO(F.Outcome(FileReader)):
  (file, res) = pair
  match res:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{+size}: open_reader_size_checked(U32.is_le(size, 2147483647), U32.is_ge(size, 12), file, size)

def open_reader_opened(opened: F.Outcome(File)) -> IO(F.Outcome(FileReader)):
  match opened:
    case Fail{err}: IO.pure(F.Outcome(FileReader), Fail{err})
    case Done{file}:
      do IO<F.Outcome(FileReader)>:
        pair : File & F.Outcome(U32) <- File.size(file)
        open_reader_sized(pair)

def open_reader(path: String) -> IO(F.Outcome(FileReader)):
  IO.bind(F.Outcome(File), F.Outcome(FileReader), File.open(path, "r"), open_reader_opened)

# Read ONLY the column chunks of row group `idx` via File.read_at.
def find_rg(rgs: List<&2, Reader.RowGroupMeta>, idx: U32) -> Maybe<&2, Reader.RowGroupMeta>:
  match rgs idx:
    case Nil{} _: None{}
    case rg <> _ 0: Some{rg}
    case _ <> rest k: find_rg(rest, (k - 1 : U32))

type ChunkStep is Type:
  ChunkStepOk{file: File, stream: D.ItemStream}
  ChunkStepErr{err: U32 & String}

def chunk_decoded(file: File, r: F.Outcome(D.ItemStream)) -> IO(ChunkStep):
  match r:
    case Fail{err}:
      do IO<ChunkStep>:
        File.close(file)
        return ChunkStepErr{err}
    case Done{s}: IO.pure(ChunkStep, ChunkStepOk{file, s})

def chunk_read_checked(file: File, r: F.Outcome(F.Bytes), cm: Reader.ChunkMeta) -> IO(ChunkStep):
  match r:
    case Fail{err}:
      do IO<ChunkStep>:
        File.close(file)
        return ChunkStepErr{err}
    case Done{raw}: chunk_decoded(file, Reader.decode_chunk_raw(cm, raw))

def chunk_read_pair(pair: File & F.Outcome(F.Bytes), expected: U32, cm: Reader.ChunkMeta) -> IO(ChunkStep):
  (file, res) = pair
  chunk_read_checked(file, check_exact(res, expected), cm)

def read_chunk_bounded(ok: Bool, file: File, +cm: Reader.ChunkMeta, off: U32, +size: U32) -> IO(ChunkStep):
  match ok:
    case False{}:
      do IO<ChunkStep>:
        File.close(file)
        return ChunkStepErr{(T.err_inval(), "Parquet: chunk outside the data section")}
    case True{}:
      do IO<ChunkStep>:
        pair : File & F.Outcome(F.Bytes) <- File.read_at(file, off, size)
        chunk_read_pair(pair, size, cm)

def read_one_chunk(file: File, +body_size: U32, +cm: Reader.ChunkMeta) -> IO(ChunkStep):
  Reader.ChunkMeta{_, _, _, _, +start, _, +size} = cm
  +rel_off = (U32.max(start, 4) - 4 : U32)
  +in_bounds = U32.is_le(rel_off, body_size) && U32.is_le(size, (body_size - rel_off : U32))
  read_chunk_bounded(in_bounds, file, cm, (rel_off + 4 : U32), size)

type ChunksStep is Type:
  ChunksOk{file: File, acc: D.ItemStreams}
  ChunksErr{err: U32 & String}

def push_chunk_step(step: ChunkStep, acc: D.ItemStreams) -> ChunksStep:
  match step:
    case ChunkStepErr{err}: ChunksErr{err}
    case ChunkStepOk{file, s}: ChunksOk{file, s <> acc}

def read_chunks_go(chunks: List<&2, Reader.ChunkMeta>, +body_size: U32, st: ChunksStep) -> IO(ChunksStep):
  match chunks st:
    case _ ChunksErr{err}: IO.pure(ChunksStep, ChunksErr{err})
    case Nil{} ChunksOk{file, acc}: IO.pure(ChunksStep, ChunksOk{file, List.reverse(&2, D.ItemStream, acc)})
    case cm <> rest ChunksOk{file, acc}:
      do IO<ChunksStep>:
        one : ChunkStep <- read_one_chunk(file, body_size, cm)
        read_chunks_go(rest, body_size, push_chunk_step(one, acc))

def rg_finish_rows(file: File, body_size: U32, fm: Reader.FileMetadata, cols: List<&2, T.Column>, r: F.Outcome(T.Rows)) -> IO(F.Outcome(FileReader & T.Table)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(FileReader & T.Table)>:
        File.close(file)
        return Fail{err}
    case Done{rows}:
      IO.pure(F.Outcome(FileReader & T.Table), Done{(FileReader{file, body_size, fm}, T.Table{cols, rows})})

def rg_finish_streams(st: ChunksStep, body_size: U32, fm: Reader.FileMetadata, nodes: List<&2, D.SchemaNode>, cols: List<&2, T.Column>, nrows: U32) -> IO(F.Outcome(FileReader & T.Table)):
  match st:
    case ChunksErr{err}: IO.pure(F.Outcome(FileReader & T.Table), Fail{err})
    case ChunksOk{file, streams}:
      rg_finish_rows(file, body_size, fm, cols, Reader.reassemble_nodes(nodes, nrows, streams))

def read_rg_found(found: Maybe<&2, Reader.RowGroupMeta>, file: File, +body_size: U32, fm: Reader.FileMetadata, nodes: List<&2, D.SchemaNode>, cols: List<&2, T.Column>) -> IO(F.Outcome(FileReader & T.Table)):
  match found:
    case None{}:
      do IO<F.Outcome(FileReader & T.Table)>:
        File.close(file)
        return Fail{(T.err_inval(), "Parquet: row group index out of bounds")}
    case Some{Reader.RowGroupMeta{nrows, chunks}}:
      do IO<F.Outcome(FileReader & T.Table)>:
        st : ChunksStep <- read_chunks_go(chunks, body_size, ChunksOk{file, Nil{}})
        rg_finish_streams(st, body_size, fm, nodes, cols, nrows)

def read_row_group(reader: FileReader, idx: U32) -> IO(F.Outcome(FileReader & T.Table)):
  FileReader{file, body_size, Reader.FileMetadata{+nodes, +cols, total_rows, +rgs}} = reader
  +fm : Reader.FileMetadata = Reader.FileMetadata{nodes, cols, total_rows, rgs}
  read_rg_found(find_rg(rgs, idx), file, body_size, fm, nodes, cols)
