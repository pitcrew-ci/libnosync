#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build the macOS library and the test program, then check each mode.
# Usage: tests/run-macos.sh
# NOSYNC_LIB names a built library. Without it, the script builds one.
# NOSYNC_TEST_DIR selects the directory for the test files.
# The script works with Bash 3.2 and the BSD tools of macOS.
set -uo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build="$root/build"
lib="${NOSYNC_LIB:-$build/libnosync.dylib}"
prog="$build/synctest"
work="${NOSYNC_TEST_DIR:-${RUNNER_TEMP:-$build}/nosync-test}"

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   - $1"; }
bad() { fail=$((fail + 1)); echo "FAIL - $1"; [ $# -lt 2 ] || printf '       %s\n' "$2"; }
expect() { # NAME EXPECTED ACTUAL
	if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want: $2 | got: $3"; fi
}

# run MODE RECORD_DIR COMMAND...: run with the library inserted. The
# three variables are in the prefix of the command. Do not use env(1):
# it is a protected program and it removes DYLD_* variables.
run() {
	local mode="$1" dir="$2"
	shift 2
	DYLD_INSERT_LIBRARIES="$lib" NOSYNC_MODE="$mode" NOSYNC_DIR="$dir" "$@"
}

# Sum the calls of one kind in all records of a directory.
calls_of() { # DIR KIND
	find "$1" -name '*.rec' -exec cat {} + 2>/dev/null |
		awk -v k="$2" '$1 == k { s += $2 } END { print s + 0 }'
}
recs() { find "$1" -name '*.rec' | wc -l | tr -d ' '; }
newdir() { rm -rf "${work:?}/${1:?}"; mkdir -p "$work/$1"; echo "$work/$1"; }

set -e
if [ -z "${NOSYNC_LIB:-}" ]; then
	"$root/scripts/build-macos.sh" "$lib"
fi
mkdir -p "$build"
clang -O2 -Wall -arch "$(uname -m)" -o "$prog" "$root/tests/synctest.c"
rm -rf "$work"
mkdir -p "$work"
set +e
echo "# library: $lib"
echo "# test dir: $work"

# 1. The library loads, and off mode changes nothing.
out="$(run off "" "$prog" errors 2>&1 > /dev/null)"
expect "library loads without errors" "" "$out"

# 2. Errors: off and count pass the calls through. Skip keeps EBADF.
real_err="$("$prog" errors)"
expect "off: same errors as without the library" "$real_err" "$(run off "" "$prog" errors)"
expect "count: same errors as without the library" "$real_err" "$(run count "$(newdir e1)" "$prog" errors)"
skip_bad="$(run skip "$(newdir e2)" "$prog" errors | grep '^badfd')"
expect "skip: bad descriptor keeps EBADF" 4 "$(printf '%s\n' "$skip_bad" | grep -o EBADF | wc -l | tr -d ' ')"

# 3. Count records the right numbers. One call of each kind.
kinds="fsync fdatasync sync msync open_sync fullfsync barrierfsync"
d="$(newdir all-count)"
run count "$d" "$prog" all "$work/all.dat"
expect "count: one record for one process" 1 "$(recs "$d")"
for k in $kinds; do
	expect "count: 1 call of $k" 1 "$(calls_of "$d" "$k")"
done
ns="$(find "$d" -name '*.rec' -exec awk '$1 == "fullfsync" { print $3 + 0 }' {} +)"
if [ "${ns:-0}" -gt 0 ]; then ok "count: fullfsync time > 0 ($ns ns)"; else bad "count: fullfsync time > 0" "$ns"; fi
expect "count: record names the process" "comm synctest" "$(grep -h '^comm' "$d"/*.rec)"

d="$(newdir all-skip)"
run skip "$d" "$prog" all "$work/all.dat"
total=0
for k in $kinds; do total=$((total + $(calls_of "$d" "$k"))); done
expect "skip: calls are counted too" 7 "$total"
ns="$(find "$d" -name '*.rec' -exec awk '$1 != "pid" && NF == 3 { s += $3 } END { print s + 0 }' {} +)"
expect "skip: all times are 0" 0 "$ns"

d="$(newdir all-off)"
run off "$d" "$prog" all "$work/all.dat"
expect "off: no records" 0 "$(recs "$d")"

# 4. fcntl commands that the library must pass through.
d="$(newdir fcntl)"
expect "count: other fcntl commands work" "fcntl ok" "$(run count "$d" "$prog" fcntl "$work/fcntl.dat")"
expect "count: other fcntl commands are not counted" 0 "$(calls_of "$d" fullfsync)"

# 5. Fork and _exit: each process has its own record.
d="$(newdir fork)"
run count "$d" "$prog" fork "$work/fork.dat"
expect "fork: two records" 2 "$(recs "$d")"
expect "fork: two different pid lines" 2 "$(find "$d" -name '*.rec' -exec grep -h '^pid' {} + | sort -u | wc -l | tr -d ' ')"

# 6. Threads: no lost counts.
d="$(newdir threads)"
run count "$d" "$prog" threads "$work/thr.dat" 8 50
expect "threads: 8 x 50 fdatasync calls" 400 "$(calls_of "$d" fdatasync)"

# 7. The file: both slices, valid signature.
archs="$(lipo -archs "$lib")"
if printf '%s\n' "$archs" | grep -qw arm64 && printf '%s\n' "$archs" | grep -qw x86_64; then
	ok "library has arm64 and x86_64 ($archs)"
else
	bad "library has arm64 and x86_64" "$archs"
fi
if codesign -v "$lib" 2> /dev/null; then ok "codesign -v exits 0"; else bad "codesign -v exits 0"; fi

echo "# $pass passed, $fail failed"
[ "$fail" -eq 0 ]
