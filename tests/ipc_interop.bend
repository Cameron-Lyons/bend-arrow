import Base
import ../src/table.bend as T
import ../src/file_bytes.bend as F
import ../src/ipc_read.bend as IPCReader
import ../src/ipc_write.bend as IPCWriter
import ../src/parquet_read.bend as ParquetReader
import ../src/parquet_write.bend as ParquetWriter

# Optional cross-implementation test driver; not needed by the Bend-only suite.
def decode(format: String, bytes: F.Bytes) -> F.Outcome(T.Table):
  match format:
    case "ipc": IPCReader.decode(bytes)
    case "ipc-file": IPCReader.decode_file(bytes)
    case "parquet": ParquetReader.decode(bytes)
    case _: Fail{(22, "expected ipc, ipc-file, or parquet")}

def parse_codec(name: String) -> F.Outcome(ParquetWriter.Codec):
  match name:
    case "none": Done{ParquetWriter.Uncompressed{}}
    case "snappy": Done{ParquetWriter.Snappy{}}
    case "gzip": Done{ParquetWriter.Gzip{}}
    case "zstd": Done{ParquetWriter.Zstd{}}
    case _: Fail{(22, "expected codec none, snappy, gzip, or zstd")}

def encode_ipc(table: T.Table) -> F.Outcome(F.Bytes):
  IPCWriter.encode(table)

def encode_ipc_file(table: T.Table) -> F.Outcome(F.Bytes):
  IPCWriter.encode_file(table)

def encode_parquet_codec(c: F.Outcome(ParquetWriter.Codec), table: T.Table) -> F.Outcome(F.Bytes):
  match c:
    case Fail{err}: Fail{err}
    case Done{codec}: ParquetWriter.encode_with(table, codec)

def encode_parquet(codec: String, table: T.Table) -> F.Outcome(F.Bytes):
  encode_parquet_codec(parse_codec(codec), table)

def run_with(format: String, input: String, +output: String, codec: String) -> IO(Unit):
  do IO<Unit>:
    bytes : F.Bytes <- IO.try(F.Bytes, F.read(input))
    +table : T.Table <- IO.try(T.Table, IO.pure(F.Outcome(T.Table), decode(format, bytes)))
    IO.try(Unit, F.create(output ++ ".arrows", encode_ipc(table)))
    IO.try(Unit, F.create(output ++ ".arrow", encode_ipc_file(table)))
    IO.try(Unit, F.create(output ++ ".parquet", encode_parquet(codec, table)))

def run(args: List<String>) -> IO(Unit):
  match args:
    case _ <> format <> input <> output <> Nil{}: run_with(format, input, output, "none")
    case _ <> format <> input <> output <> codec <> Nil{}: run_with(format, input, output, codec)
    case _: IO.die(Unit, 2, "usage: ipc-interop <ipc|ipc-file|parquet> <input> <fresh-output-prefix> [none|snappy|gzip|zstd]")

def main() -> IO(Unit):
  do IO<Unit>:
    args : List<String> <- IO.args()
    run(args)
