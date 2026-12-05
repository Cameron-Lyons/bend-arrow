# bend-arrow

Query tables with SQL, read and write Apache Parquet and Apache Arrow IPC (stream and file formats), and persist transactions in a crash-safe `.benddb` write-ahead log in Bend.

The library, examples, and tests are written in Bend 2.0.40 with **zero `@unsafe` definitions** across the entire repository. All 33 pure columnar, codec, SQL, catalog, and WAL-framing modules (`table*`, `arrow_layout`, `ipc_*`, `parquet_*`, `sql*`, `catalog*`, `store_codec`, `utf8`, `byte_index`, `file_bytes`, `random_access_list`) plus `tests/fuzz.bend` contain **zero foreign effects**, pass `bend <file> --check-only` (`ALL PROOFS CHECK`), and produce byte-for-byte identical output on native C and JavaScript (`.mjs`). Native POSIX durability primitives (`fsync`, `fsync_dir`, atomic `rename`, `unlink`, and `flock`) are strictly isolated in `src/posix_store.bend` with portable C (`src/effs/posix_store.c`) and JS (`src/effs/posix_store.js`) backends.

## Using bend-arrow

### From BendHub

BendHub package versions use Bend 2's four-part format (`1.0.0.0`, corresponding to Git release `v1.0.0`):

```python
import Base
import cameron-lyons-bend-arrow@1.0.0.0/src/db.bend as DB
import cameron-lyons-bend-arrow@1.0.0.0/src/table.bend as T
import cameron-lyons-bend-arrow@1.0.0.0/src/parquet.bend as Parquet
import cameron-lyons-bend-arrow@1.0.0.0/src/arrow.bend as Arrow
```

The root entrypoint [package.bend](package.bend) (`version() -> "1.0.0"`) exports every public module (`Arrow`, `DB`, `Parquet`, `SQL`, `Table`, `Store`, `StoreCodec`, `Catalog`, `CatalogMeta`, `PosixStore`) and ships MIT license files beside both the root and `src/` modules.

### Run the example

From the repository root, use a fresh output path:

```sh
bend examples/roundtrip.bend "/tmp/scores.parquet"
```

The example writes four rows, reads the file through a SQL filter, transfers the result into a temporary table, and prints `Score total: 19`. The file is ordinary Parquet and can be opened by PyArrow, DuckDB, or any other Parquet reader. Writers create files exclusively and report `EEXIST` if the path already exists.

To compile and test with Bend's native backend, use Make and the C toolchain required by Bend itself:

```sh
make
./build/roundtrip /tmp/native-scores.parquet
make -j1 test
make -j1 test-fuzz
make -j1 test-mp-wal
make -j1 benchmark
```

## Architecture: Pure Core vs. POSIX Durability Layer

- **Pure, proof-checked core (33 `src/*.bend` modules + `tests/fuzz.bend`):** Every columnar data structure, Parquet codec (Uncompressed/Snappy/GZIP/ZSTD, Thrift, Dremel), Arrow IPC stream/file codec, SQL lexer/parser/evaluator/planner, catalog/constraint engine, and WAL frame encoder/decoder (`src/store_codec.bend`) is 100% pure Bend with zero foreign C effects and passes `bend <file> --check-only` (`ALL PROOFS CHECK`).
- **Isolated POSIX durability boundary (5 modules):** `src/posix_store.bend` declares only five OS durability primitives (`fsync`, `fsync_dir`, `rename`, `unlink`, `flock`) backed by portable Linux/macOS C (`src/effs/posix_store.c`) and a Node/Bun JS twin (`src/effs/posix_store.js`). `src/store.bend` and `src/db.bend` layer crash-safe WAL persistence on top, and `src/arrow.bend` / `src/parquet.bend` expose convenience `DB` helpers alongside their file APIs. All five modules also contain zero `@unsafe`.

## Querying tables & SQL engine

Import [src/db.bend](src/db.bend) as `DB` for the connection API and [src/table.bend](src/table.bend) as `T` for table, column, data type, and cell constructors.

