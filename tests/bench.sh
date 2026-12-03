#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# A small benchmark: sqlite3 inserts, each in its own transaction, with
# and without the library. It prints the times; it checks nothing.
# Usage: tests/bench.sh [ROWS]
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
lib="$root/build/libnosync.so"
rows="${1:-2000}"
work="${NOSYNC_TEST_DIR:-$root/build/bench-tmp}"
command -v sqlite3 > /dev/null || { echo "bench: sqlite3 is not installed"; exit 0; }
[ -f "$lib" ] || "$root/scripts/build.sh" "$lib"
mkdir -p "$work"

sql="$work/inserts.sql"
{
	echo "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;"
	echo "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT);"
	for ((i = 0; i < rows; i++)); do echo "INSERT INTO t(v) VALUES('row $i');"; done
} > "$sql"

ms() { echo $(( ($(date +%s%N) - $1) / 1000000 )); }

one() { # LABEL MODE
	rm -f "$work/db" "$work/db-wal" "$work/db-shm"
	rm -rf "$work/rec" && mkdir -p "$work/rec"
	local t0
	t0="$(date +%s%N)"
	if [ "$2" = none ]; then
		sqlite3 "$work/db" < "$sql" > /dev/null
	else
		LD_PRELOAD="$lib" NOSYNC_MODE="$2" NOSYNC_DIR="$work/rec" sqlite3 "$work/db" < "$sql" > /dev/null
	fi
	local t
	t="$(ms "$t0")"
	local calls
	calls="$(find "$work/rec" -name '*.rec' -exec awk 'NF == 3 { s += $2 } END { print s + 0 }' {} + | awk '{ s += $1 } END { print s + 0 }')"
	[ "$2" != none ] || calls="-"
	printf '| %-14s | %8s | %10s |\n' "$1" "$t" "$calls"
}

echo "sqlite3: $rows inserts, one transaction each, WAL, synchronous=FULL"
echo "dir: $work ($(stat -f -c %T "$work"))"
echo
echo "| Variant        | Time ms  | Sync calls |"
echo "|----------------|----------|------------|"
one "no library" none
one "count" count
one "skip" skip
