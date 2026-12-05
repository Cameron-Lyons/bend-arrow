# bend-arrow

Query tables with SQL, read and write Apache Parquet and Apache Arrow IPC (stream and file formats), and persist transactions in a crash-safe `.benddb` write-ahead log in Bend.

Bend 2.0.40 compiles the library, examples, and tests with zero `@unsafe` definitions across the repository. All 33 pure columnar, codec, SQL, catalog, and WAL-framing modules (`table*`, `arrow_layout`, `ipc_*`, `parquet_*`, `sql*`, `catalog*`, `store_codec`, `utf8`, `byte_index`, `file_bytes`, `random_access_list`) and `tests/fuzz.bend` contain zero foreign effects. Each passes `bend <file> --check-only` (`ALL PROOFS CHECK`) and produces byte-for-byte identical output on native C and JavaScript (`.mjs`). POSIX durability calls (`fsync`, `fsync_dir`, atomic `rename`, `unlink`, and `flock`) live only in `src/posix_store.bend`, backed by C (`src/effs/posix_store.c`) and JavaScript (`src/effs/posix_store.js`) implementations.

## Using bend-arrow

### From BendHub

BendHub package versions use Bend 2's four-part format (`1.0.0.0` maps to Git release `v1.0.0`):

```python
import Base
import cameron-lyons-bend-arrow@1.0.0.0/src/db.bend as DB
import cameron-lyons-bend-arrow@1.0.0.0/src/table.bend as T
import cameron-lyons-bend-arrow@1.0.0.0/src/parquet.bend as Parquet
import cameron-lyons-bend-arrow@1.0.0.0/src/arrow.bend as Arrow
```

The root entrypoint [package.bend](package.bend) (`version()` returns `"1.0.0"`) exports every public module (`Arrow`, `DB`, `Parquet`, `SQL`, `Table`, `Store`, `StoreCodec`, `Catalog`, `CatalogMeta`, `PosixStore`) and includes MIT license files at the repository root and in `src/`.

### Run the example

From the repository root, use a fresh output path:

```sh
bend examples/roundtrip.bend "/tmp/scores.parquet"
```

The example writes four rows, reads the file through a SQL filter, transfers the result into a temporary table, and prints `Score total: 19`. PyArrow, DuckDB, and other Parquet readers can open the output file. Writers create files exclusively and report `EEXIST` if the path already exists.

To compile and test with Bend's native backend, use Make and the C toolchain required by Bend itself:

```sh
make
./build/roundtrip /tmp/native-scores.parquet
make -j1 test
make -j1 test-fuzz
make -j1 test-mp-wal
make -j1 benchmark
```

## Pure core and POSIX durability layer

- **Pure, proof-checked core (33 `src/*.bend` modules and `tests/fuzz.bend`).** Every columnar data structure, Parquet codec (Uncompressed, Snappy, GZIP, ZSTD, Thrift, Dremel), Arrow IPC stream and file codec, SQL lexer, parser, evaluator, and planner, catalog and constraint engine, and WAL frame encoder and decoder (`src/store_codec.bend`) is pure Bend with zero foreign C effects. Each module passes `bend <file> --check-only` (`ALL PROOFS CHECK`).
- **Isolated POSIX durability boundary (5 modules).** `src/posix_store.bend` declares five OS durability calls (`fsync`, `fsync_dir`, `rename`, `unlink`, `flock`) backed by Linux and macOS C (`src/effs/posix_store.c`) and a Node and Bun JavaScript implementation (`src/effs/posix_store.js`). `src/store.bend` and `src/db.bend` implement crash-safe WAL persistence using those calls. `src/arrow.bend` and `src/parquet.bend` expose `DB` helpers alongside their file APIs. All five modules contain zero `@unsafe`.

## Querying tables and SQL engine

Import [src/db.bend](src/db.bend) as `DB` for the connection API and [src/table.bend](src/table.bend) as `T` for table, column, data type, and cell constructors.

