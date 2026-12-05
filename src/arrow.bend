import Base
import ./table.bend as T
import ./db.bend as DB
import ./file_bytes.bend as F
import ./ipc_write.bend as Writer
import ./ipc_read.bend as Reader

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
