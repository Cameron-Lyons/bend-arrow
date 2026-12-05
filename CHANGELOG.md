# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Note: BendHub package versions use Bend 2's four-part format (`cameron-lyons-bend-arrow@0.1.0.0`).

## [0.1.0] - 2026-12-05

### Added
- **Pure-Bend SQL engine (`src/sql.bend`):** `SELECT` projections, aliases, `*`, `COUNT(*)`, `COUNT(column)`, `SUM(column)` (128-bit intermediate accumulation), `WHERE` with `AND`/`OR` precedence and parentheses, `GROUP BY`, `ORDER BY` (`ASC`/`DESC`, nulls last, IEEE total-order `NaN` semantics), `VALUES`, `range(n)` (capped at 1,048,576 rows), `read_parquet('path')`, and `::TYPE` casts including `TINYINT`, `SMALLINT`, `NULL::BLOB`, and typed literals in `VALUES` and `WHERE`.
- **Database connection & transactional log (`src/db.bend`, `src/catalog.bend`, `src/store.bend`):** `DB.memory()`, `DB.open(":memory:")`, `DB.open(path)` with read-only fallback on `EACCES`/`EROFS`, `DB.query` with persisted snapshot refresh, `DB.exec` (`CREATE [TEMP] TABLE`, `CREATE TABLE ... AS SELECT`, `INSERT INTO ... VALUES/SELECT`, `UPDATE`, `DELETE`, `DROP TABLE [IF EXISTS]`, `BEGIN`, `COMMIT`, `ROLLBACK`), `DB.register`, `DB.close`, snapshot isolation, optimistic conflict detection, FNV-1a framed append-only storage, and uncertain-commit recovery (error `115`).
- **Apache Arrow IPC streaming codec & API (`src/arrow.bend`, `src/ipc_read.bend`, `src/ipc_write.bend`):** little-endian uncompressed V4/V5 IPC stream reader and V5 writer, flat scalar types, dictionary expansion/deltas/replacements, required-field dictionary null enforcement, compliant zero-length `{offset: 0, length: 0}` buffer support, 2 GiB writer overflow guards, and table/stream helpers (`Arrow.read_table`, `Arrow.write_table`, `Arrow.from_table`, `Arrow.to_table`, `Arrow.schema`, `Arrow.query`, `Arrow.next`, `Arrow.into_table`, `Arrow.read`, `Arrow.write`, `Arrow.close`).
- **Apache Parquet codec & API (`src/parquet.bend`, `src/parquet_read.bend`, `src/parquet_write.bend`):** V1/V2 data page reader and V1 writer, PLAIN/dictionary/RLE-boolean encodings, Snappy decompression, CRC-32 page checksum verification, Thrift Compact `list<bool>` decoding and unknown MAP/UUID skipping, `dictionary_page_offset == 0` handling, encrypted file rejection, and `Parquet.read_table`, `Parquet.write_table`, `Parquet.read`, `Parquet.read_arrow`, `Parquet.write`, `Parquet.scan`.
- **Termination & packaging:** zero `@unsafe` definitions across all `src/*.bend` modules (`bend package.bend --check-only` passes `ALL PROOFS CHECK`), root `package.bend` entrypoint, and SPDX MIT licensing (`LICENSE` and `src/LICENSE`).
- **CI & verification:** GitHub Actions workflow covering `--check-only` proof verification, native `make test`, native-vs-JS `.mjs` fixture parity (`tests/ipc_interop.mjs`), and PyArrow interoperability (`make test-interop`).