| Operation | Behavior |
| --- | --- |
| `DB.memory()` or `DB.open(":memory:")` | Create an isolated in-memory database. |
| `DB.open(path)` | Open or create a `.benddb` file. On `EACCES` or `EROFS`, the connection falls back to read-only access so `DB.query` succeeds while persistent writes fail. |
| `DB.query(db, sql)` | Refresh committed state (outside a transaction), store the refreshed snapshot in the connection, and return a `T.Table` of ordered columns and typed rows. |
| `DB.exec(db, sql)` | Execute DDL, DML, and TCL statements: `CREATE [TEMP] TABLE` (with constraints), `CREATE [TEMP] TABLE … AS SELECT`, `INSERT INTO … [(cols)] VALUES/SELECT`, `UPDATE`, `DELETE`, `DROP TABLE [IF EXISTS]`, `BEGIN`, `COMMIT`, `ROLLBACK`, and `VACUUM`. |
| `DB.vacuum(db)` | Acquire the exclusive file lock, compact the checkpoint and WAL into one `BDB5` snapshot temporary file, call `fsync` on it, atomically `rename` it into place, and call `fsync` on the parent directory. On `:memory:`, this is a no-op; it fails inside an active transaction (`EINVAL`) or on a read-only database (`EACCES` or `EROFS`). |
| `DB.register(db, name, table)` | Add a connection-local temporary table. This call rejects name collisions, unsupported types, and rows that disagree with the schema. |
| `DB.close(db)` | Close the session and discard any uncommitted transaction. |

### SQL query capabilities

- **Projections, aggregates, and `HAVING`.** Queries support column names, table and column aliases, literals, `*` and `alias.*`, `COUNT(*)`, `COUNT(expr)`, `SUM(expr)` (with 128-bit intermediate accumulation checked to fit signed `BIGINT`), `GROUP BY`, `HAVING` aggregate filtering, and `ORDER BY` (`ASC` and `DESC`, with `NULL` sorting last).
- **Joins and table sources.** Supported joins are `INNER JOIN` and `LEFT [OUTER] JOIN`, including chained joins, self-joins, table aliases, qualified `table.col` and `alias.col` references, unqualified ambiguity rejection, and `NULL` padding on unmatched `LEFT JOIN` rows. Supported sources include named tables, derived tables (`FROM (SELECT …) AS sub`), `(VALUES …) AS t(columns)`, `range(n)` (capped at `1,048,576` rows), and `read_parquet('path')` (including multiple Parquet files in one query).
- **CTEs and subqueries.** Queries support non-recursive CTEs (`WITH a AS (…), b(x, y) AS (…) SELECT …` with column renaming and shadowing), `[NOT] IN (SELECT …)`, uncorrelated and correlated `[NOT] EXISTS (SELECT …)`, and uncorrelated and correlated scalar subqueries (`(SELECT …)`) in `WHERE` and `SELECT`.
- **Expressions and predicates.** Supported forms include searched and simple `CASE [expr] WHEN … THEN … [ELSE …] END`, `[NOT] LIKE` and `[NOT] ILIKE` (with `%`, `_`, and optional `ESCAPE`), `[NOT] IN (v1, v2, …)` with SQL 3-valued `NULL` semantics, `[NOT] BETWEEN a AND b`, `IS [NOT] NULL`, `AND`, `OR`, prefix `NOT`, parentheses, and `::TYPE` casts.
- **Comments and numeric literals.** The lexer accepts `-- …` single-line comments, `/* … */` block comments (and rejects unterminated `/*`), scientific notation (`1e5`, `1.5e-3`, `2.5E+4`), leading and trailing decimals (`.5`, `1.`), and unary `+` with exact IEEE-754 round-to-nearest-ties-to-even conversion.

```sql
WITH dept_totals AS (
  SELECT d.name AS dept, COUNT(*) AS n, SUM(e.salary) AS payroll
  FROM employees AS e
  INNER JOIN departments AS d ON e.dept_id = d.id
  WHERE e.active = true AND e.name ILIKE 'a%'
  GROUP BY d.name
  HAVING SUM(e.salary) >= 100000
)
SELECT dept, n, payroll,
       CASE WHEN payroll >= 500000 THEN 'large' ELSE 'standard' END AS tier
FROM dept_totals
ORDER BY payroll DESC
```