| Operation | Behavior |
| --- | --- |
| `DB.memory()` or `DB.open(":memory:")` | Create an isolated in-memory database. |
| `DB.open(path)` | Open or create a `.benddb` file. Falls back to read-only access on `EACCES`/`EROFS` so `DB.query` succeeds while persistent writes fail cleanly. |
| `DB.query(db, sql)` | Refresh committed state (outside a transaction), persist the refreshed snapshot in the connection, and return a `T.Table` of ordered columns and typed rows. |
| `DB.exec(db, sql)` | Execute DDL/DML/TCL statements: `CREATE [TEMP] TABLE` (with constraints), `CREATE [TEMP] TABLE … AS SELECT`, `INSERT INTO … [(cols)] VALUES/SELECT`, `UPDATE`, `DELETE`, `DROP TABLE [IF EXISTS]`, `BEGIN`, `COMMIT`, `ROLLBACK`, and `VACUUM`. |
| `DB.vacuum(db)` | Acquire the exclusive file lock, compact the checkpoint + WAL into a single `fsync`'d `BDB5` snapshot temp file, atomically `rename` it into place, and `fsync` the parent directory. Clean no-op on `:memory:`; fails inside an active transaction (`EINVAL`) or on a read-only database (`EACCES`/`EROFS`). |
| `DB.register(db, name, table)` | Add a connection-local temporary table. Rejects name collisions, unsupported types, or rows disagreeing with the schema. |
| `DB.close(db)` | Close the session and discard any uncommitted transaction. |

### SQL query capabilities

- **Projections, aggregates & `HAVING`:** Column names, table/column aliases, literals, `*` and `alias.*`, `COUNT(*)`, `COUNT(expr)`, `SUM(expr)` (128-bit intermediate accumulation; final sum checked to fit signed `BIGINT`), `GROUP BY`, `HAVING` aggregate filtering, and `ORDER BY` (`ASC`/`DESC`, `NULL` always sorts last).
- **Joins & table sources:** `INNER JOIN` and `LEFT [OUTER] JOIN` (chained joins, self-joins, table aliases, qualified `table.col` / `alias.col`, unqualified ambiguity rejection, `NULL`-padding on unmatched `LEFT JOIN` rows), named tables, derived tables (`FROM (SELECT …) AS sub`), `(VALUES …) AS t(columns)`, `range(n)` (capped at `1,048,576` rows), and `read_parquet('path')` (including multiple parquet files in one query).
- **CTEs & subqueries:** Non-recursive CTEs (`WITH a AS (…), b(x, y) AS (…) SELECT …` with column renaming and shadowing), `[NOT] IN (SELECT …)`, `[NOT] EXISTS (SELECT …)` (uncorrelated and correlated), and scalar subqueries (`(SELECT …)` in `WHERE` and `SELECT`, both uncorrelated and correlated).
- **Expressions & predicates:** Searched and simple `CASE [expr] WHEN … THEN … [ELSE …] END`, `[NOT] LIKE` and `[NOT] ILIKE` (with `%`, `_`, optional `ESCAPE`), `[NOT] IN (v1, v2, …)` (SQL 3-valued `NULL` semantics), `[NOT] BETWEEN a AND b`, `IS [NOT] NULL`, `AND`/`OR`/prefix `NOT`/parentheses, and `::TYPE` casts.
- **Comments & numeric literals:** `-- …` single-line comments, `/* … */` block comments (unterminated `/*` rejected), scientific notation (`1e5`, `1.5e-3`, `2.5E+4`), leading/trailing decimals (`.5`, `1.`), and unary `+` with exact IEEE-754 round-to-nearest-ties-to-even.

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

### Schema constraints & `CREATE TABLE`

