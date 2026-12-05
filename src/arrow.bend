import Base
import ./table.bend as T
import ./arrow_layout.bend as L
import ./db.bend as DB
import ./file_bytes.bend as F
import ./ipc_write.bend as Writer
import ./ipc_read.bend as Reader
import ./ipc_dictionary.bend as D

# The affine value owns its materialized result independently of a connection.
type Stream is Type:
  Stream{table: T.Table}

def wrap(r: F.Outcome(T.Table)) -> F.Outcome(Stream):
  match r:
    case Fail{err}: Fail{err}
    case Done{table}: Done{Stream{table}}

def query(db: DB.Connection, sql: String) -> IO(F.Outcome(Stream)):
  do IO<F.Outcome(Stream)>:
    result : F.Outcome(T.Table) <- DB.query(db, sql)
    return wrap(result)

def into_table(db: DB.Connection, name: String, stream: Stream) -> IO(F.Outcome(Unit)):
  Stream{table} = stream
  DB.register(db, name, table)

type Step is Type:
  End{}
  Next{batch: T.Table, rest: Stream}

def partition(cols: List<&2, T.Column>, part: T.RowBatch) -> Step:
  T.RowBatch{rows, tail} = part
  +schema = cols
  Next{T.Table{schema, rows}, Stream{T.Table{schema, tail}}}

def next(stream: Stream) -> Step:
  match stream:
    case Stream{T.Table{_, Nil{}}}: End{}
    case Stream{T.Table{cols, rows}}: partition(cols, T.take_rows(rows, T.batch_size(), Nil{}))

def close(stream: Stream) -> IO(F.Outcome(Unit)):
  IO.pure(F.Outcome(Unit), Done{Unit{}})

def from_table(table: T.Table) -> Stream:
  Stream{table}

def to_table(stream: Stream) -> T.Table:
  Stream{table} = stream
  table

def schema(stream: Stream) -> Stream & List<&2, T.Column>:
  Stream{T.Table{+cols, rows}} = stream
  (Stream{T.Table{cols, rows}}, cols)

def decode_table(r: F.Outcome(F.Bytes)) -> F.Outcome(T.Table):
  match r:
    case Fail{err}: Fail{err}
    case Done{bs}: Reader.decode(bs)

def read_table(path: String) -> IO(F.Outcome(T.Table)):
  do IO<F.Outcome(T.Table)>:
    bytes : F.Outcome(F.Bytes) <- F.read(path)
    return decode_table(bytes)

def write_table(table: T.Table, path: String) -> IO(F.Outcome(Unit)):
  F.create(path, Writer.encode(table))

def write(stream: Stream, path: String) -> IO(F.Outcome(Unit)):
  write_table(to_table(stream), path)

def read(path: String) -> IO(F.Outcome(Stream)):
  do IO<F.Outcome(Stream)>:
    table : F.Outcome(T.Table) <- read_table(path)
    return wrap(table)

# Arrow IPC random-access File format (.arrow / .feather).
def decode_file_table(r: F.Outcome(F.Bytes)) -> F.Outcome(T.Table):
  match r:
    case Fail{err}: Fail{err}
    case Done{bs}: Reader.decode_file(bs)

def read_file_table(path: String) -> IO(F.Outcome(T.Table)):
  do IO<F.Outcome(T.Table)>:
    bytes : F.Outcome(F.Bytes) <- F.read(path)
    return decode_file_table(bytes)

def write_file_table(table: T.Table, path: String) -> IO(F.Outcome(Unit)):
  F.create(path, Writer.encode_file(table))

def read_file(path: String) -> IO(F.Outcome(Stream)):
  do IO<F.Outcome(Stream)>:
    table : F.Outcome(T.Table) <- read_file_table(path)
    return wrap(table)

def write_file(stream: Stream, path: String) -> IO(F.Outcome(Unit)):
  write_file_table(to_table(stream), path)

# Incremental streaming writer supporting both IPC Stream and IPC File formats.
type Format is Data:
  StreamFormat{}
  FileFormat{}

type FileWriter is Type:
  FileWriter{file: File, cols: List<&2, T.Column>, format: Format, offset: U32, blocks_rev: List<&2, Writer.Block>}

def format_prefix(fmt: Format) -> F.Bytes:
  match fmt:
    case StreamFormat{}: Nil{}
    case FileFormat{}: Writer.file_magic_header()

