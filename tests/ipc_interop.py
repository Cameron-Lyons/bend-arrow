#!/usr/bin/env python3
"""Optional PyArrow interoperability checks against a compiled Bend driver.

    bend tests/ipc_interop.bend -o build/ipc-interop
    python tests/ipc_interop.py build/ipc-interop

Requires PyArrow; the normal Bend test suite has no Python dependency. A JS
driver also works after compiling with -o build/ipc-interop.mjs:
python tests/ipc_interop.py node tests/ipc_interop.mjs build/ipc-interop.mjs
"""

import argparse
import datetime
import decimal
import math
from pathlib import Path
import struct
import subprocess
import tempfile

import pyarrow as pa
import pyarrow.compute as pc
import pyarrow.parquet as pq


ROOT = Path(__file__).resolve().parent.parent


def scalar_table():
    """Every supported flat physical type, including exact integer/float edges."""
    specs = [("bool", pa.bool_(), [False, True, None])]
    for width in (8, 16, 32, 64):
        for signed in (True, False):
            kind = getattr(pa, f"{'int' if signed else 'uint'}{width}")()
            low = -(1 << (width - 1)) if signed else 0
            high = (1 << (width - int(signed))) - 1
            specs.append((str(kind), kind, [low, high, 0, 1, None]))
    for kind, smallest in ((pa.float32(), 2.0**-149), (pa.float64(), 2.0**-1074)):
        specs.append((str(kind), kind, [0.0, -0.0, smallest, -smallest, 1.25,
                                       float("inf"), float("-inf"), float("nan"), None]))
    specs.extend([
        ("text ☃", pa.string(), ["", "☃🙃", "e\u0301", "a\0b", "quoted'\"", None]),
        ("binary", pa.binary(), [b"", b"\0\xff", bytes(range(256)), None]),
    ])
    fields = [pa.field(name, kind, metadata={b"test:bytes": b"\xff\0"})
              for name, kind, _ in specs]
    arrays = [pa.array([values[i % len(values)] for i in range(37)], type=kind)
              for _, kind, values in specs]
    return pa.Table.from_arrays(arrays, schema=pa.schema(fields, metadata={b"test": b"interop"}))


def logical_nested_table(include_arrow_only_ts=True):
    """Logical (date32, timestamp, decimal128) and nested (list, struct, map) types."""
    cols = {
        "d": pa.array([datetime.date(1970, 1, 1), datetime.date(2026, 12, 5),
                       datetime.date(1969, 12, 31), datetime.date(1900, 1, 1), None],
                      type=pa.date32()),
        "ts_ms": pa.array([0, 1700000000123, -1, -86400000, None],
                          type=pa.timestamp("ms", tz="UTC")),
        "ts_us": pa.array([0, 1700000000123456, -1, 42, None],
                          type=pa.timestamp("us")),
        "ts_ns": pa.array([0, 1700000000123456789, -1, 999, None],
                          type=pa.timestamp("ns", tz="UTC")),
        "dec10": pa.array([decimal.Decimal("123.45"), decimal.Decimal("-0.01"),
                           decimal.Decimal("0.00"), decimal.Decimal("-99999999.99"), None],
                          type=pa.decimal128(10, 2)),
        "dec38": pa.array([decimal.Decimal("123456789012345678901234567890.123456"),
                           decimal.Decimal("-1.000000"), decimal.Decimal("0.000000"),
                           decimal.Decimal("42.500000"), None],
                          type=pa.decimal128(38, 6)),
        "lst": pa.array([[1, None, 3], [], None, [42], [None]],
                        type=pa.list_(pa.field("item", pa.int32(), nullable=True))),
        "lst_nn": pa.array([[1, 2], [], None, [3], [4, 5, 6]],
                           type=pa.list_(pa.field("item", pa.int32(), nullable=False))),
        "lst2": pa.array([[[], [1, 2], None], [], None, [[3]], [[]]],
                         type=pa.list_(pa.field("item", pa.list_(pa.field("item", pa.int32()))))),
        "st": pa.array([{"a": 1, "b": "x"}, {"a": 2, "b": "y"}, None,
                        {"a": 3, "b": None}, {"a": -5, "b": ""}],
                       type=pa.struct([pa.field("a", pa.int32(), nullable=False),
                                       pa.field("b", pa.string(), nullable=True)])),
        "mp": pa.array([[("k1", 10), ("k2", None)], [], None, [("k3", 30)], [("a", -1)]],
                       type=pa.map_(pa.string(), pa.int32())),
        "mp_nn": pa.array([[("x", "y")], [], None, [("p", "q"), ("r", "s")], []],
                          type=pa.map_(pa.string(), pa.field("value", pa.string(), nullable=False))),
        "nested": pa.array([[{"k": [1, 2]}], [], None, [{"k": None}, None], [{"k": []}]],
                           type=pa.list_(pa.field("item", pa.struct([
                               pa.field("k", pa.list_(pa.field("item", pa.int32())))])))),
    }
    if include_arrow_only_ts:
        cols["ts_s"] = pa.array([0, 1700000000, -1, 86400, None], type=pa.timestamp("s"))
        cols["ts_tz"] = pa.array([0, 1700000000123456, -1, 42, None],
                                 type=pa.timestamp("us", tz="America/New_York"))
    return pa.table(cols)