### Schema constraints and `CREATE TABLE`

`CREATE [TEMP] TABLE` supports all 13 flat SQL scalar types and aliases (`TINYINT`, `SMALLINT`, `INT`/`INTEGER`, `BIGINT`, `UTINYINT`, `USMALLINT`, `UINTEGER`/`UINT`, `UBIGINT`, `FLOAT`/`REAL`, `DOUBLE`, `VARCHAR`/`TEXT`, `BOOLEAN`/`BOOL`, `BLOB`/`BYTEA`) and column- and table-level constraints stored in `.benddb` across reopen and `VACUUM`:

- `PRIMARY KEY` (column-level and composite table-level; implies `NOT NULL` and uniqueness)
- `NOT NULL`
- `UNIQUE` (column-level and composite table-level; standard SQL `NULL` handling)
- `DEFAULT <literal>` (applied on omitted columns in `INSERT INTO t(col_list) …` and explicit `DEFAULT` in `INSERT` and `UPDATE`)

Constraint violations on `INSERT` or `UPDATE` fail atomically with `EINVAL` (`22`) and leave table state unchanged. Statement-level `UPDATE` uniqueness checks allow atomic swaps (`UPDATE t SET a = b, b = a`).

### Floating-point `NaN` comparison semantics

For `FLOAT` and `DOUBLE` values, SQL comparisons (`WHERE`), grouping (`GROUP BY`), and sorting (`ORDER BY`) use a total order:

- `-0.0` and `+0.0` compare equal (`EQ`).
- `NaN` compares equal to `NaN` (`EQ`) and strictly greater than `+Inf` (`GT`) and all finite numbers.
- In `ORDER BY`, `NaN` sorts after `+Inf` in `ASC` order (and first in `DESC` order), while `NULL` always sorts last in both `ASC` and `DESC`.

### Crash-safe incremental WAL, multi-process locking, and `VACUUM`

- **Incremental `BDB4` WAL frames.** Each committed transaction appends only the O(delta) mutations (`CREATE TABLE`, `DROP TABLE`, `INSERT`, `UPDATE`, `DELETE`) in an FNV-1a checksummed `BDB4` frame instead of rewriting the full catalog snapshot. Every commit calls `fsync(2)` on the database file before returning.
- **Multi-process serialization.** Writers acquire an exclusive POSIX `flock(2)` on `<path>.lock` using non-blocking backoff, serialize competing OS processes, and return `EAGAIN` (`11`) on optimistic revision conflicts without losing commits or corrupting the file.
- **Crash recovery and legacy compatibility.** Reload checks frame lengths and FNV-1a checksums, ignores partial or truncated WAL tails from mid-write crashes, and retains all committed revisions. Legacy `BDB1`, `BDB2`, and `BDB3` files load directly and accept new `BDB4` delta frames.
- **Atomic `VACUUM` (`BDB5` checkpoint).** `DB.vacuum(db)` and `DB.exec(db, "VACUUM")` acquire `<path>.lock`, write a single `BDB5` snapshot frame with all tables, constraints, and defaults to a new sibling temporary file, call `fsync` on that file, atomically `rename(2)` it over `<path>`, and call `fsync` on the parent directory.
- **Uncertain-commit recovery.** If a write succeeds and the connection cannot read confirmation, it returns `EINPROGRESS` (`115`). Retrying `COMMIT` on that connection resolves the original write.

### Table cell, data type, and error helpers

[src/table.bend](src/table.bend) exposes `T.DataType`, `T.TimeUnit`, `T.Cell`, `T.Column`, and `T.Table`, along with helper constructors and error utilities:

- **Logical and nested types.** Types include `T.TDate32{}`, `T.TTimestamp{unit, tz}`, `T.TDecimal128{precision, scale}`, `T.TList{elem_type, elem_nullable}`, `T.TStruct{fields}`, and `T.TMap{key_type, val_type, val_nullable}`, with cell constructors `T.Date32{days}`, `T.Timestamp{upper, lower}`, `T.Decimal128{a, b, c, d}`, `T.ListVal{items}`, `T.StructVal{fields}`, and `T.MapVal{entries}`.
- **64-bit integer and IEEE-754 helpers.** Conversion helpers include `T.int64_from_i32`, `T.int64_from_u32`, `T.int64_neg_u32`, `T.int64_parts`, `T.uint64_from_u32`, `T.uint64_parts`, `T.double_from_u32`, `T.double_from_i32`, `T.double_from_f32`, `T.double_bits`, `T.double_parts`, and `T.float_bits`.
- **Scalar cell constructors.** Constructors include `T.cell_null`, `T.cell_bool`, `T.cell_i32`, `T.cell_i64`, `T.cell_u32`, `T.cell_u64`, `T.cell_f32`, `T.cell_f64`, `T.cell_text`, and `T.cell_blob`.
- **Named error constants and formatter.** Error helpers include `T.err_noent()`, `T.err_io()`, `T.err_badf()`, `T.err_again()`, `T.err_acces()`, `T.err_exist()`, `T.err_inval()`, `T.err_rofs()`, `T.err_overflow()`, `T.err_inprogress()`, and `T.err_name(code)`.

## Parquet and Arrow IPC

### Parquet API ([src/parquet.bend](src/parquet.bend))

| Operation | Behavior |
| --- | --- |
| `Parquet.read_table(path)` / `Parquet.write_table(table, path)` | Read or write an uncompressed Parquet file as a `T.Table`. |
| `Parquet.write_table_with(table, path, codec)` / `Parquet.write_bytes_with(table, codec)` | Write Parquet with `Parquet.Uncompressed{}`, `Parquet.Snappy{}`, `Parquet.Gzip{}`, or `Parquet.Zstd{}`. |
| `Parquet.open_writer(schema, path, codec)` / `Parquet.write_row_group(w, batch)` / `Parquet.finish_writer(w)` | Write Parquet files incrementally, one row group at a time. |
| `Parquet.open_reader(path)` / `Parquet.row_group_count(r)` / `Parquet.reader_schema(r)` / `Parquet.read_row_group(r, idx)` / `Parquet.close_reader(r)` | Open a random-access Parquet reader that loads one row group at a time with `File.read_at`. |
| `Parquet.scan(path)` / `Parquet.read(db, path)` / `Parquet.read_arrow(db, path)` / `Parquet.write(db, query, path)` | Integrate Parquet files with SQL queries and `DB` connections. |

Parquet readers and writers support all 13 flat scalar types, `DATE` (`Date32`), `TIMESTAMP` (`Second`, `Millisecond`, `Microsecond`, and `Nanosecond`, with optional timezone), `DECIMAL(precision, scale)` (`Decimal128`), and nested `LIST<T>`, `STRUCT<...>`, and `MAP<K, V>` using Dremel repetition and definition level shredding and reassembly. Pure-Bend codecs handle Uncompressed, Snappy, GZIP (RFC 1952 and DEFLATE RFC 1951), and ZSTD (RFC 8878) for reading and writing. The reader supports multiple row groups, V1 and V2 data pages, PLAIN, dictionary, and RLE-boolean encodings, CRC-32 page checksum verification, and skipping of unknown Thrift Compact `MAP` and `UUID` fields. It rejects encrypted Parquet files.

### Arrow IPC API ([src/arrow.bend](src/arrow.bend))