def format_prefix_len(fmt: Format) -> U32:
  match fmt:
    case StreamFormat{}: 0
    case FileFormat{}: 8

def open_writer_written(pair: File & F.Outcome(Unit), cols: List<&2, T.Column>, fmt: Format, off: U32) -> IO(F.Outcome(FileWriter)):
  (file, res) = pair
  match res:
    case Fail{err}:
      do IO<F.Outcome(FileWriter)>:
        File.close(file)
        return Fail{err}
    case Done{_}: IO.pure(F.Outcome(FileWriter), Done{FileWriter{file, cols, fmt, off, Nil{}}})

def open_writer_opened(opened: F.Outcome(File), bytes: F.Bytes, cols: List<&2, T.Column>, fmt: Format, off: U32) -> IO(F.Outcome(FileWriter)):
  match opened:
    case Fail{err}: IO.pure(F.Outcome(FileWriter), Fail{err})
    case Done{file}:
      do IO<F.Outcome(FileWriter)>:
        pair : File & F.Outcome(Unit) <- File.write_bytes(file, bytes)
        open_writer_written(pair, cols, fmt, off)

def open_writer_encoded(encoded: F.Outcome(Writer.Sized), cols: List<&2, T.Column>, path: String, +fmt: Format) -> IO(F.Outcome(FileWriter)):
  match encoded:
    case Fail{err}: IO.pure(F.Outcome(FileWriter), Fail{err})
    case Done{Writer.Sized{hdr_bytes, hdr_len}}:
      +init_off = (format_prefix_len(fmt) + hdr_len : U32)
      init_bytes = Writer.chunks([format_prefix(fmt), hdr_bytes])
      do IO<F.Outcome(FileWriter)>:
        opened : F.Outcome(File) <- File.open(path, "x")
        open_writer_opened(opened, init_bytes, cols, fmt, init_off)

def open_writer_with(+cols: List<&2, T.Column>, path: String, fmt: Format) -> IO(F.Outcome(FileWriter)):
  open_writer_encoded(Writer.encode_schema_frame(cols), cols, path, fmt)

def open_writer(cols: List<&2, T.Column>, path: String) -> IO(F.Outcome(FileWriter)):
  open_writer_with(cols, path, StreamFormat{})

def open_file_writer(cols: List<&2, T.Column>, path: String) -> IO(F.Outcome(FileWriter)):
  open_writer_with(cols, path, FileFormat{})

def cols_match(a: List<&2, T.Column>, b: List<&2, T.Column>) -> Bool:
  match a b:
    case Nil{} Nil{}: True{}
    case T.Column{n1, t1} <> r1 T.Column{n2, t2} <> r2:
      String.eq(n1, n2) && String.eq(t1, t2) && cols_match(r1, r2)
    case _ _: False{}

def push_block(fmt: Format, blk: Writer.Block, blocks_rev: List<&2, Writer.Block>) -> List<&2, Writer.Block>:
  match fmt:
    case StreamFormat{}: blocks_rev
    case FileFormat{}: blk <> blocks_rev

def write_batch_written(pair: File & F.Outcome(Unit), cols: List<&2, T.Column>, fmt: Format, next_off: U32, blocks: List<&2, Writer.Block>) -> IO(F.Outcome(FileWriter)):
  (file, res) = pair
  match res:
    case Fail{err}:
      do IO<F.Outcome(FileWriter)>:
        File.close(file)
        return Fail{err}
    case Done{_}: IO.pure(F.Outcome(FileWriter), Done{FileWriter{file, cols, fmt, next_off, blocks}})

def write_batch_bounded(ok: Bool, file: File, cols: List<&2, T.Column>, +fmt: Format, +off: U32, blocks_rev: List<&2, Writer.Block>, +part: Writer.Framed) -> IO(F.Outcome(FileWriter)):
  match ok:
    case False{}:
      do IO<F.Outcome(FileWriter)>:
        File.close(file)
        return Fail{(T.err_overflow(), "Arrow IPC writer supports streams smaller than 2 GiB")}
    case True{}:
      +total = Writer.framed_total(part)
      blk : Writer.Block = Writer.Block{off, Writer.framed_meta(part), Writer.framed_body(part)}
      do IO<F.Outcome(FileWriter)>:
        pair : File & F.Outcome(Unit) <- File.write_bytes(file, Writer.framed_bytes(part))
        write_batch_written(pair, cols, fmt, (off + total : U32), push_block(fmt, blk, blocks_rev))

