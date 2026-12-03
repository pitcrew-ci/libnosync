#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Check two cases:
#   1. A musl library preloaded into a glibc process: the program must
#      still run and exit 0. (The musl build has no DT_NEEDED entry for
#      the musl libc; without it the glibc loader stops the program.)
#   2. A static program runs normally and makes no record.
# Usage: tests/libc-mismatch.sh
set -uo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build="$root/build/mismatch"
rm -rf "$build"
mkdir -p "$build/rec"

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   - $1"; }
bad() { fail=$((fail + 1)); echo "FAIL - $1"; }

# The musl library.
if ! "$root/scripts/build-in-docker.sh" musl "$(uname -m)" "$build/musl"; then
	echo "FAIL - build of the musl library"
	exit 1
fi
musl_lib="$build/musl/libnosync-musl-$(uname -m).so"

# The glibc library (built on the host).
glibc_lib="$build/libnosync-host.so"
"$root/scripts/build.sh" "$glibc_lib" || { echo "FAIL - build of the glibc library"; exit 1; }

# 1. musl library, glibc process.
if env LD_PRELOAD="$musl_lib" NOSYNC_MODE=count NOSYNC_DIR="$build/rec" /bin/true 2> /dev/null; then
	ok "musl library in a glibc process: exit 0"
else
	bad "musl library in a glibc process: exit not 0"
fi

# 2. static program with the glibc library.
if ! cc -O2 -static -o "$build/synctest-static" "$root/tests/synctest.c" -pthread 2> "$build/static.err"; then
	bad "build of a static program (a static libc is not installed?)"
else
	rm -f "$build"/rec/*.rec
	if env LD_PRELOAD="$glibc_lib" NOSYNC_MODE=count NOSYNC_DIR="$build/rec" \
		"$build/synctest-static" errors > /dev/null 2>&1; then
		ok "static program with the library: exit 0"
	else
		bad "static program with the library: exit not 0"
	fi
	n="$(find "$build/rec" -name '*.rec' | wc -l | tr -d ' ')"
	if [ "$n" = 0 ]; then ok "static program: no record file"; else bad "static program: $n record file(s)"; fi
fi

echo "# $pass passed, $fail failed"
[ "$fail" = 0 ]
