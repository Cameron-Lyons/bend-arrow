# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Note: BendHub package versions use Bend 2's four-part format (`cameron-lyons-bend-arrow@1.0.0.0`).

## [1.0.0] - 2026-12-05

### Added
- **Parquet compression codecs — pure Bend read & write (`src/parquet_snappy.bend`, `src/parquet_gzip.bend`, `src/parquet_zstd.bend`, `src/parquet_read.bend`, `src/parquet_write.bend`, `src/parquet.bend`):**
  - Added pure-Bend GZIP (RFC 1952 + DEFLATE RFC 1951), ZSTD (RFC 8878), and Snappy compression and decompression for Parquet data pages.
  - Added `Parquet.Codec` (`Uncompressed{}`, `Snappy{}`, `Gzip{}`, `Zstd{}`), `Parquet.write_table_with(table, path, codec)`, and `Parquet.write_bytes_with(table, codec)`.
- **Logical & nested Arrow/Parquet types (`src/table.bend`, `src/table_validate.bend`, `src/ipc_array.bend`, `src/ipc_read.bend`, `src/ipc_write.bend`, `src/parquet_dremel.bend`, `src/parquet_read.bend`, `src/parquet_write.bend`):**
  - Added `DATE` (`Date32`), `TIMESTAMP` (`Second`/`Millisecond`/`Microsecond`/`Nanosecond`, optional timezone), `DECIMAL(precision, scale)` (`Decimal128`), `LIST<T>`, `STRUCT<...>`, and `MAP<K, V>` across `Table`, Arrow IPC, and Parquet (full Dremel repetition/definition level shredding and reassembly).
- **Arrow IPC File format & streaming I/O (`src/arrow.bend`, `src/parquet.bend`, `src/ipc_read.bend`, `src/ipc_write.bend`, `src/parquet_read.bend`, `src/parquet_write.bend`):**
  - Added Arrow IPC random-access File format (`.arrow`/`.feather`) via `Arrow.read_file_table`, `Arrow.write_file_table`, `Arrow.read_file`, and `Arrow.write_file`.
  - Added incremental streaming writers and readers: `Arrow.open_writer`, `Arrow.open_file_writer`, `Arrow.write_batch`, `Arrow.finish_writer`, `Arrow.open_reader`, `Arrow.reader_schema`, `Arrow.next_batch`, `Arrow.close_reader`, plus `Parquet.open_writer`, `Parquet.write_row_group`, `Parquet.finish_writer`, `Parquet.open_reader`, `Parquet.row_group_count`, `Parquet.reader_schema`, `Parquet.read_row_group`, and `Parquet.close_reader`.
- **Crash-safe incremental WAL `.benddb` with native POSIX durability (`src/posix_store.bend`, `src/effs/posix_store.{c,js}`, `src/store_codec.bend`, `src/store.bend`, `src/db.bend`):**
  - Replaced shell-outs (`mv`/`rm`) with portable Linux/macOS POSIX FFI (`fsync`, `fsync_dir`, atomic `rename`, `unlink`, and non-blocking `flock` with backoff on `<path>.lock`) strictly isolated in `src/posix_store.bend` + `src/effs/posix_store.c`, paired with a Node/Bun JS twin in `src/effs/posix_store.js`.
  - Split pure WAL/checkpoint framing into `src/store_codec.bend` (verified with `--check-only` `ALL PROOFS CHECK`).
  - Added `BDB4` incremental WAL delta frames (`CREATE TABLE`, `DROP TABLE`, `INSERT`, `UPDATE`, `DELETE`) appending O(delta) bytes per transaction with `fsync` on every commit and `flock` serializing multi-process writers.
  - Added `BDB5` compact checkpoints for `VACUUM` / `DB.vacuum` (acquires the lock, writes + `fsync`s a sibling temp file, atomically `rename`s it into place, and `fsync`s the parent directory) while preserving backwards-compatible loading of legacy `BDB1`/`BDB2`/`BDB3` files.