def write_batch_encoded(res: F.Outcome(Writer.Framed), file: File, cols: List<&2, T.Column>, fmt: Format, +off: U32, blocks_rev: List<&2, Writer.Block>) -> IO(F.Outcome(FileWriter)):
  match res:
    case Fail{err}:
      do IO<F.Outcome(FileWriter)>:
        File.close(file)
        return Fail{err}
    case Done{+part}:
      write_batch_bounded(U32.is_le(Writer.framed_total(part), (2147483639 - off : U32)), file, cols, fmt, off, blocks_rev, part)

def write_batch_checked(same: Bool, file: File, +cols: List<&2, T.Column>, fmt: Format, off: U32, blocks_rev: List<&2, Writer.Block>, rows: T.Rows) -> IO(F.Outcome(FileWriter)):
  match same:
    case False{}:
      do IO<F.Outcome(FileWriter)>:
        File.close(file)
        return Fail{(T.err_inval(), "Arrow IPC: batch schema differs from writer schema")}
    case True{}: write_batch_encoded(Writer.encode_batch_frame(cols, rows), file, cols, fmt, off, blocks_rev)

def write_batch(writer: FileWriter, batch: T.Table) -> IO(F.Outcome(FileWriter)):
  FileWriter{file, +cols, fmt, off, blocks_rev} = writer
  T.Table{bcols, rows} = batch
  write_batch_checked(cols_match(cols, bcols), file, cols, fmt, off, blocks_rev, rows)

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

def finish_file_tail(cols: List<&2, T.Column>, blocks_rev: List<&2, Writer.Block>, +off: U32) -> F.Outcome(F.Bytes):
  do Result<&1, &1, U32 & String, F.Bytes>:
    +foot : F.Bytes <- Writer.encode_file_footer(cols, List.reverse(&2, Writer.Block, blocks_rev))
    +need : U32 = (8 + L.length(U32, foot) : U32)
    Writer.within_limit(U32.is_le(need, (2147483647 - off : U32)))
    return Writer.chunks([Writer.eos_marker(), foot])

def finish_writer(writer: FileWriter) -> IO(F.Outcome(Unit)):
  FileWriter{file, cols, fmt, off, blocks_rev} = writer
  match fmt:
    case StreamFormat{}: finish_writer_tail(file, Done{Writer.eos_marker()})
    case FileFormat{}: finish_writer_tail(file, finish_file_tail(cols, blocks_rev, off))

# Incremental streaming reader supporting both IPC Stream and IPC File formats.
type ReadCursor is Data:
  StreamCursor{pos: U32, size: U32}
  FileCursor{blocks: List<&2, Reader.Block>}

type FileReader is Type:
  FileReader{file: File, fields: Reader.Fields, reg: D.Registry, cursor: ReadCursor}

type ReadBatch is Type:
  BatchEnd{}
  BatchNext{batch: T.Table, reader: FileReader}

def close_reader(reader: FileReader) -> IO(Unit):
  FileReader{file, _, _, _} = reader
  File.close(file)

def reader_schema(reader: FileReader) -> FileReader & List<&2, T.Column>:
  FileReader{file, +fields, reg, cursor} = reader
  (FileReader{file, fields, reg, cursor}, Reader.columns(fields))

def is_arrow_file_magic(bs: F.Bytes) -> Bool:
  match bs:
    case 65 <> 82 <> 82 <> 79 <> 87 <> 49 <> 0 <> 0 <> Nil{}: True{}
    case _: False{}

def parse_footer_trailer(bs: F.Bytes) -> F.Outcome(U32):
  match bs:
    case a <> b <> c <> d <> 65 <> 82 <> 82 <> 79 <> 87 <> 49 <> Nil{}:
      Done{L.le32_word(a, b, c, d)}
    case _: Fail{(T.err_inval(), "Arrow IPC: invalid Arrow file trailer")}

def check_read_exact(res: F.Outcome(F.Bytes), expected: U32) -> F.Outcome(F.Bytes):
  match res:
    case Fail{err}: Fail{err}
    case Done{+bs}:
      Bool.pick(F.Outcome(F.Bytes), U32.is_eq(L.length(U32, bs), expected), Done{bs},
        Fail{(T.err_inval(), "Arrow IPC: truncated file read")})

