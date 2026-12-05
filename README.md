# bend-arrow

Query tables, read and write Parquet, and exchange Apache Arrow IPC streams in Bend. The library, example, and tests are written in Bend 2.0.40 with zero `@unsafe` definitions (`ALL PROOFS CHECK`). They use only the Bend standard library for byte I/O and channels; the build requires no database installation, network downloads, or project-specific native effects.

## Using bend-arrow

### From BendHub

BendHub package versions use Bend 2's four-part format (`0.1.0.0`, corresponding to Git release `v0.1.0`):

```python
import Base
import cameron-lyons-bend-arrow@0.1.0.0/src/db.bend as DB
import cameron-lyons-bend-arrow@0.1.0.0/src/table.bend as T
import cameron-lyons-bend-arrow@0.1.0.0/src/parquet.bend as Parquet
import cameron-lyons-bend-arrow@0.1.0.0/src/arrow.bend as Arrow
```

The root entrypoint [package.bend](package.bend) imports every public module (`src/arrow.bend`, `src/db.bend`, `src/parquet.bend`, `src/sql.bend`, `src/table.bend`, `src/store.bend`, `src/catalog.bend`) and ships MIT license files beside both the root and `src/` modules.

### Run the example

From the repository root, use a fresh output path:

```sh
bend examples/roundtrip.bend "/tmp/scores.parquet"
```

The example writes four rows, reads the file through a SQL filter, transfers the result into a temporary table, and prints `Score total: 19`. The file is ordinary Parquet and can be opened by other Parquet readers. Writers create files exclusively and report an error if the path already exists.

To compile and test with Bend's native backend, use Make and the C toolchain required by Bend itself:

```sh
make
./build/roundtrip /tmp/native-scores.parquet
make test
```

## Querying tables

Import [src/db.bend](src/db.bend) as `DB` for the connection API and [src/table.bend](src/table.bend) as `T` for the table, column, and cell constructors. The query engine and append-only on-disk database format are implemented entirely in Bend.

| Operation | Behavior |
| --- | --- |
| `DB.memory()` or `DB.open(":memory:")` | Create an isolated in-memory database. |
| `DB.open(path)` | Open or create a Bend database file. Falls back to read-only access on `EACCES`/`EROFS` so `DB.query` succeeds while persistent writes fail cleanly. |
| `DB.query(db, sql)` | Refresh committed state (outside a transaction), persist the refreshed snapshot in the connection, and return a `T.Table` of ordered column definitions and typed rows. |
| `DB.exec(db, sql)` | Execute statements, including `CREATE [TEMP] TABLE`, `CREATE [TEMP] TABLE … AS SELECT`, `INSERT INTO … VALUES`, `INSERT INTO … SELECT`, `UPDATE`, `DELETE`, `DROP TABLE [IF EXISTS]`, `BEGIN`, `COMMIT`, and `ROLLBACK`. |
| `DB.register(db, name, table)` | Add a connection-local temporary table. A name collision, unsupported column type, or row that disagrees with the schema returns an error. |
| `DB.close(db)` | Close the session and discard any uncommitted transaction. |

The `SELECT` evaluator supports column names, aliases, literals, `*` (requiring a `FROM` clause), `COUNT(*)`, `COUNT(column)` for non-null values, and `SUM(column)` for signed or unsigned integers up to 64 bits (accumulated in 128 bits; the final sum must fit a signed `BIGINT`). Sources include named tables, `(VALUES …) AS t(columns)`, `range(n)` (capped at `1,048,576` rows), and `read_parquet('path')`. A `WHERE` clause compares a column with a literal (optionally cast with `::TYPE`) or checks `IS [NOT] NULL`, with `AND`, `OR`, and parentheses (`AND` binds more tightly than `OR`). Group by one or more input columns and order by one or more output columns (`ASC` or `DESC`, with `NULL` sorting last in either direction). Unsupported SQL syntax returns an error.