- **Full SQL engine & schema constraints (`src/sql_lexer.bend`, `src/sql_parse.bend`, `src/sql_eval.bend`, `src/sql_where.bend`, `src/sql_order.bend`, `src/sql_group.bend`, `src/sql.bend`, `src/catalog_meta.bend`, `src/catalog_rows.bend`, `src/catalog.bend`):**
  - Added `INNER JOIN` and `LEFT [OUTER] JOIN` (chained joins, self-joins, table aliases, qualified `table.col` / `alias.*`, ambiguity rejection, and `NULL`-padding on unmatched rows).
  - Added `HAVING` filtering on grouped aggregates, non-recursive `WITH` CTEs (including column renaming and shadowing), derived tables (`FROM (SELECT ...) AS sub`), `[NOT] IN (SELECT ...)`, uncorrelated and correlated `[NOT] EXISTS (SELECT ...)` and scalar subqueries.
  - Added searched and simple `CASE ... WHEN ... THEN ... [ELSE ...] END`, `[NOT] LIKE` and `[NOT] ILIKE` (with `%`, `_`, optional `ESCAPE`), `[NOT] IN (v1, v2, ...)`, `[NOT] BETWEEN a AND b`, and prefix `NOT`.
  - Added `CREATE [TEMP] TABLE` constraints (`PRIMARY KEY`, composite `PRIMARY KEY`, `NOT NULL`, `UNIQUE`, composite `UNIQUE`, `DEFAULT <literal>`), column-list `INSERT INTO t(cols) ...`, `DEFAULT` keyword in `INSERT`/`UPDATE`, full constraint enforcement on `INSERT`/`UPDATE` with `EINVAL` on violation, and persistence of constraints/defaults across reopen and `VACUUM`.
- **Adversarial fuzzing, multi-process concurrency test, benchmarks & CI (`tests/fuzz.bend`, `tests/multiprocess_wal.bend`, `tests/benchmark.bend`, `Makefile`, `.github/workflows/ci.yml`):**
  - Added deterministic pure fuzz/property suite (`tests/fuzz.bend`, passes `--check-only` `ALL PROOFS CHECK`) exercising Snappy/GZIP/ZSTD, Arrow IPC stream+file, Parquet/Thrift/Dremel, SQL lexer/parser/query, and `store_codec` WAL decoding.
  - Added real multi-process OS concurrent WAL writer test (`tests/multiprocess_wal.bend`) spawning separate OS processes contending on the same `.benddb` via `flock` with zero lost commits or corruption.
  - Added benchmark harness (`tests/benchmark.bend`) measuring Parquet codecs, Arrow IPC stream/file, SQL join/aggregation queries, and `BDB4` WAL `fsync` commit / `VACUUM` throughput.
  - Updated CI to verify zero `@unsafe` repo-wide, `--check-only` (`ALL PROOFS CHECK`) across all 33 pure `src/*.bend` modules plus `tests/fuzz.bend`, `ulimit -s 8192` native test + fuzz + multi-process WAL suites, Node `.mjs` parity, and PyArrow interoperability.

## [0.2.0] - 2026-12-05