type DictStep is Type:
  DictStepOk{file: File, reg: D.Registry}
  DictStepErr{err: U32 & String}

def dict_apply_res(file: File, r: F.Outcome(D.Registry)) -> IO(DictStep):
  match r:
    case Fail{err}:
      do IO<DictStep>:
        File.close(file)
        return DictStepErr{err}
    case Done{reg}: IO.pure(DictStep, DictStepOk{file, reg})

def dict_read_checked(file: File, r: F.Outcome(F.Bytes), reg: D.Registry) -> IO(DictStep):
  match r:
    case Fail{err}:
      do IO<DictStep>:
        File.close(file)
        return DictStepErr{err}
    case Done{bs}: dict_apply_res(file, Reader.apply_dict_bytes(bs, reg))

def dict_step_pair(pair: File & F.Outcome(F.Bytes), total: U32, reg: D.Registry) -> IO(DictStep):
  (f2, res) = pair
  dict_read_checked(f2, check_read_exact(res, total), reg)

def dict_step_one(file: File, blk: Reader.Block, reg: D.Registry) -> IO(DictStep):
  Reader.Block{off, +mlen, +blen} = blk
  +total = (mlen + blen : U32)
  do IO<DictStep>:
    pair : File & F.Outcome(F.Bytes) <- File.read_at(file, off, total)
    dict_step_pair(pair, total, reg)

def load_file_dicts_go(dicts: List<&2, Reader.Block>, step: DictStep, fields: Reader.Fields, batches: List<&2, Reader.Block>) -> IO(F.Outcome(FileReader)):
  match dicts step:
    case _ DictStepErr{err}: IO.pure(F.Outcome(FileReader), Fail{err})
    case Nil{} DictStepOk{file, reg}: IO.pure(F.Outcome(FileReader), Done{FileReader{file, fields, reg, FileCursor{batches}}})
    case blk <> rest DictStepOk{file, reg}:
      do IO<F.Outcome(FileReader)>:
        next : DictStep <- dict_step_one(file, blk, reg)
        load_file_dicts_go(rest, next, fields, batches)