Identifiers can be double-quoted and strings single-quoted; double the matching quote to embed one. Explicit `CREATE TABLE` column declarations accept `INT`/`INTEGER`, `BIGINT`, `VARCHAR`, and `BOOLEAN`. Use `CREATE [TEMP] TABLE … AS SELECT …` to derive a schema from a query (duplicate column names are rejected case-insensitively). `::TYPE` casts are supported in `SELECT`, `VALUES`, `WHERE`, and `UPDATE SET`—including `::TINYINT`, `::SMALLINT`, `::INTEGER`/`::INT`, `::BIGINT`, unsigned integer types, `::FLOAT`, `::DOUBLE`, `::VARCHAR`, `::BOOLEAN`, and `NULL::BLOB`. A bare `NULL` result defaults to `INTEGER` unless a cast or insert target supplies its type. `INSERT INTO … SELECT` matches columns by position and accepts lossless signed integer widening (`TINYINT` → `SMALLINT` → `INTEGER` → `BIGINT`).

```sql
SELECT region, sum(amount) AS total
FROM read_parquet('sales.parquet')
GROUP BY region
ORDER BY total DESC
```

Use `UPDATE table SET a = b, b = a WHERE …` to change matching rows; each assignment reads from the pre-update row. `DELETE FROM table WHERE …` removes matching rows. Omitting `WHERE` applies either command to every row, and both participate in transactions.

### Floating-point `NaN` comparison semantics

For `FLOAT` and `DOUBLE` values, SQL comparisons (`WHERE`), grouping (`GROUP BY`), and sorting (`ORDER BY`) use a total order:

- `-0.0` and `+0.0` compare equal (`EQ`).
- `NaN` compares equal to `NaN` (`EQ`) and strictly greater than `+Inf` (`GT`) and all finite numbers.
- In `ORDER BY`, `NaN` sorts after `+Inf` in `ASC` order (and first in `DESC` order), while `NULL` always sorts last in both `ASC` and `DESC`.

### Transactions and persistence

File-backed connections refresh committed data before each statement outside a transaction, including statements in the same `DB.exec` call. A transaction reads a snapshot. A competing commit against the same revision returns error `11` (conflict) and ends the losing transaction. If a write succeeds but its confirmation cannot be read, the connection reports error `115`; retry `COMMIT` on that connection to resolve the original write. Temporary tables stay local to their connection. The store appends full catalog snapshots, so group related writes in a transaction to avoid serializing a snapshot for every statement.

## Parquet and Arrow

| Operation | Behavior |
| --- | --- |
| `Parquet.read_table(path)` / `Parquet.write_table(table, path)` | Read or write a `T.Table` directly. |
| `Parquet.scan(path)` | Quote one literal file path for a SQL `FROM` clause. |
| `Parquet.read(db, path)` / `Parquet.read_arrow(db, path)` | Read through a connection into a `T.Table` or `Arrow.Stream`. |
| `Parquet.write(db, query, path)` | Write a `SELECT` result to Parquet. |
| `Arrow.read_table(path)` / `Arrow.write_table(table, path)` | Read or write an Arrow IPC stream directly as a `T.Table`. |
| `Arrow.from_table(table)` / `Arrow.to_table(stream)` | Wrap a `T.Table` into an affine `Arrow.Stream` or unwrap it back to a `T.Table`. |
| `Arrow.schema(stream)` | Inspect a stream's columns without consuming it, returning `(stream, List<&2, T.Column>)`. |
| `Arrow.query(db, sql)` | Return an affine stream owning a materialized query result (usable after the source connection closes). |
| `Arrow.next(stream)` | Return `End{}` or `Next{batch, rest}`, with up to 2,048 rows per batch. |
| `Arrow.into_table(db, name, stream)` / `Arrow.close(stream)` | Consume the remaining rows as a temporary table or release them. |
| `Arrow.write(stream, path)` / `Arrow.read(path)` | Exchange standard Arrow IPC streaming-format files as streams. |

Operations that perform I/O return `IO(Result<…>)`. Use `IO.try` to stop on failure or match on `Fail{(code, message)}` to handle one. See [examples/roundtrip.bend](examples/roundtrip.bend).

Both codecs support flat nullable booleans, signed and unsigned integers of 8, 16, 32, and 64 bits, 32- and 64-bit floating point, UTF-8 strings, and binary data. A 64-bit cell stores its high and low 32-bit words. Table constructors also include 128-bit integer cells (`HUGEINT`/`UHUGEINT`), which are outside the supported interchange profile.