`CREATE [TEMP] TABLE` supports all 13 flat SQL scalar types and aliases (`TINYINT`, `SMALLINT`, `INT`/`INTEGER`, `BIGINT`, `UTINYINT`, `USMALLINT`, `UINTEGER`/`UINT`, `UBIGINT`, `FLOAT`/`REAL`, `DOUBLE`, `VARCHAR`/`TEXT`, `BOOLEAN`/`BOOL`, `BLOB`/`BYTEA`) plus column- and table-level constraints persisted in `.benddb` across reopen and `VACUUM`:

- **`PRIMARY KEY`** (column-level and composite table-level; implies `NOT NULL` and uniqueness)
- **`NOT NULL`**
- **`UNIQUE`** (column-level and composite table-level; SQL standard `NULL` handling)
- **`DEFAULT <literal>`** (applied on omitted columns in `INSERT INTO t(col_list) …` and explicit `DEFAULT` in `INSERT`/`UPDATE`)

Constraint violations on `INSERT` or `UPDATE` fail atomically with `EINVAL` (`22`), leaving table state unchanged. Statement-level `UPDATE` uniqueness checks allow atomic swaps (`UPDATE t SET a = b, b = a`).

### Floating-point `NaN` comparison semantics

For `FLOAT` and `DOUBLE` values, SQL comparisons (`WHERE`), grouping (`GROUP BY`), and sorting (`ORDER BY`) use a total order:

- `-0.0` and `+0.0` compare equal (`EQ`).
- `NaN` compares equal to `NaN` (`EQ`) and strictly greater than `+Inf` (`GT`) and all finite numbers.
- In `ORDER BY`, `NaN` sorts after `+Inf` in `ASC` order (and first in `DESC` order), while `NULL` always sorts last in both `ASC` and `DESC`.

### Crash-safe incremental WAL, multi-process locking & `VACUUM`

- **Incremental `BDB4` WAL frames:** Each committed transaction appends only the O(delta) mutations (`CREATE TABLE`, `DROP TABLE`, `INSERT`, `UPDATE`, `DELETE`) in an FNV-1a checksummed `BDB4` frame, rather than rewriting the full catalog snapshot. Every commit calls native `fsync(2)` on the database file before returning.
- **Multi-process serialization:** Writers acquire an exclusive POSIX `flock(2)` on sibling `<path>.lock` (with non-blocking backoff), serialize competing OS processes cleanly, and return `EAGAIN` (`11`) on optimistic revision conflicts with zero lost commits or corruption.
- **Crash recovery & legacy compatibility:** Partial/truncated WAL tails left by a mid-write crash are detected by frame length and FNV-1a checksum verification and safely ignored on reload, preserving all previously committed revisions. Legacy `BDB1`, `BDB2`, and `BDB3` files load seamlessly and accept new `BDB4` deltas on top.
- **Atomic `VACUUM` (`BDB5` checkpoint):** `DB.vacuum(db)` / `DB.exec(db, "VACUUM")` acquires `<path>.lock`, writes a single `BDB5` snapshot frame (including all tables, constraints, and defaults) to an exclusively created sibling temp file, `fsync`s the temp file, atomically `rename(2)`s it over `<path>`, and `fsync`s the parent directory.
- **Uncertain-commit recovery:** If a write succeeds but confirmation cannot be read, the connection returns `EINPROGRESS` (`115`); retrying `COMMIT` on that connection resolves the original write.

### Table cell, data type & error helpers

[src/table.bend](src/table.bend) exposes `T.DataType`, `T.TimeUnit`, `T.Cell`, `T.Column`, and `T.Table` plus ergonomic helpers:

- **Logical & nested types:** `T.TDate32{}`, `T.TTimestamp{unit, tz}`, `T.TDecimal128{precision, scale}`, `T.TList{elem_type, elem_nullable}`, `T.TStruct{fields}`, `T.TMap{key_type, val_type, val_nullable}` and cell constructors `T.Date32{days}`, `T.Timestamp{upper, lower}`, `T.Decimal128{a, b, c, d}`, `T.ListVal{items}`, `T.StructVal{fields}`, `T.MapVal{entries}`.
- **64-bit integer & IEEE-754 helpers:** `T.int64_from_i32`, `T.int64_from_u32`, `T.int64_neg_u32`, `T.int64_parts`, `T.uint64_from_u32`, `T.uint64_parts`, `T.double_from_u32`, `T.double_from_i32`, `T.double_from_f32`, `T.double_bits`, `T.double_parts`, `T.float_bits`.
- **Scalar cell constructors:** `T.cell_null`, `T.cell_bool`, `T.cell_i32`, `T.cell_i64`, `T.cell_u32`, `T.cell_u64`, `T.cell_f32`, `T.cell_f64`, `T.cell_text`, `T.cell_blob`.
- **Named error constants & formatter:** `T.err_noent()`, `T.err_io()`, `T.err_badf()`, `T.err_again()`, `T.err_acces()`, `T.err_exist()`, `T.err_inval()`, `T.err_rofs()`, `T.err_overflow()`, `T.err_inprogress()`, and `T.err_name(code)`.

## Parquet and Arrow IPC

### Parquet API ([src/parquet.bend](src/parquet.bend))

| Operation | Behavior |
| --- | --- |
| `Parquet.read_table(path)` / `Parquet.write_table(table, path)` | Read or write an uncompressed Parquet file as a `T.Table`. |
| `Parquet.write_table_with(table, path, codec)` / `Parquet.write_bytes_with(table, codec)` | Write Parquet with `Parquet.Uncompressed{}`, `Parquet.Snappy{}`, `Parquet.Gzip{}`, or `Parquet.Zstd{}`. |
| `Parquet.open_writer(schema, path, codec)` / `Parquet.write_row_group(w, batch)` / `Parquet.finish_writer(w)` | Streaming multi-row-group Parquet writer. |
| `Parquet.open_reader(path)` / `Parquet.row_group_count(r)` / `Parquet.reader_schema(r)` / `Parquet.read_row_group(r, idx)` / `Parquet.close_reader(r)` | Random-access Parquet reader loading one row group at a time via `File.read_at`. |
| `Parquet.scan(path)` / `Parquet.read(db, path)` / `Parquet.read_arrow(db, path)` / `Parquet.write(db, query, path)` | SQL/DB integration helpers. |

Parquet read & write supports all 13 flat scalar types plus `DATE` (`Date32`), `TIMESTAMP` (`Second`/`Millisecond`/`Microsecond`/`Nanosecond`, optional UTC/tz), `DECIMAL(precision, scale)` (`Decimal128`), and arbitrarily nested `LIST<T>`, `STRUCT<...>`, and `MAP<K, V>` via full Dremel repetition/definition level shredding and reassembly. Codecs include pure-Bend **Uncompressed**, **Snappy**, **GZIP** (RFC 1952 / DEFLATE RFC 1951), and **ZSTD** (RFC 8878) for both reading and writing. The reader also handles multiple row groups, V1 and V2 data pages, PLAIN/dictionary/RLE-boolean encodings, CRC-32 page checksum verification, unknown Thrift Compact `MAP`/`UUID` skipping, and rejects encrypted Parquet files.

### Arrow IPC API ([src/arrow.bend](src/arrow.bend))

| Operation | Behavior |
| --- | --- |
| `Arrow.read_table(path)` / `Arrow.write_table(table, path)` | Read or write an Arrow IPC **stream** (`.arrows`) directly as a `T.Table`. |
| `Arrow.read_file_table(path)` / `Arrow.write_file_table(table, path)` | Read or write an Arrow IPC random-access **file** (`.arrow`/`.feather`) as a `T.Table`. |
| `Arrow.read(path)` / `Arrow.write(stream, path)` / `Arrow.read_file(path)` / `Arrow.write_file(stream, path)` | Exchange Arrow IPC streams and files via affine `Arrow.Stream`. |
| `Arrow.open_writer(cols, path)` / `Arrow.open_file_writer(cols, path)` / `Arrow.write_batch(w, batch)` / `Arrow.finish_writer(w)` | Streaming multi-batch writer for both IPC Stream and IPC File formats. |
| `Arrow.open_reader(path)` / `Arrow.reader_schema(r)` / `Arrow.next_batch(r)` / `Arrow.close_reader(r)` | Streaming batch-by-batch reader auto-detecting IPC Stream vs. IPC File format. |
| `Arrow.from_table(table)` / `Arrow.to_table(stream)` / `Arrow.schema(stream)` / `Arrow.query(db, sql)` / `Arrow.next(stream)` / `Arrow.into_table(db, name, stream)` / `Arrow.close(stream)` | In-memory affine `Arrow.Stream` helpers (2,048 rows per batch). |