def open_file_reader_decls(file: File, r: F.Outcome(D.Registry), fields: Reader.Fields, dicts: List<&2, Reader.Block>, batches: List<&2, Reader.Block>) -> IO(F.Outcome(FileReader)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{reg}: load_file_dicts_go(dicts, DictStepOk{file, reg}, fields, batches)

def open_file_reader_footer_parsed(file: File, r: F.Outcome(Reader.FileFooter)) -> IO(F.Outcome(FileReader)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{Reader.FileFooter{+fields, dicts, batches}}:
      open_file_reader_decls(file, Reader.declarations(fields, MTip{}), fields, dicts, batches)

def open_file_reader_footer_checked(file: File, r: F.Outcome(F.Bytes)) -> IO(F.Outcome(FileReader)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{bs}: open_file_reader_footer_parsed(file, Reader.parse_file_footer(bs))

def open_file_reader_footer_bytes(pair: File & F.Outcome(F.Bytes), foot_len: U32) -> IO(F.Outcome(FileReader)):
  (file, res) = pair
  open_file_reader_footer_checked(file, check_read_exact(res, foot_len))

def open_file_reader_trailer_checked(ok: Bool, file: File, size: U32, +foot_len: U32) -> IO(F.Outcome(FileReader)):
  match ok:
    case False{}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{(T.err_inval(), "Arrow IPC: invalid Arrow file footer length")}
    case True{}:
      do IO<F.Outcome(FileReader)>:
        pair : File & F.Outcome(F.Bytes) <- File.read_at(file, (size - 10 - foot_len : U32), foot_len)
        open_file_reader_footer_bytes(pair, foot_len)

def open_file_reader_trailer_len(file: File, r: F.Outcome(U32), +size: U32) -> IO(F.Outcome(FileReader)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{+foot_len}: open_file_reader_trailer_checked(U32.is_le(foot_len, (size - 18 : U32)), file, size, foot_len)

def open_file_reader_trailer_bytes(file: File, r: F.Outcome(F.Bytes), size: U32) -> IO(F.Outcome(FileReader)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{bs}: open_file_reader_trailer_len(file, parse_footer_trailer(bs), size)

def open_file_reader_trailer(pair: File & F.Outcome(F.Bytes), size: U32) -> IO(F.Outcome(FileReader)):
  (file, res) = pair
  open_file_reader_trailer_bytes(file, check_read_exact(res, 10), size)

def open_file_reader_sized(ok: Bool, file: File, +size: U32) -> IO(F.Outcome(FileReader)):
  match ok:
    case False{}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{(T.err_inval(), "Arrow IPC: Arrow file is too short")}
    case True{}:
      do IO<F.Outcome(FileReader)>:
        pair : File & F.Outcome(F.Bytes) <- File.read_at(file, (size - 10 : U32), 10)
        open_file_reader_trailer(pair, size)

def open_stream_schema_parsed(file: File, r: F.Outcome(Reader.Fields & D.Registry), next_pos: U32, size: U32) -> IO(F.Outcome(FileReader)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{Tuple{fields, reg}}:
      IO.pure(F.Outcome(FileReader), Done{FileReader{file, fields, reg, StreamCursor{next_pos, size}}})

def open_stream_meta_checked(file: File, r: F.Outcome(F.Bytes), next_pos: U32, size: U32) -> IO(F.Outcome(FileReader)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{bs}:
      open_stream_schema_parsed(file, Result.bind(&1, &1, U32 & String, Reader.MetaHeader, Reader.Fields & D.Registry, Reader.parse_message_meta(bs), Reader.decode_schema_meta), next_pos, size)

def open_stream_meta_read(pair: File & F.Outcome(F.Bytes), meta_len: U32, next_pos: U32, size: U32) -> IO(F.Outcome(FileReader)):
  (file, res) = pair
  open_stream_meta_checked(file, check_read_exact(res, meta_len), next_pos, size)

def open_stream_prefix_checked(file: File, size: U32, r: F.Outcome(Reader.PrefixInfo)) -> IO(F.Outcome(FileReader)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{Reader.PrefixEnd{}}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{(T.err_inval(), "Arrow IPC: expected initial schema message")}
    case Done{Reader.PrefixMsg{+hdr, +mlen}}:
      do IO<F.Outcome(FileReader)>:
        pair : File & F.Outcome(F.Bytes) <- File.read_at(file, hdr, mlen)
        open_stream_meta_read(pair, mlen, (hdr + mlen : U32), size)

def open_reader_dispatch(is_file: Bool, file: File, +size: U32, first8: F.Bytes) -> IO(F.Outcome(FileReader)):
  match is_file:
    case True{}: open_file_reader_sized(U32.is_ge(size, 18), file, size)
    case False{}: open_stream_prefix_checked(file, size, Reader.parse_stream_prefix(first8))

def open_reader_head(pair: File & F.Outcome(F.Bytes), size: U32) -> IO(F.Outcome(FileReader)):
  (file, res) = pair
  match res:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{+bs}: open_reader_dispatch(is_arrow_file_magic(bs), file, size, bs)

def open_reader_bounded(ok: Bool, file: File, size: U32) -> IO(F.Outcome(FileReader)):
  match ok:
    case False{}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{(T.err_overflow(), "file exceeds the supported 2 GiB read size")}
    case True{}:
      do IO<F.Outcome(FileReader)>:
        pair : File & F.Outcome(F.Bytes) <- File.read_at(file, 0, 8)
        open_reader_head(pair, size)

def open_reader_sized(pair: File & F.Outcome(U32)) -> IO(F.Outcome(FileReader)):
  (file, res) = pair
  match res:
    case Fail{err}:
      do IO<F.Outcome(FileReader)>:
        File.close(file)
        return Fail{err}
    case Done{+size}: open_reader_bounded(U32.is_le(size, 2147483647), file, size)

def open_reader_opened(opened: F.Outcome(File)) -> IO(F.Outcome(FileReader)):
  match opened:
    case Fail{err}: IO.pure(F.Outcome(FileReader), Fail{err})
    case Done{file}:
      do IO<F.Outcome(FileReader)>:
        pair : File & F.Outcome(U32) <- File.size(file)
        open_reader_sized(pair)

def open_reader(path: String) -> IO(F.Outcome(FileReader)):
  IO.bind(F.Outcome(File), F.Outcome(FileReader), File.open(path, "r"), open_reader_opened)

# Incremental next_batch for FileCursor and StreamCursor.
def next_file_batch_decoded(file: File, r: F.Outcome(Reader.Rows), +fields: Reader.Fields, reg: D.Registry, rest: List<&2, Reader.Block>) -> IO(F.Outcome(ReadBatch)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(ReadBatch)>:
        File.close(file)
        return Fail{err}
    case Done{rows}:
      IO.pure(F.Outcome(ReadBatch), Done{BatchNext{T.Table{Reader.columns(fields), rows}, FileReader{file, fields, reg, FileCursor{rest}}}})

def next_file_batch_checked(file: File, r: F.Outcome(F.Bytes), +fields: Reader.Fields, +reg: D.Registry, rest: List<&2, Reader.Block>) -> IO(F.Outcome(ReadBatch)):
  match r:
    case Fail{err}:
      do IO<F.Outcome(ReadBatch)>:
        File.close(file)
        return Fail{err}
    case Done{bs}: next_file_batch_decoded(file, Reader.decode_batch_bytes(bs, fields, reg), fields, reg, rest)

def next_file_batch_read(pair: File & F.Outcome(F.Bytes), expected: U32, fields: Reader.Fields, reg: D.Registry, rest: List<&2, Reader.Block>) -> IO(F.Outcome(ReadBatch)):
  (file, res) = pair
  next_file_batch_checked(file, check_read_exact(res, expected), fields, reg, rest)

type StreamStep is Type:
  StreamCont{file: File, reg: D.Registry, pos: U32}
  StreamStop{outcome: F.Outcome(ReadBatch)}

def stream_dict_res(file: File, r: F.Outcome(D.Registry), next_pos: U32) -> IO(StreamStep):
  match r:
    case Fail{err}:
      do IO<StreamStep>:
        File.close(file)
        return StreamStop{Fail{err}}
    case Done{updated}: IO.pure(StreamStep, StreamCont{file, updated, next_pos})

def stream_batch_res(file: File, r: F.Outcome(T.Table), fields: Reader.Fields, reg: D.Registry, next_pos: U32, size: U32) -> IO(StreamStep):
  match r:
    case Fail{err}:
      do IO<StreamStep>:
        File.close(file)
        return StreamStop{Fail{err}}
    case Done{tbl}:
      IO.pure(StreamStep, StreamStop{Done{BatchNext{tbl, FileReader{file, fields, reg, StreamCursor{next_pos, size}}}}})

def stream_dispatch_meta(file: File, mh: Reader.MetaHeader, body_bs: F.Bytes, +fields: Reader.Fields, +reg: D.Registry, next_pos: U32, size: U32) -> IO(StreamStep):
  match mh:
    case Reader.MetaHeader{2, obj, blen}:
      stream_dict_res(file, Reader.apply_dict_meta(Reader.MetaHeader{2, obj, blen}, body_bs, reg), next_pos)
    case Reader.MetaHeader{3, obj, blen}:
      stream_batch_res(file, Reader.decode_batch_meta(Reader.MetaHeader{3, obj, blen}, body_bs, fields, reg), fields, reg, next_pos, size)
    case _:
      do IO<StreamStep>:
        File.close(file)
        return StreamStop{Fail{(T.err_inval(), "Arrow IPC: expected dictionary, record batch or end of stream")}}

def stream_body_checked(file: File, r: F.Outcome(F.Bytes), mh: Reader.MetaHeader, fields: Reader.Fields, reg: D.Registry, next_pos: U32, size: U32) -> IO(StreamStep):
  match r:
    case Fail{err}:
      do IO<StreamStep>:
        File.close(file)
        return StreamStop{Fail{err}}
    case Done{body_bs}: stream_dispatch_meta(file, mh, body_bs, fields, reg, next_pos, size)

def stream_body_read(pair: File & F.Outcome(F.Bytes), mh: Reader.MetaHeader, body_len: U32, fields: Reader.Fields, reg: D.Registry, next_pos: U32, size: U32) -> IO(StreamStep):
  (file, res) = pair
  stream_body_checked(file, check_read_exact(res, body_len), mh, fields, reg, next_pos, size)

def stream_meta_parsed(file: File, r: F.Outcome(Reader.MetaHeader), +body_pos: U32, fields: Reader.Fields, reg: D.Registry, size: U32) -> IO(StreamStep):
  match r:
    case Fail{err}:
      do IO<StreamStep>:
        File.close(file)
        return StreamStop{Fail{err}}
    case Done{Reader.MetaHeader{tag, obj, +blen}}:
      do IO<StreamStep>:
        pair : File & F.Outcome(F.Bytes) <- File.read_at(file, body_pos, blen)
        stream_body_read(pair, Reader.MetaHeader{tag, obj, blen}, blen, fields, reg, (body_pos + blen : U32), size)

def stream_meta_checked(file: File, r: F.Outcome(F.Bytes), body_pos: U32, fields: Reader.Fields, reg: D.Registry, size: U32) -> IO(StreamStep):
  match r:
    case Fail{err}:
      do IO<StreamStep>:
        File.close(file)
        return StreamStop{Fail{err}}
    case Done{bs}: stream_meta_parsed(file, Reader.parse_message_meta(bs), body_pos, fields, reg, size)

def stream_meta_read(pair: File & F.Outcome(F.Bytes), meta_len: U32, body_pos: U32, fields: Reader.Fields, reg: D.Registry, size: U32) -> IO(StreamStep):
  (file, res) = pair
  stream_meta_checked(file, check_read_exact(res, meta_len), body_pos, fields, reg, size)

def stream_prefix_parsed(file: File, r: F.Outcome(Reader.PrefixInfo), +pos: U32, fields: Reader.Fields, reg: D.Registry, size: U32) -> IO(StreamStep):
  match r:
    case Fail{err}:
      do IO<StreamStep>:
        File.close(file)
        return StreamStop{Fail{err}}
    case Done{Reader.PrefixEnd{}}:
      do IO<StreamStep>:
        File.close(file)
        return StreamStop{Done{BatchEnd{}}}
    case Done{Reader.PrefixMsg{+hdr, +mlen}}:
      +meta_pos = (pos + hdr : U32)
      do IO<StreamStep>:
        pair : File & F.Outcome(F.Bytes) <- File.read_at(file, meta_pos, mlen)
        stream_meta_read(pair, mlen, (meta_pos + mlen : U32), fields, reg, size)

def stream_prefix_read(pair: File & F.Outcome(F.Bytes), pos: U32, fields: Reader.Fields, reg: D.Registry, size: U32) -> IO(StreamStep):
  (file, res) = pair
  match res:
    case Fail{err}:
      do IO<StreamStep>:
        File.close(file)
        return StreamStop{Fail{err}}
    case Done{bs}: stream_prefix_parsed(file, Reader.parse_stream_prefix(bs), pos, fields, reg, size)

def stream_step_eof(eof: Bool, file: File, fields: Reader.Fields, reg: D.Registry, +pos: U32, size: U32) -> IO(StreamStep):
  match eof:
    case True{}:
      do IO<StreamStep>:
        File.close(file)
        return StreamStop{Done{BatchEnd{}}}
    case False{}:
      do IO<StreamStep>:
        pair : File & F.Outcome(F.Bytes) <- File.read_at(file, pos, 8)
        stream_prefix_read(pair, pos, fields, reg, size)

def next_stream_loop(fuel: Nat, st: StreamStep, +fields: Reader.Fields, +size: U32) -> IO(F.Outcome(ReadBatch)):
  match fuel st:
    case _ StreamStop{out}: IO.pure(F.Outcome(ReadBatch), out)
    case 0n StreamCont{file, _, _}:
      do IO<F.Outcome(ReadBatch)>:
        File.close(file)
        return Fail{(T.err_inval(), "Arrow IPC: message count exceeds stream length")}
    case 1n+k StreamCont{file, reg, +pos}:
      do IO<F.Outcome(ReadBatch)>:
        next : StreamStep <- stream_step_eof(U32.is_ge(pos, size), file, fields, reg, pos, size)
        next_stream_loop(k, next, fields, size)

def next_batch(reader: FileReader) -> IO(F.Outcome(ReadBatch)):
  match reader:
    case FileReader{file, _, _, FileCursor{Nil{}}}:
      do IO<F.Outcome(ReadBatch)>:
        File.close(file)
        return Done{BatchEnd{}}
    case FileReader{file, fields, reg, FileCursor{Reader.Block{off, +mlen, +blen} <> rest}}:
      +total = (mlen + blen : U32)
      do IO<F.Outcome(ReadBatch)>:
        pair : File & F.Outcome(F.Bytes) <- File.read_at(file, off, total)
        next_file_batch_read(pair, total, fields, reg, rest)
    case FileReader{file, fields, reg, StreamCursor{+pos, +size}}:
      next_stream_loop(U32.to_nat((size - pos + 1 : U32)), StreamCont{file, reg, pos}, fields, size)
