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
# it is a protected program, and a protected program can stop (exit
# code 134) when it loads the library.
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

# 6b. The library works for one program only. A child of the program
# does not get it, so system() and posix_spawn() do not stop.
d="$(newdir spawn)"
out="$(run count "$d" "$prog" spawn "$work/spawn.dat" 2>&1)"
expect "spawn: system() and a child program do not stop" "system=0 child=0" "$out"
expect "spawn: one record (the child made none)" 1 "$(recs "$d")"

# NOSYNC_INHERIT=0 removes the entry, as the default does.
d="$(newdir spawn0)"
out="$(NOSYNC_INHERIT=0 run count "$d" "$prog" spawn "$work/spawn0.dat" 2>&1)"
expect "spawn: NOSYNC_INHERIT=0 removes the entry" "system=0 child=0" "$out"
expect "spawn: NOSYNC_INHERIT=0 gives one record" 1 "$(recs "$d")"

# A second entry in DYLD_INSERT_LIBRARIES stays in the variable (N4).
# The copy is a second file with the same content.
copy="$work/libnosync-copy.dylib"
cp "$lib" "$copy"
d="$(newdir spawn2)"
out="$(DYLD_INSERT_LIBRARIES="$lib:$copy" NOSYNC_MODE=count NOSYNC_DIR="$d" "$prog" spawn "$work/spawn2.dat" 2>&1)"
expect "spawn: a second library entry does not stop the children" "system=0 child=0" "$out"

# The clobber mode (N5): the copy code at init keeps the records right.
d="$(newdir clobber)"
run count "$d" "$prog" clobber "$work/clobber.dat"
expect "clobber: two records in NOSYNC_DIR" 2 "$(recs "$d")"
per_rec=""
for f in "$d"/*.rec; do
	per_rec="$per_rec$(awk '$1 == "fsync" { print $2 + 0 }' "$f")
"
done
expect "clobber: per-record fsync counts" "1 2" "$(printf '%s' "$per_rec" | sort -n | tr '\n' ' ' | sed 's/ $//')"
expect "clobber: three fsync calls in all" 3 "$(calls_of "$d" fsync)"

# A launcher (for example the python3 of a framework) can start the real
# interpreter with exec. The library removes its entry before that exec.
# Thus the test starts the real interpreter.
py="$(command -v python3 || true)"
if [ -n "$py" ]; then
	real_py="$("$py" -c 'import os, sys; print(os.path.realpath(sys.executable))' 2> /dev/null || true)"
	echo "# python3: $py, interpreter: ${real_py:-unknown}"
	if [ -n "$real_py" ]; then py="$real_py"; fi
fi
case "$py" in
"" | /usr/bin/* | /bin/* | /System/*) echo "# python3 test skipped: '${py:-no python3}'" ;;
*)
	d="$(newdir py)"
	out="$(run count "$d" "$py" -c 'import os, subprocess, sys
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o644)
os.write(fd, b"x")
os.fsync(fd)
sys.exit(subprocess.call("exit 0", shell=True))' "$work/py.dat" 2>&1)"
	expect "python3: subprocess with a shell does not stop" "" "$out"
	# The python3 of a framework build starts the real program with exec
	# (Python.app). The library removes its entry before that exec, so a
	# record is not sure. tests/limits-macos.sh measures it.
	echo "# python3: $(recs "$d") record(s)"
	;;
esac

# 6c. O_SYNC and O_DSYNC flags, and the mode argument of open. The
# kernel and the umask decide the final mode, so compare with a run
# without the library.
mkdir -p "$work/of"
want_real="$("$prog" oflags "$work/of")"
want_skip="$(printf '%s\n' "$want_real" | sed 's/sync=1/sync=0/g')"
case "$want_real" in
*sync=1*) ;;
*) echo "# note: this system does not report O_SYNC in F_GETFL; only the mode is checked" ;;
esac
expect "off: O_SYNC kept, mode kept" "$want_real" "$(run off "" "$prog" oflags "$work/of")"
d="$(newdir of-count)"
expect "count: O_SYNC kept, mode kept" "$want_real" "$(run count "$d" "$prog" oflags "$work/of")"
expect "count: 4 O_SYNC opens" 4 "$(calls_of "$d" open_sync)"
expect "skip: O_SYNC removed, mode kept" "$want_skip" "$(run skip "$(newdir of-skip)" "$prog" oflags "$work/of")"

# 6d. The report script with BSD tools and macOS records.
table="$("$root/scripts/report.sh" "$work/all-count" 2>&1)"
case "$table" in
*fullfsync*barrierfsync*) ok "report: columns fullfsync and barrierfsync" ;;
*) bad "report: columns fullfsync and barrierfsync" "$table" ;;
esac
case "$table" in
*syncfs* | *sync_file_range*) bad "report: no Linux-only columns" "$table" ;;
*) ok "report: no Linux-only columns" ;;
esac
# shellcheck disable=SC2016 # the backticks are Markdown
if printf '%s\n' "$table" | grep -q '^| `synctest` | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 1 | 7 |'; then
	ok "report: row for synctest"
else
	bad "report: row for synctest" "$table"
fi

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