Arrow IPC supports V4 and V5 IPC streams and IPC files (`ARROW1` magic + footer) interoperable with `pyarrow.ipc.open_stream`, `pyarrow.ipc.new_stream`, `pyarrow.ipc.open_file`, and `pyarrow.ipc.new_file`. All scalar, logical (`Date32`, `Timestamp`, `Decimal128`), nested (`List`, `Struct`, `Map`), and dictionary-encoded arrays (including replacements and deltas) are supported with `< 2 GiB` bounds checking.

## Benchmarks

Run the self-contained benchmark harness with `make -j1 benchmark` ([tests/benchmark.bend](tests/benchmark.bend)):

| Workload | Throughput (native `clang-23`) | Artifact size |
| --- | --- | --- |
| Parquet Uncompressed R/W (200 rows) | 526 ops/s (10 ops / 19 ms) | 8,296 B |
| Parquet Snappy R/W (200 rows) | 344 ops/s (10 ops / 29 ms) | 2,215 B |
| Parquet GZIP R/W (200 rows) | 384 ops/s (5 ops / 13 ms) | 1,447 B |
| Parquet ZSTD R/W (200 rows) | 357 ops/s (5 ops / 14 ms) | 1,846 B |
| Arrow IPC Stream R/W (200 rows) | 500 ops/s (20 ops / 40 ms) | 8,712 B |
| Arrow IPC File R/W (200 rows) | 400 ops/s (20 ops / 50 ms) | 9,158 B |
| SQL `WITH` + `INNER JOIN` + `GROUP BY` + `HAVING` (200 rows) | 1,923 ops/s (25 ops / 13 ms) | — |
| WAL `BDB4` `fsync` commits (30 incremental txns) | 3,333 ops/s (30 ops / 9 ms) | 2,142 B |
| WAL `VACUUM` `BDB5` compaction (30 txns → 1 frame) | < 1 ms | 819 B |

*Measured on Linux x86_64 with Bend 2.0.40 (`CC=clang-23`, native C backend).*

## Error codes

Fallible operations return `Fail{(code, message)}` using POSIX errno values, exposed as named constants and formatted by `T.err_name(code)` in [src/table.bend](src/table.bend):

| Code | Constant | Meaning |
| --- | --- | --- |
| `2` (`ENOENT`) | `T.err_noent()` | File or directory does not exist. |
| `5` (`EIO`) | `T.err_io()` | Interrupted database append, `fsync`/`rename` failure, or low-level I/O error. |
| `9` (`EBADF`) | `T.err_badf()` | Database connection has already been closed. |
| `11` (`EAGAIN`) | `T.err_again()` | Transaction commit conflict against a newer revision. |
| `13` (`EACCES`) | `T.err_acces()` | Permission denied (e.g., writing or running `VACUUM` on a read-only `.benddb`). |
| `17` (`EEXIST`) | `T.err_exist()` | Output file already exists (writers open exclusively). |
| `22` (`EINVAL`) | `T.err_inval()` | SQL syntax/type/schema/constraint error, `VACUUM` inside a transaction, invalid cast, malformed IPC/Parquet/UTF-8 input, or unsupported feature. |
| `30` (`EROFS`) | `T.err_rofs()` | Read-only filesystem. |
| `75` (`EOVERFLOW`) | `T.err_overflow()` | File, stream, scan, or revision limit exceeded (`>= 2 GiB`). |
| `115` (`EINPROGRESS`) | `T.err_inprogress()` | Commit outcome could not be confirmed; retry `COMMIT` on the same connection. |