### Added
- **`.benddb` log compaction & `VACUUM` (`src/store.bend`, `src/db.bend`, `src/sql_lexer.bend`):**
  - Added `BDB3` checkpoint frame format (FNV-1a checksummed, strictly monotonic revision) and `Store.compact(path, entries)` / `Store.compact_at(path, rev, entries)` writing a single compacted snapshot to an exclusively created sibling temp file (`<path>.compact.<hex>`) and atomically replacing `<path>` via `mv -f --` with `rm -f --` cleanup on error (documenting Bend 2.0.40's lack of `File.sync` / `File.rename` / `File.remove`).
  - Exposed `DB.vacuum(db)` and SQL `VACUUM` in `DB.exec(db, "VACUUM")`, updating the connection session under the channel lock while preserving temporary tables, rejecting execution inside active transactions (`EINVAL`) and on read-only databases (`EACCES`/`EROFS`), and treating `:memory:` as a clean no-op.
- **Ergonomic `Table` constructors, accessors & error constants (`src/table.bend`):**
  - Added 64-bit signed/unsigned helpers (`int64_from_i32`, `int64_from_u32`, `int64_neg_u32`, `int64_parts`, `uint64_from_u32`, `uint64_parts`), exact bit-level IEEE-754 helpers (`double_from_u32`, `double_from_i32`, `double_from_f32`, `double_bits`, `double_parts`, `float_bits`), and cell constructors (`cell_null`, `cell_bool`, `cell_i32`, `cell_i64`, `cell_u32`, `cell_u64`, `cell_f32`, `cell_f64`, `cell_text`, `cell_blob`).
  - Added named POSIX error constants (`err_noent`, `err_io`, `err_badf`, `err_again`, `err_acces`, `err_exist`, `err_inval`, `err_rofs`, `err_overflow`, `err_inprogress`) and `err_name(code)` formatter, used consistently across `src/`.
- **SQL comments, scientific notation & numeric literal polish (`src/sql_lexer.bend`, `src/sql_real.bend`, `src/sql_parse.bend`, `src/sql_where.bend`):**
  - Added `-- ...` single-line comments and `/* ... */` block comments (rejecting unterminated `/*` cleanly and preserving comment-like text inside `'...'` and `"..."`).
  - Added scientific notation (`1e5`, `1E5`, `1.5e-3`, `2.5E+4`), leading/trailing dot decimals (`.5`, `1.`), and unary `+` (`+1`, `+1.5`, `+1e3`) across `SELECT`, `WHERE`, `VALUES`, `INSERT`, and `UPDATE`, with bit-exact IEEE-754 binary64 and binary32 round-to-nearest-ties-to-even and clean rejection of malformed exponents (`1e`, `1e+`, `1e-`) and finite overflow (`1e400`, `1e40::FLOAT`).
- **Full `CREATE [TEMP] TABLE` column types (`src/catalog.bend`, `src/catalog_rows.bend`, `src/sql_values.bend`, `src/sql_parse.bend`):**
  - Supported all 13 Bend-Arrow types and common SQL aliases directly in `CREATE [TEMP] TABLE` and `::TYPE` casts: `TINYINT`, `SMALLINT`, `INT`/`INTEGER`, `BIGINT`, `UTINYINT`, `USMALLINT`, `UINTEGER`/`UINT`, `UBIGINT`, `FLOAT`/`REAL`, `DOUBLE`, `VARCHAR`/`TEXT`, `BOOLEAN`/`BOOL`, and `BLOB`/`BYTEA`.
  - Added schema-aware uncast numeric literal parsing in `INSERT INTO ... VALUES (...)` and `UPDATE ... SET ...` plus lossless unsigned integer widening (`UTINYINT` -> `USMALLINT` -> `UINTEGER` -> `UBIGINT`), round-tripping seamlessly through `.benddb`, Arrow IPC, and Parquet.

## [0.1.0] - 2026-12-05

### Added
- **Pure-Bend SQL engine (`src/sql.bend`):** `SELECT` projections, aliases, `*`, `COUNT(*)`, `COUNT(column)`, `SUM(column)` (128-bit intermediate accumulation), `WHERE` with `AND`/`OR` precedence and parentheses, `GROUP BY`, `ORDER BY` (`ASC`/`DESC`, nulls last, IEEE total-order `NaN` semantics), `VALUES`, `range(n)` (capped at 1,048,576 rows), `read_parquet('path')`, and `::TYPE` casts including `TINYINT`, `SMALLINT`, `NULL::BLOB`, and typed literals in `VALUES` and `WHERE`.
- **Database connection & transactional log (`src/db.bend`, `src/catalog.bend`, `src/store.bend`):** `DB.memory()`, `DB.open(":memory:")`, `DB.open(path)` with read-only fallback on `EACCES`/`EROFS`, `DB.query` with persisted snapshot refresh, `DB.exec` (`CREATE [TEMP] TABLE`, `CREATE TABLE ... AS SELECT`, `INSERT INTO ... VALUES/SELECT`, `UPDATE`, `DELETE`, `DROP TABLE [IF EXISTS]`, `BEGIN`, `COMMIT`, `ROLLBACK`), `DB.register`, `DB.close`, snapshot isolation, optimistic conflict detection, FNV-1a framed append-only storage, and uncertain-commit recovery (error `115`).
- **Apache Arrow IPC streaming codec & API (`src/arrow.bend`, `src/ipc_read.bend`, `src/ipc_write.bend`):** little-endian uncompressed V4/V5 IPC stream reader and V5 writer, flat scalar types, dictionary expansion/deltas/replacements, required-field dictionary null enforcement, compliant zero-length `{offset: 0, length: 0}` buffer support, 2 GiB writer overflow guards, and table/stream helpers (`Arrow.read_table`, `Arrow.write_table`, `Arrow.from_table`, `Arrow.to_table`, `Arrow.schema`, `Arrow.query`, `Arrow.next`, `Arrow.into_table`, `Arrow.read`, `Arrow.write`, `Arrow.close`).
- **Apache Parquet codec & API (`src/parquet.bend`, `src/parquet_read.bend`, `src/parquet_write.bend`):** V1/V2 data page reader and V1 writer, PLAIN/dictionary/RLE-boolean encodings, Snappy decompression, CRC-32 page checksum verification, Thrift Compact `list<bool>` decoding and unknown MAP/UUID skipping, `dictionary_page_offset == 0` handling, encrypted file rejection, and `Parquet.read_table`, `Parquet.write_table`, `Parquet.read`, `Parquet.read_arrow`, `Parquet.write`, `Parquet.scan`.
- **Termination & packaging:** zero `@unsafe` definitions across all `src/*.bend` modules (`bend package.bend --check-only` passes `ALL PROOFS CHECK`), root `package.bend` entrypoint, and SPDX MIT licensing (`LICENSE` and `src/LICENSE`).
- **CI & verification:** GitHub Actions workflow covering `--check-only` proof verification, native `make test`, native-vs-JS `.mjs` fixture parity (`tests/ipc_interop.mjs`), and PyArrow interoperability (`make test-interop`).