| Operation | Behavior |
| --- | --- |
| `Arrow.read_table(path)` / `Arrow.write_table(table, path)` | Read or write an Arrow IPC stream (`.arrows`) directly as a `T.Table`. |
| `Arrow.read_file_table(path)` / `Arrow.write_file_table(table, path)` | Read or write an Arrow IPC random-access file (`.arrow`/`.feather`) as a `T.Table`. |
| `Arrow.read(path)` / `Arrow.write(stream, path)` / `Arrow.read_file(path)` / `Arrow.write_file(stream, path)` | Exchange Arrow IPC streams and files via affine `Arrow.Stream`. |
| `Arrow.open_writer(cols, path)` / `Arrow.open_file_writer(cols, path)` / `Arrow.write_batch(w, batch)` / `Arrow.finish_writer(w)` | Write Arrow IPC stream and file outputs incrementally across multiple batches. |
| `Arrow.open_reader(path)` / `Arrow.reader_schema(r)` / `Arrow.next_batch(r)` / `Arrow.close_reader(r)` | Read Arrow IPC inputs one batch at a time and detect stream or file format automatically. |
| `Arrow.from_table(table)` / `Arrow.to_table(stream)` / `Arrow.schema(stream)` / `Arrow.query(db, sql)` / `Arrow.next(stream)` / `Arrow.into_table(db, name, stream)` / `Arrow.close(stream)` | Convert and inspect in-memory affine `Arrow.Stream` values (2,048 rows per batch). |

Arrow IPC supports V4 and V5 streams and random-access files (`ARROW1` magic and footer) that interoperate with `pyarrow.ipc.open_stream`, `pyarrow.ipc.new_stream`, `pyarrow.ipc.open_file`, and `pyarrow.ipc.new_file`. Readers and writers handle all scalar, logical (`Date32`, `Timestamp`, `Decimal128`), nested (`List`, `Struct`, `Map`), and dictionary-encoded arrays (including replacements and deltas) with `< 2 GiB` bounds checking.

## Benchmarks

Run the benchmark suite with `make -j1 benchmark` ([tests/benchmark.bend](tests/benchmark.bend)):

| Workload | Throughput (native `clang-23`) | Artifact size |
| --- | --- | --- |
| Parquet Uncompressed read and write (200 rows) | 526 ops/s (10 ops / 19 ms) | 8,296 B |
| Parquet Snappy read and write (200 rows) | 344 ops/s (10 ops / 29 ms) | 2,215 B |
| Parquet GZIP read and write (200 rows) | 384 ops/s (5 ops / 13 ms) | 1,447 B |
| Parquet ZSTD read and write (200 rows) | 357 ops/s (5 ops / 14 ms) | 1,846 B |
| Arrow IPC stream read and write (200 rows) | 500 ops/s (20 ops / 40 ms) | 8,712 B |
| Arrow IPC file read and write (200 rows) | 400 ops/s (20 ops / 50 ms) | 9,158 B |
| SQL `WITH`, `INNER JOIN`, `GROUP BY`, `HAVING` (200 rows) | 1,923 ops/s (25 ops / 13 ms) | n/a |
| WAL `BDB4` `fsync` commits (30 incremental transactions) | 3,333 ops/s (30 ops / 9 ms) | 2,142 B |
| WAL `VACUUM` `BDB5` compaction (30 transactions to 1 frame) | < 1 ms | 819 B |

*Measured on Linux x86_64 with Bend 2.0.40 (`CC=clang-23`, native C backend).*

## Error codes

Fallible operations return `Fail{(code, message)}` with POSIX errno values. Named constants and `T.err_name(code)` live in [src/table.bend](src/table.bend):

| Code | Constant | Meaning |
| --- | --- | --- |
| `2` (`ENOENT`) | `T.err_noent()` | File or directory does not exist. |
| `5` (`EIO`) | `T.err_io()` | Interrupted database append, `fsync` or `rename` failure, or low-level I/O error. |
| `9` (`EBADF`) | `T.err_badf()` | The database connection is already closed. |
| `11` (`EAGAIN`) | `T.err_again()` | Transaction commit conflict against a newer revision. |
| `13` (`EACCES`) | `T.err_acces()` | Permission denied (for example, writing or running `VACUUM` on a read-only `.benddb`). |
| `17` (`EEXIST`) | `T.err_exist()` | Output file already exists (writers open exclusively). |
| `22` (`EINVAL`) | `T.err_inval()` | SQL syntax, type, schema, or constraint error; `VACUUM` inside a transaction; invalid cast; malformed IPC, Parquet, or UTF-8 input; or unsupported feature. |
| `30` (`EROFS`) | `T.err_rofs()` | Read-only filesystem. |
| `75` (`EOVERFLOW`) | `T.err_overflow()` | File, stream, scan, or revision limit exceeded (`>= 2 GiB`). |
| `115` (`EINPROGRESS`) | `T.err_inprogress()` | The connection could not confirm the commit outcome; retry `COMMIT` on the same connection. |

