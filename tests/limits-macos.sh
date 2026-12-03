#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Check the assumptions of the macOS design. This script never fails
# because of an assumption. It prints one line for each check:
#   ASSUMPTION NAME: holds
#   ASSUMPTION NAME: DOES NOT HOLD (numbers)
# It also adds the line to $GITHUB_STEP_SUMMARY when that file is set.
# Usage: tests/limits-macos.sh
# NOSYNC_LIB names a built library. Without it, the script builds one.
set -uo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build="$root/build"
lib="${NOSYNC_LIB:-$build/libnosync.dylib}"
work="${NOSYNC_TEST_DIR:-${RUNNER_TEMP:-$build}/nosync-limits}"
prog="$build/synctest"

say() { # NAME RESULT
	echo "ASSUMPTION $1: $2"
	if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "- ASSUMPTION $1: $2" >> "$GITHUB_STEP_SUMMARY"; fi
}

# run MODE RECORD_DIR COMMAND...: see tests/run-macos.sh.
run() {
	local mode="$1" dir="$2"
	shift 2
	DYLD_INSERT_LIBRARIES="$lib" NOSYNC_MODE="$mode" NOSYNC_DIR="$dir" "$@"
}
calls_of() { # DIR KIND
	find "$1" -name '*.rec' -exec cat {} + 2>/dev/null |
		awk -v k="$2" '$1 == k { s += $2 } END { print s + 0 }'
}
recs() { find "$1" -name '*.rec' | wc -l | tr -d ' '; }
newdir() { rm -rf "${work:?}/${1:?}"; mkdir -p "$work/$1"; echo "$work/$1"; }

# detail LINE: print a line of context. It is not an assumption check.
detail() {
	echo "DETAIL $1"
	if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "- DETAIL $1" >> "$GITHUB_STEP_SUMMARY"; fi
}
# kinds_of DIR: all call counts of a record directory in one line.
kinds_of() {
	find "$1" -name '*.rec' -exec cat {} + 2>/dev/null |
		awk '$1 ~ /^(fsync|fdatasync|sync|msync|open_sync|fullfsync|barrierfsync)$/ { c[$1] += $2 }
		END { for (k in c) printf "%s=%d ", k, c[k]; print "" }' | tr ' ' '\n' | sort | tr '\n' ' '
}

mkdir -p "$build"
if [ -z "${NOSYNC_LIB:-}" ]; then "$root/scripts/build-macos.sh" "$lib" > /dev/null || exit 1; fi
if [ ! -x "$prog" ]; then clang -O2 -arch "$(uname -m)" -o "$prog" "$root/tests/synctest.c" || exit 1; fi
if [ ! -x "$build/sqlitesync" ]; then
	clang -O2 -arch "$(uname -m)" -o "$build/sqlitesync" "$root/tests/sqlitesync.c" -lsqlite3 || exit 1
fi
have_go=0
if command -v go > /dev/null 2>&1; then
	if [ ! -x "$build/gosync" ]; then
		(cd "$root/tests/gosync" && go build -o "$build/gosync" .) || exit 1
	fi
	have_go=1
fi
rm -rf "$work"
mkdir -p "$work"

detail "os: $(sw_vers -productVersion) $(uname -m)"
detail "csrutil: $(csrutil status 2>&1 | head -1)"

# 1. A program that SIP protects ignores DYLD_INSERT_LIBRARIES.
d="$(newdir sip)"
run count "$d" /bin/sync > /dev/null 2>&1
rc=$?
detail "/bin/sync with the library: exit code $rc (134 means the program aborted)"
n="$(recs "$d")"
if [ "$n" = 0 ]; then say sip_program_ignores holds; else say sip_program_ignores "DOES NOT HOLD (records=$n)"; fi

# 2. A protected shell removes DYLD_INSERT_LIBRARIES for its children.
d="$(newdir sipshell)"
run count "$d" /bin/bash -c "$prog all $work/sipshell.dat" > /dev/null 2>&1
detail "/bin/bash child: exit code $?"
n="$(recs "$d")"
if [ "$n" = 0 ]; then say sip_shell_purges holds; else say sip_shell_purges "DOES NOT HOLD (records=$n)"; fi

# 2b. Extra context, not in the plan: /usr/bin/env and /bin/sh.
d="$(newdir sipenv)"
run count "$d" /usr/bin/env "$prog" all "$work/sipenv.dat" > /dev/null 2>&1
detail "/usr/bin/env: exit code $?"
detail "/usr/bin/env child records=$(recs "$d")"
d="$(newdir sipsh)"
run count "$d" /bin/sh -c "$prog all $work/sipsh.dat" > /dev/null 2>&1
detail "/bin/sh: exit code $?"
detail "/bin/sh child records=$(recs "$d")"
d="$(newdir sipzsh)"
run count "$d" /bin/zsh -c "$prog all $work/sipzsh.dat" > /dev/null 2>&1
detail "/bin/zsh: exit code $?"
detail "/bin/zsh child records=$(recs "$d")"

# 3. The SQLite in the shared cache calls the interposed fsync.
d="$(newdir sqlite)"
run count "$d" "$build/sqlitesync" "$work/sqlite.db"
n="$(calls_of "$d" fsync)"
detail "sqlite default: $(kinds_of "$d")"
if [ "$n" -gt 0 ]; then say shared_cache_fsync holds; else say shared_cache_fsync "DOES NOT HOLD (fsync=$n)"; fi

# 4. With PRAGMA fullfsync, the SQLite calls the interposed fcntl.
d="$(newdir sqlitefull)"
run count "$d" "$build/sqlitesync" "$work/sqlitefull.db" full
n="$(calls_of "$d" fullfsync)"
detail "sqlite fullfsync=ON: $(kinds_of "$d")"
if [ "$n" -gt 0 ]; then say shared_cache_fullfsync holds; else say shared_cache_fullfsync "DOES NOT HOLD (fullfsync=$n)"; fi

# 4b. Extra, not in the plan: does PRAGMA fullfsync reach the library as
# F_BARRIERFSYNC?
n="$(calls_of "$d" barrierfsync)"
if [ "$n" -gt 0 ]; then say shared_cache_barrierfsync holds; else say shared_cache_barrierfsync "DOES NOT HOLD (barrierfsync=$n)"; fi

# 5. Go calls F_FULLFSYNC for File.Sync through the interposed fcntl.
if [ "$have_go" = 1 ]; then
	d="$(newdir go)"
	run count "$d" "$build/gosync" "$work/go.dat"
	n="$(calls_of "$d" fullfsync)"
	if [ "$n" = 1 ]; then say go_sync_is_fullfsync holds; else say go_sync_is_fullfsync "DOES NOT HOLD (fullfsync=$n)"; fi
else
	say go_sync_is_fullfsync "skipped (no go)"
fi

# 6. A missing library stops the program. A wrong path does not give a
# silent run without the library.
DYLD_INSERT_LIBRARIES=/nonexistent.dylib "$prog" errors > /dev/null 2>&1
rc=$?
if [ "$rc" != 0 ]; then say missing_library_stops holds; else say missing_library_stops "DOES NOT HOLD (exit=$rc)"; fi
exit 0
