#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Check the libc mismatch cases and a static program.
# Usage: tests/libc-mismatch.sh [MUSL_LIBRARY]
# MUSL_LIBRARY is an existing musl file for this CPU. When it is not
# given, the script builds one.
#
# Cases:
#   1. A musl library preloaded into a glibc process: the glibc loader
#      refuses it (the file has EI_OSABI 0xff), prints one line, and the
#      program runs without the library: exit 0, real fsync results, no
#      record. This is tested on the host and in ubuntu:20.04.
#   2. The same musl library in alpine:3.25: it loads, and a record is
#      written.
#   3. A static program with the glibc library: exit 0, no record.
# A glibc library in a musl process stops the process. This is not
# tested. The caller must choose the file by the libc of the target.
set -uo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build="$root/build/mismatch"
arch="$(uname -m)"
rm -rf "$build"
mkdir -p "$build/rec"

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   - $1"; }
bad() { fail=$((fail + 1)); echo "FAIL - $1"; [ $# -lt 2 ] || printf '       %s\n' "$2"; }
nrec() { find "$1" -name '*.rec' | wc -l | tr -d ' '; }

musl_lib="${1:-}"
if [ -z "$musl_lib" ]; then
	if ! "$root/scripts/build-in-docker.sh" musl "$arch" "$build/musl"; then
		echo "FAIL - build of the musl library"
		exit 1
	fi
	musl_lib="$build/musl/libnosync-musl-$arch.so"
fi
musl_lib="$(cd "$(dirname "$musl_lib")" && pwd)/$(basename "$musl_lib")"
glibc_lib="$build/libnosync-host.so"
"$root/scripts/build.sh" "$glibc_lib" || { echo "FAIL - build of the glibc library"; exit 1; }
cc -O2 -Wall -pthread -o "$build/synctest" "$root/tests/synctest.c" || { echo "FAIL - build of synctest"; exit 1; }

real_err="pipe fsync=EINVAL fdatasync=EINVAL sync_file_range=ESPIPE
badfd fsync=EBADF fdatasync=EBADF syncfs=EBADF sync_file_range=EBADF"

# 1. musl library, glibc process (host).
rm -f "$build"/rec/*.rec
env LD_PRELOAD="$musl_lib" NOSYNC_MODE=count NOSYNC_DIR="$build/rec" \
	"$build/synctest" all "$build/all.dat" > "$build/all.out" 2> "$build/all.err"
rc=$?
if [ "$rc" = 0 ]; then ok "glibc host: synctest all with the musl library: exit 0"; else bad "glibc host: synctest all: exit $rc" "$(head -3 "$build/all.err")"; fi
if grep -q 'cannot be preloaded' "$build/all.err" && grep -q 'ignored' "$build/all.err"; then
	ok "glibc host: stderr says the file is ignored"
else
	bad "glibc host: no 'ignored' line on stderr" "$(head -3 "$build/all.err")"
fi
if [ "$(nrec "$build/rec")" = 0 ]; then ok "glibc host: no record file"; else bad "glibc host: record file found"; fi
out="$(env LD_PRELOAD="$musl_lib" NOSYNC_MODE=skip NOSYNC_DIR="$build/rec" "$build/synctest" errors 2> /dev/null)"
if [ "$out" = "$real_err" ]; then ok "glibc host: real fsync results (skip mode is not active)"; else bad "glibc host: fsync results" "$out"; fi

# 1b. Same file, an old glibc (2.31).
out="$(docker run --rm -v "$musl_lib:/l.so:ro" -e LD_PRELOAD=/l.so -e NOSYNC_MODE=count ubuntu:20.04 sh -c '/bin/true; echo rc=$?; dd if=/dev/zero of=/tmp/x bs=1k count=1 conv=fsync status=none; echo rc=$?' 2>&1)"
if [ "$(printf '%s\n' "$out" | grep -c '^rc=0$')" = 2 ]; then ok "ubuntu:20.04 (glibc 2.31): true and dd exit 0"; else bad "ubuntu:20.04" "$out"; fi

# 2. musl process (alpine): the file loads, and a record is written.
mkdir -p "$build/arec"
out="$(docker run --rm -e "OWNER=$(id -u):$(id -g)" -v "$root:/src:ro" -v "$musl_lib:/l.so:ro" -v "$build/arec:/rec" alpine:3.25 sh -c '
	apk add --no-cache gcc musl-dev > /dev/null || exit 90
	gcc -O2 -pthread -o /tmp/synctest /src/tests/synctest.c || exit 91
	LD_PRELOAD=/l.so NOSYNC_MODE=count NOSYNC_DIR=/rec /tmp/synctest all /tmp/all.dat > /dev/null; echo rc=$?
	LD_PRELOAD=/l.so NOSYNC_MODE=skip /tmp/synctest errors
	chown -R "$OWNER" /rec' 2>&1)"
if printf '%s\n' "$out" | grep -q '^rc=0$'; then ok "alpine: synctest all with the musl library: exit 0"; else bad "alpine: synctest all" "$out"; fi
if [ "$(nrec "$build/arec")" -ge 1 ]; then ok "alpine: a record file is written"; else bad "alpine: no record file"; fi
if printf '%s\n' "$out" | grep -q '^pipe fsync=0 fdatasync=0 sync_file_range=0$'; then ok "alpine: skip mode is active"; else bad "alpine: skip mode" "$out"; fi

# 3. static program with the glibc library.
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
	n="$(nrec "$build/rec")"
	if [ "$n" = 0 ]; then ok "static program: no record file"; else bad "static program: $n record file(s)"; fi
fi

echo "# $pass passed, $fail failed"
[ "$fail" = 0 ]