## Verification

- **Zero `@unsafe` & proof checks:** Every pure `src/*.bend` module (33 modules) plus `tests/fuzz.bend` exits 0 with `ALL PROOFS CHECK` under `bend <file> --check-only`, and `package.bend` compiles cleanly to JS (`bend package.bend -o /tmp/pkg.mjs`).
- **Native test suite (`ulimit -s 8192` & `4096` headroom):** `make -j1 test` runs SQL, bindings, database sessions/constraints, Parquet, Arrow IPC, exchange, and WAL recovery tests plus `examples/roundtrip.bend`. Native builds run sequentially (`-j1`) to bound compiler memory.
- **Deterministic fuzz & property suite:** `make -j1 test-fuzz` runs [tests/fuzz.bend](tests/fuzz.bend) over malformed, truncated, boundary, and seeded random inputs across Snappy/GZIP/ZSTD, Arrow IPC stream+file, Parquet/Thrift/Dremel, SQL, and `store_codec` WAL decoding.
- **Multi-process concurrent WAL test:** `make -j1 test-mp-wal` runs [tests/multiprocess_wal.bend](tests/multiprocess_wal.bend), spawning separate OS processes contending concurrently on the same `.benddb` via `flock` and verifying zero corruption or lost commits across 45 transactions and `VACUUM`.
- **Native-vs-JS codec parity:** Compile `tests/ipc_interop.bend` to native (`build/ipc-interop`) and JavaScript (`build/ipc-interop.mjs`) and verify byte-for-byte identical IPC and Parquet output across all 10 fixtures in `tests/fixtures/`.
- **PyArrow interoperability:** `make test-interop PYTHON=/path/to/python` (or `uv run --with pyarrow python3 tests/ipc_interop.py ./build/ipc-interop` and via `node tests/ipc_interop.mjs build/ipc-interop.mjs`) verifies end-to-end Arrow IPC stream/file and Parquet codec/type compatibility against PyArrow.

GitHub Actions ([.github/workflows/ci.yml](.github/workflows/ci.yml)) runs all of these checks on every pull request and push to `main`.

## 1.0.0 Stability & Compatibility Policy

Starting with `1.0.0` (`cameron-lyons-bend-arrow@1.0.0.0`), `bend-arrow` follows [Semantic Versioning 2.0.0](https://semver.org/spec/v2.0.0.html):

- **Public API stability:** All modules exported from [package.bend](package.bend) (`Arrow`, `DB`, `Parquet`, `SQL`, `Table`, `Store`, `StoreCodec`, `Catalog`, `CatalogMeta`, `PosixStore`), their exported types, function signatures, and POSIX errno conventions (`T.err_*`) remain backwards-compatible across all `1.x` releases.
- **On-disk `.benddb` compatibility:** `1.x` releases will continue reading legacy `BDB1`/`BDB2`/`BDB3` files as well as `BDB4` incremental WAL logs and `BDB5` checkpoints without requiring offline migrations.
- **Pure-core guarantee:** All pure columnar, codec, SQL, catalog, and WAL-framing modules will remain free of `@unsafe` and free of foreign C effects (`--check-only` `ALL PROOFS CHECK`).

## License and acknowledgements

Licensed under the [MIT License](LICENSE) (`SPDX-License-Identifier: MIT`).

This library implements readers and writers for the public [Apache Arrow IPC](https://arrow.apache.org/docs/format/Columnar.html#serialization-and-interprocess-communication-ipc) and [Apache Parquet](https://github.com/apache/parquet-format) format specifications. Earlier prototypes wrapped DuckDB and the Arrow C Data Interface before being rewritten in Bend; no third-party C or database library code is distributed in this repository.