## Verification

- **Zero `@unsafe` and proof checks.** All 33 pure `src/*.bend` modules and `tests/fuzz.bend` exit 0 with `ALL PROOFS CHECK` under `bend <file> --check-only`. Root `package.bend` compiles to JavaScript via `bend package.bend -o /tmp/pkg.mjs`.
- **Native test suite (`ulimit -s 8192` and `4096` headroom).** `make -j1 test` runs SQL, bindings, database session and constraint, Parquet, Arrow IPC, exchange, and WAL recovery tests along with `examples/roundtrip.bend`. Native builds run sequentially (`-j1`) to bound compiler memory.
- **Deterministic fuzz and property suite.** `make -j1 test-fuzz` runs [tests/fuzz.bend](tests/fuzz.bend) over malformed, truncated, boundary, and seeded random inputs across Snappy, GZIP, ZSTD, Arrow IPC stream and file, Parquet, Thrift, Dremel, SQL, and `store_codec` WAL decoding.
- **Multi-process concurrent WAL test.** `make -j1 test-mp-wal` runs [tests/multiprocess_wal.bend](tests/multiprocess_wal.bend), which spawns separate OS processes that contend on the same `.benddb` via `flock` and checks that all 45 transactions and `VACUUM` complete without corruption or lost commits.
- **Native and JavaScript codec parity.** CI compiles `tests/ipc_interop.bend` to native (`build/ipc-interop`) and JavaScript (`build/ipc-interop.mjs`), then checks byte-for-byte identical IPC and Parquet output across all 10 fixtures in `tests/fixtures/`.
- **PyArrow interoperability.** `make test-interop PYTHON=/path/to/python` (or `uv run --with pyarrow python3 tests/ipc_interop.py ./build/ipc-interop`, and with `node tests/ipc_interop.mjs build/ipc-interop.mjs`) tests Arrow IPC (stream and file) and Parquet (codecs and types) compatibility against PyArrow.

GitHub Actions ([.github/workflows/ci.yml](.github/workflows/ci.yml)) runs these checks on every pull request and push to `main`.

## Stability and compatibility policy for 1.0.0

Starting with `1.0.0` (`cameron-lyons-bend-arrow@1.0.0.0`), `bend-arrow` follows [Semantic Versioning 2.0.0](https://semver.org/spec/v2.0.0.html):

- **Public API stability.** All modules exported from [package.bend](package.bend) (`Arrow`, `DB`, `Parquet`, `SQL`, `Table`, `Store`, `StoreCodec`, `Catalog`, `CatalogMeta`, `PosixStore`), their exported types, function signatures, and POSIX errno conventions (`T.err_*`) remain backwards-compatible across all `1.x` releases.
- **On-disk `.benddb` compatibility.** `1.x` releases continue to read legacy `BDB1`, `BDB2`, and `BDB3` files alongside `BDB4` incremental WAL logs and `BDB5` checkpoints without offline migrations.
- **Pure-core guarantee.** All pure columnar, codec, SQL, catalog, and WAL-framing modules remain free of `@unsafe` and foreign C effects (`--check-only` `ALL PROOFS CHECK`).

## License and acknowledgements

This repository uses the [MIT License](LICENSE) (`SPDX-License-Identifier: MIT`).

This library implements readers and writers for the public [Apache Arrow IPC](https://arrow.apache.org/docs/format/Columnar.html#serialization-and-interprocess-communication-ipc) and [Apache Parquet](https://github.com/apache/parquet-format) format specifications. Earlier prototypes wrapped DuckDB and the Arrow C Data Interface before the pure-Bend rewrite; this repository distributes no third-party C or database library code.