def plain(table):
    arrays = [pc.cast(col, col.type.value_type) if pa.types.is_dictionary(col.type) else col
              for col in table.columns]
    return pa.Table.from_arrays(arrays, names=table.column_names)


def types_compatible(t1, t2):
    """Compare Arrow types ignoring List/Map internal child names (item vs element, entries vs key_value)."""
    if pa.types.is_list(t1) and pa.types.is_list(t2):
        return (t1.value_field.nullable == t2.value_field.nullable
                and types_compatible(t1.value_type, t2.value_type))
    if pa.types.is_struct(t1) and pa.types.is_struct(t2):
        if len(t1) != len(t2):
            return False
        return all(f1.name == f2.name and f1.nullable == f2.nullable and types_compatible(f1.type, f2.type)
                   for f1, f2 in zip(t1, t2))
    if pa.types.is_map(t1) and pa.types.is_map(t2):
        return (t1.item_field.nullable == t2.item_field.nullable
                and types_compatible(t1.key_type, t2.key_type)
                and types_compatible(t1.item_type, t2.item_type))
    return t1 == t2


def column_pylist(col):
    if pa.types.is_timestamp(col.type):
        return col.cast(pa.int64()).to_pylist()
    return col.to_pylist()


def equivalent(expected, actual, label, strict_schema=True):
    expected, actual = plain(expected), plain(actual)
    if strict_schema:
        if not expected.schema.equals(actual.schema, check_metadata=False):
            raise AssertionError(f"{label}: schema changed: {expected.schema} -> {actual.schema}")
    else:
        if expected.column_names != actual.column_names:
            raise AssertionError(f"{label}: column names changed: {expected.column_names} -> {actual.column_names}")
        for f1, f2 in zip(expected.schema, actual.schema):
            if not types_compatible(f1.type, f2.type):
                raise AssertionError(f"{label}: field {f1.name} type changed: {f1.type} -> {f2.type}")
    if expected.num_rows != actual.num_rows:
        raise AssertionError(f"{label}: row count changed")
    for field, want_col, got_col in zip(expected.schema, expected.columns, actual.columns):
        for row, (want, got) in enumerate(zip(column_pylist(want_col), column_pylist(got_col))):
            if pa.types.is_floating(field.type) and want is not None and got is not None:
                fmt = "<f" if pa.types.is_float32(field.type) else "<d"
                same = (math.isnan(want) and math.isnan(got)) or struct.pack(fmt, want) == struct.pack(fmt, got)
            else:
                same = want == got
            if not same:
                raise AssertionError(f"{label}: {field.name} row {row}: {want!r} != {got!r}")


