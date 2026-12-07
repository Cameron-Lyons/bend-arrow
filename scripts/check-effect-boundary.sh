#!/bin/sh
# Enforce the isolated POSIX durability boundary:
#   - only src/posix_store.bend may import ./effs/
#   - only src/store.bend may import posix_store among src/
# Matches the effectful --check-only skip set in .github/workflows/ci.yml
# (posix_store, store, db, arrow, parquet).
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$root"

fail=0

effs_bad=$(grep -rn 'import[[:space:]]*"./effs/' src --include='*.bend' \
  | grep -v '^src/posix_store\.bend:' || true)
if [ -n "$effs_bad" ]; then
  printf '%s\n' \
    "Effect boundary violated: only src/posix_store.bend may import ./effs/." \
    "Move the FFI import into posix_store.bend (or drop it)." \
    "$effs_bad" >&2
  fail=1
fi

posix_bad=$(grep -rn 'import[[:space:]]*\./posix_store\.bend' src --include='*.bend' \
  | grep -v '^src/store\.bend:' || true)
if [ -n "$posix_bad" ]; then
  printf '%s\n' \
    "Effect boundary violated: only src/store.bend may import ./posix_store.bend." \
    "Call durability through Store/DB APIs instead of importing PosixStore." \
    "$posix_bad" >&2
  fail=1
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi

echo "Effect boundary OK: FFI only in posix_store.bend; PosixStore only imported by store.bend"
