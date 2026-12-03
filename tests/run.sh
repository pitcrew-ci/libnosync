#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build the library and the test program, then check each mode.
# Usage: tests/run.sh
# NOSYNC_TEST_DIR selects the directory for the test files. Use a
# directory on a real disk (not tmpfs), so that fsync has a cost.
set -uo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build="$root/build"
lib="$build/libnosync.so"
prog="$build/synctest"
work="${NOSYNC_TEST_DIR:-$build/test-tmp}"
loops="${NOSYNC_TEST_LOOPS:-300}"

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   - $1"; }
bad() { fail=$((fail + 1)); echo "FAIL - $1"; [ $# -lt 2 ] || printf '       %s\n' "$2"; }
expect() { # NAME EXPECTED ACTUAL
	if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want: $2 | got: $3"; fi
}

# run MODE RECORD_DIR COMMAND...: run with the library preloaded.
run() {
	local mode="$1" dir="$2"
	shift 2
	env LD_PRELOAD="$lib" NOSYNC_MODE="$mode" NOSYNC_DIR="$dir" timeout 120 "$@"
}

# Sum the calls of one kind in all records of a directory.
calls_of() { # DIR KIND
	find "$1" -name '*.rec' -exec cat {} + 2>/dev/null |
		awk -v k="$2" '$1 == k { s += $2 } END { print s + 0 }'
}
recs() { find "$1" -name '*.rec' | wc -l | tr -d ' '; }
newdir() { rm -rf "${work:?}/${1:?}"; mkdir -p "$work/$1"; echo "$work/$1"; }

set -e
"$root/scripts/build.sh" "$lib"
"${CC:-cc}" -O2 -Wall -pthread -o "$prog" "$root/tests/synctest.c"
rm -rf "$work"
mkdir -p "$work"
set +e
echo "# library: $lib"
echo "# test dir: $work ($(stat -f -c %T "$work"))"

# 1. The library loads, and off mode changes nothing.
out="$(run off "" true 2>&1)"
expect "library loads without errors" "" "$out"

# 2. Errors: off passes the calls through; skip makes them no-ops.
real_err="pipe fsync=EINVAL fdatasync=EINVAL sync_file_range=ESPIPE
badfd fsync=EBADF fdatasync=EBADF syncfs=EBADF sync_file_range=EBADF"
skip_err="pipe fsync=0 fdatasync=0 sync_file_range=0
badfd fsync=EBADF fdatasync=EBADF syncfs=EBADF sync_file_range=EBADF"
expect "no library: real errors" "$real_err" "$("$prog" errors)"
expect "off: real errors" "$real_err" "$(run off "" "$prog" errors)"
expect "count: real errors" "$real_err" "$(run count "$(newdir e1)" "$prog" errors)"
expect "skip: no-op on a pipe, EBADF kept" "$skip_err" "$(run skip "$(newdir e2)" "$prog" errors)"

# 3. Count records the right numbers. One call of each kind.
d="$(newdir all-count)"
run count "$d" "$prog" all "$work/all.dat"
expect "count: one record for one process" 1 "$(recs "$d")"
for k in fsync fdatasync sync syncfs msync sync_file_range open_sync; do
	expect "count: 1 call of $k" 1 "$(calls_of "$d" "$k")"
done
ns="$(find "$d" -name '*.rec' -exec awk '$1 == "fsync" { print $3 + 0 }' {} +)"
if [ "${ns:-0}" -gt 0 ]; then ok "count: fsync time > 0 ($ns ns)"; else bad "count: fsync time > 0" "$ns"; fi
expect "count: record names the process" "comm synctest" "$(grep -h '^comm' "$d"/*.rec)"

d="$(newdir all-skip)"
run skip "$d" "$prog" all "$work/all.dat"
expect "skip: calls are counted too" 7 "$(($(calls_of "$d" fsync) + $(calls_of "$d" fdatasync) + $(calls_of "$d" sync) + $(calls_of "$d" syncfs) + $(calls_of "$d" msync) + $(calls_of "$d" sync_file_range) + $(calls_of "$d" open_sync)))"

d="$(newdir all-off)"
run off "$d" "$prog" all "$work/all.dat"
expect "off: no records" 0 "$(recs "$d")"

d="$(newdir nodir)"
env LD_PRELOAD="$lib" NOSYNC_MODE=count NOSYNC_DIR= "$prog" all "$work/all.dat"
expect "count without NOSYNC_DIR: no records" 0 "$(recs "$d")"

# 3b. A directory that does not exist or is not writable: the process
# runs, writes no output and makes no record.
out="$(run count "$work/no/such/dir" "$prog" all "$work/all.dat" 2>&1)"; rc=$?
expect "missing NOSYNC_DIR: exit 0" 0 "$rc"
expect "missing NOSYNC_DIR: no output" "" "$out"
d="$(newdir ro)"
chmod 555 "$d" 2> /dev/null
if [ ! -w "$d" ]; then # skipped when chmod fails or the user is root
	out="$(run count "$d" "$prog" all "$work/all.dat" 2>&1)"; rc=$?
	expect "read-only NOSYNC_DIR: exit 0" 0 "$rc"
	expect "read-only NOSYNC_DIR: no output" "" "$out"
	expect "read-only NOSYNC_DIR: no records" 0 "$(recs "$d")"
fi
chmod 755 "$d" 2> /dev/null

# 4. Fork and _exit: each process has its own record.
d="$(newdir fork)"
run count "$d" "$prog" fork "$work/fork.dat"
expect "fork: two records" 2 "$(recs "$d")"
expect "fork: per-record fsync counts" "1 2" "$(find "$d" -name '*.rec' -exec awk '$1 == "fsync" { print $2 + 0 }' {} + | sort -n | paste -sd' ')"

# 4b. The process overwrites its argument and environment area after
# the library loaded (the process title code of PostgreSQL does this).
# The records must still go to NOSYNC_DIR and must name the program.
d="$(newdir clobber)"
run count "$d" "$prog" clobber "$work/clobber.dat"
expect "clobber: two records in NOSYNC_DIR" 2 "$(recs "$d")"
expect "clobber: per-record fsync counts" "1 2" "$(find "$d" -name '*.rec' -exec awk '$1 == "fsync" { print $2 + 0 }' {} + | sort -n | paste -sd' ')"
expect "clobber: comm is kept in both records" "comm synctest
comm synctest" "$(grep -h '^comm' "$d"/*.rec)"
expect "clobber: no record outside NOSYNC_DIR" 0 "$(find "$work" -maxdepth 1 -name '*.rec' | wc -l | tr -d ' ')"

# 4c. A NOSYNC_DIR that is too long: one line on stderr, no record,
# and the program runs on. The library never uses a truncated path.
long="$work/$(printf 'd%.0s' $(seq 1 5000))"
before="$(recs "$work")"
out="$(run count "$long" "$prog" all "$work/all.dat" 2>&1)"; rc=$?
expect "long NOSYNC_DIR: exit 0" 0 "$rc"
# Each process that loads the library (timeout and the program) writes the line one time.
expect "long NOSYNC_DIR: one stderr line for each process" "nosync: NOSYNC_DIR is too long; no records
nosync: NOSYNC_DIR is too long; no records" "$out"
expect "long NOSYNC_DIR: no record" "$before" "$(recs "$work")"

# 5. Threads: no lost counts.
d="$(newdir threads)"
run count "$d" "$prog" threads "$work/thr.dat" 8 50
expect "threads: 8 x 50 fdatasync calls" 400 "$(calls_of "$d" fdatasync)"

# 6. O_SYNC and O_DSYNC flags, and the mode argument of open.
# The kernel and the directory ACL decide the final mode, so compare
# with a run without the library. Distinct modes show that the mode
# argument goes through.
mkdir -p "$work/of"
want_real="$("$prog" oflags "$work/of")"
want_skip="$(printf '%s\n' "$want_real" | sed 's/sync=1/sync=0/g')"
expect "no library: O_SYNC flags as asked" "open sync=1 dsync=1
open-dsync sync=0 dsync=1
openat sync=1 dsync=1
open-nocreat sync=1 dsync=1" "$(printf '%s\n' "$want_real" | sed 's/ mode=.*//')"
expect "off: O_SYNC kept, mode kept" "$want_real" "$(run off "" "$prog" oflags "$work/of")"
d="$(newdir of-count)"
expect "count: O_SYNC kept, mode kept" "$want_real" "$(run count "$d" "$prog" oflags "$work/of")"
expect "count: 4 O_SYNC opens" 4 "$(calls_of "$d" open_sync)"
expect "skip: O_SYNC removed, mode kept" "$want_skip" "$(run skip "$(newdir of-skip)" "$prog" oflags "$work/of")"

# 7. Programs from the system: a shell, cp, dd with conv=fsync.
d="$(newdir dd)"
run count "$d" dd if=/dev/zero of="$work/dd.dat" bs=4k count=4 conv=fsync status=none
expect "dd conv=fsync: one fsync in the dd record" 1 "$(calls_of "$d" fsync)"
expect "dd: record names dd" "comm dd" "$(grep -h '^comm' "$d"/*.rec)"

# 8. Time: an fsync loop without and with skip.
t_off="$("$prog" loop "$work/loop.dat" "$loops")"
t_count="$(run count "$(newdir loop)" "$prog" loop "$work/loop.dat" "$loops")"
t_skip="$(run skip "$(newdir loop2)" "$prog" loop "$work/loop.dat" "$loops")"
echo "# time of $loops write+fsync: no library ${t_off} ms, count ${t_count} ms, skip ${t_skip} ms"
if [ "$t_off" -lt 50 ]; then
	echo "# the filesystem makes fsync cheap here (under 50 ms in total); no time check"
elif [ "$t_skip" -lt $((t_off / 2)) ]; then
	ok "skip: loop at least 2x faster"
else
	bad "skip: loop at least 2x faster" "off ${t_off} ms, skip ${t_skip} ms"
fi

# 9. The report script.
table="$("$root/scripts/report.sh" "$work/threads")"
# shellcheck disable=SC2016 # the backticks are Markdown
if printf '%s\n' "$table" | grep -q '^| `synctest` | 1 | 0 | 400 |'; then
	ok "report: table row for synctest"
else
	bad "report: table row for synctest" "$table"
fi
expect "report: empty directory" "No process made a sync call." "$("$root/scripts/report.sh" "$(newdir empty)")"

echo "# $pass passed, $fail failed"
[ "$fail" -eq 0 ]