def write_ipc(path, table, version, legacy=False):
    options = pa.ipc.IpcWriteOptions(metadata_version=version, use_legacy_format=legacy)
    with pa.ipc.new_stream(path, table.schema, options=options) as writer:
        # Include empty batches and non-byte-aligned slices of validity/boolean
        # buffers; each variable-width slice also starts at a nonzero offset.
        for batch in table.to_batches(max_chunksize=17):
            writer.write_batch(batch.slice(0, 0))
            split = min(7, batch.num_rows)
            writer.write_batch(batch.slice(0, split))
            writer.write_batch(batch.slice(split))


def write_ipc_file(path, table):
    with pa.ipc.new_file(path, table.schema) as writer:
        for batch in table.to_batches(max_chunksize=17):
            writer.write_batch(batch.slice(0, 0))
            split = min(7, batch.num_rows)
            writer.write_batch(batch.slice(0, split))
            writer.write_batch(batch.slice(split))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("driver", nargs="+", help="compiled Bend driver, optionally preceded by node")
    args = parser.parse_args()
    table = scalar_table()
    ln_arrow = logical_nested_table(include_arrow_only_ts=True)
    ln_parquet = logical_nested_table(include_arrow_only_ts=False)
    count = 0
    with tempfile.TemporaryDirectory(prefix="bend-arrow-interop-") as directory:
        work = Path(directory)

        def check(path, expected, format, codec="none", check_parquet=True, strict_schema=True):
            nonlocal count
            output = work / f"output-{count}"
            cmd = [*args.driver, format, str(path), str(output)]
            if codec != "none":
                cmd.append(codec)
            result = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=180)
            if result.returncode:
                raise RuntimeError(f"{path.name}: Bend exited {result.returncode}\n{result.stdout}{result.stderr}")
            with pa.ipc.open_stream(str(output) + ".arrows") as reader:
                equivalent(expected, reader.read_all(), f"{path.name} -> Bend IPC stream", strict_schema=strict_schema)
            with pa.ipc.open_file(str(output) + ".arrow") as reader:
                equivalent(expected, reader.read_all(), f"{path.name} -> Bend IPC file", strict_schema=strict_schema)
            if check_parquet:
                pq_path = str(output) + ".parquet"
                equivalent(expected, pq.read_table(pq_path), f"{path.name} -> Bend Parquet ({codec})", strict_schema=False)
                if expected.num_rows > 0:
                    want_comp = {"none": "UNCOMPRESSED", "snappy": "SNAPPY", "gzip": "GZIP", "zstd": "ZSTD"}[codec]
                    pf = pq.ParquetFile(pq_path)
                    got_comp = pf.metadata.row_group(0).column(0).compression
                    if got_comp != want_comp:
                        raise AssertionError(f"{path.name}: expected Parquet codec {want_comp}, got {got_comp}")
            count += 1

        # 1. Scalar Arrow IPC streams (V4 legacy, V4, V5) + IPC file (.arrow)
        for version, legacy in ((pa.ipc.MetadataVersion.V4, True),
                                (pa.ipc.MetadataVersion.V4, False),
                                (pa.ipc.MetadataVersion.V5, False)):
            for suffix, source in (("values", table), ("empty", table.slice(0, 0))):
                path = work / f"ipc-{version.name}-{legacy}-{suffix}.arrows"
                write_ipc(path, source, version, legacy)
                check(path, source, "ipc")

        for suffix, source in (("values", table), ("empty", table.slice(0, 0))):
            path = work / f"ipc-file-{suffix}.arrow"
            write_ipc_file(path, source)
            check(path, source, "ipc-file")

        # Null values may own nonempty payloads, including bytes that are not
        # UTF-8. Decoders must skip those spans and preserve subsequent values.
        offsets = pa.py_buffer(struct.pack("<iii", 0, 8192, 8194))
        payload = pa.py_buffer(b"\xff" * 8192 + b"ok")
        null_span = pa.Array.from_buffers(pa.string(), 2, [pa.py_buffer(b"\x02"), offsets, payload])
        source = pa.table({"null span": null_span})
        path = work / "null-payload.arrows"
        write_ipc(path, source, pa.ipc.MetadataVersion.V5)
        check(path, source, "ipc")

        dictionaries = []
        for column in table.columns:
            encoded = pc.dictionary_encode(column.combine_chunks())
            dictionaries.append(pa.DictionaryArray.from_arrays(encoded.indices.cast(pa.uint8()), encoded.dictionary))
        source = pa.Table.from_arrays(dictionaries, names=table.column_names)
        path = work / "scalar-dictionaries.arrows"
        write_ipc(path, source, pa.ipc.MetadataVersion.V5)
        check(path, source, "ipc")
        path_f = work / "scalar-dictionaries.arrow"
        write_ipc_file(path_f, source)
        check(path_f, source, "ipc-file")

        # 2. Parquet codecs (NONE, SNAPPY, GZIP, ZSTD) x V1/V2 x dictionary read + write
        for version in ("1.0", "2.0"):
            for compression, bend_codec in (("NONE", "none"), ("snappy", "snappy"), ("gzip", "gzip"), ("zstd", "zstd")):
                for dictionary in (False, True):
                    path = work / f"parquet-{version}-{compression}-{dictionary}.parquet"
                    pq.write_table(table, path, compression=compression, use_dictionary=dictionary,
                                   data_page_version=version, row_group_size=17,
                                   data_page_size=128, write_page_checksum=True)
                    check(path, table, "parquet", codec=bend_codec)

        # 3. Logical + Nested types (date32, timestamp, decimal128, list, struct, map) in Arrow IPC Stream & File
        for suffix, source in (("values", ln_arrow), ("empty", ln_arrow.slice(0, 0))):
            spath = work / f"logical-nested-{suffix}.arrows"
            write_ipc(spath, source, pa.ipc.MetadataVersion.V5)
            check(spath, source, "ipc", check_parquet=False)
            fpath = work / f"logical-nested-{suffix}.arrow"
            write_ipc_file(fpath, source)
            check(fpath, source, "ipc-file", check_parquet=False)

        # 4. Logical + Nested types in Parquet across ALL 4 codecs (NONE, SNAPPY, GZIP, ZSTD) & V1/V2
        for version in ("1.0", "2.0"):
            for compression, bend_codec in (("NONE", "none"), ("snappy", "snappy"), ("gzip", "gzip"), ("zstd", "zstd")):
                path = work / f"pq-nested-{version}-{compression}.parquet"
                pq.write_table(ln_parquet, path, compression=compression, use_dictionary=True,
                               data_page_version=version, row_group_size=2, store_schema=False)
                check(path, ln_parquet, "parquet", codec=bend_codec, strict_schema=False)

        # 5. Exercise writer batching across the 2,048-row boundary.
        large = pa.table({"i": pa.array(range(2051), type=pa.int32()),
                          "b": [None if i % 11 == 0 else i % 2 == 0 for i in range(2051)]})
        path = work / "multiple-batches.arrows"
        write_ipc(path, large, pa.ipc.MetadataVersion.V5)
        check(path, large, "ipc", codec="zstd")

        # 6. Checked-in binary fixtures
        for name in ("pyarrow-v5.arrows", "pyarrow-dictionaries.arrows",
                     "pyarrow-metadata.arrows", "pyarrow-legacy-v4.arrows"):
            path = ROOT / "tests" / "fixtures" / name
            with pa.ipc.open_stream(path) as reader:
                check(path, reader.read_all(), "ipc")

    print(f"PyArrow {pa.__version__}: {count} interoperability cases passed (IPC stream, IPC file, and Parquet NONE/SNAPPY/GZIP/ZSTD outputs)")


if __name__ == "__main__":
    main()