The Parquet writer emits an uncompressed file with PLAIN data pages (version 1) and RLE/bit-packed hybrid definition levels. The reader handles multiple row groups and pages, required and optional fields, `dictionary_page_offset == 0`, and both data page versions 1 and 2. It reads PLAIN and dictionary-encoded values, RLE-encoded booleans, and uncompressed or Snappy-compressed pages, verifies CRC-32 page checksums when present, skips unknown Thrift Compact `MAP` and `UUID` metadata fields, and rejects encrypted Parquet files. Nested schemas and other compression codecs are outside this profile. The Parquet and IPC file APIs materialize their input and support streams/files smaller than 2 GiB.

Arrow interchange reads little-endian, uncompressed V4 and V5 IPC **streams** and writes V5. PyArrow callers can use `pyarrow.ipc.open_stream` and `pyarrow.ipc.new_stream`. The reader combines incoming record batches (including zero-row batches), accepts compliant zero-length `{offset: 0, length: 0}` buffers, expands dictionary arrays of the supported scalar types (including replacements and deltas), enforces non-nullability on referenced dictionary entries, and validates application metadata while discarding it from `T.Table`. The writer emits plain arrays with `< 2 GiB` offset/size guards. Nested types, extension types, and IPC file-format containers are outside this API.

## Error codes

Fallible operations return `Fail{(code, message)}` using POSIX errno values:

| Code | Meaning |
| --- | --- |
| `2` (`ENOENT`) | File or directory does not exist. |
| `5` (`EIO`) | Interrupted database append or low-level I/O error. |
| `9` (`EBADF`) | Database connection has already been closed. |
| `11` (`EAGAIN`) | Transaction commit conflict against a newer revision. |
| `13` (`EACCES`) | Permission denied (e.g., writing to a read-only `.benddb`). |
| `17` (`EEXIST`) | Output file already exists (writers open exclusively). |
| `22` (`EINVAL`) | SQL syntax/type/schema error, invalid cast, malformed IPC/Parquet/UTF-8 input, or unsupported feature. |
| `30` (`EROFS`) | Read-only filesystem. |
| `75` (`EOVERFLOW`) | File, stream, or scan limit exceeded (`>= 2 GiB`). |
| `115` (`EINPROGRESS`) | Commit outcome could not be confirmed; retry `COMMIT` on the same connection. |

## Verification

- **Proof & termination check:** `bend package.bend --check-only` (and `bend src/*.bend --check-only`) verifies all modules exit 0 with `ALL PROOFS CHECK`.
- **Native test suite:** `make test` runs the SQL, connection, transaction, concurrency, Parquet, IPC, exchange, and store recovery tests plus `examples/roundtrip.bend`. Native compilation runs sequentially to bound compiler memory use and has no Python dependency.
- **Native-vs-JS codec parity:** compile `tests/ipc_interop.bend` to both native (`build/ipc-interop`) and JavaScript (`build/ipc-interop.mjs`) and run `node tests/ipc_interop.mjs` against all fixtures in `tests/fixtures/` to confirm byte-for-byte identical IPC and Parquet output.
- **PyArrow interoperability:** install PyArrow in a Python environment and run `make test-interop PYTHON=/path/to/python` (or pass `node tests/ipc_interop.mjs build/ipc-interop.mjs` to `tests/ipc_interop.py`).

GitHub Actions runs termination checks, native tests, Node `.mjs` fixture parity, and PyArrow interoperability on every pull request and push to `main`.

## License and acknowledgements

Licensed under the [MIT License](LICENSE) (`SPDX-License-Identifier: MIT`).

This library implements readers and writers for the public [Apache Arrow IPC](https://arrow.apache.org/docs/format/Columnar.html#serialization-and-interprocess-communication-ipc) and [Apache Parquet](https://github.com/apache/parquet-format) format specifications. Earlier prototypes wrapped DuckDB and the Arrow C Data Interface before being rewritten in pure Bend; no third-party C or database code is distributed in this repository.
