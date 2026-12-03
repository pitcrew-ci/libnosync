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
	if [ ! -x "$build/gospawn" ]; then
		(cd "$root/tests/gospawn" && go build -o "$build/gospawn" .) || exit 1
	fi
	have_go=1
fi
rm -rf "$work"
mkdir -p "$work"

detail "os: $(sw_vers -productVersion) $(uname -m)"
detail "csrutil: $(csrutil status 2>&1 | head -1)"

# first_line FILE: the first line of a file, cut to 700 characters.
first_line() { head -n 1 "$1" | cut -c 1-700; }

# 1. A system program. The cause of the result is the architecture, not
# SIP: on Apple silicon the system programs are arm64e programs, and the
# library has no arm64e slice. Such a program can stop with exit code
# 134. The line "holds" needs exit code 0 and no record.
d="$(newdir sip)"
run count "$d" /bin/sync > /dev/null 2> "$work/sip.err"
rc=$?
n="$(recs "$d")"
detail "/bin/sync with the library: exit code $rc, first stderr line: $(first_line "$work/sip.err")"
if [ "$rc" = 0 ] && [ "$n" = 0 ]; then
	say system_program_loads holds
else
	say system_program_loads "DOES NOT HOLD (exit=$rc, records=$n)"
fi

# 1b. The architectures and the signature flags of the system programs.
# This can show why one program stops and another does not.
for f in /bin/sync /bin/sh /bin/bash /bin/zsh /usr/bin/env; do
	detail "$f: archs=$(lipo -archs "$f" 2>&1) $(codesign -dv "$f" 2>&1 | grep -E '^(CodeDirectory|Platform)' | sed 's/^CodeDirectory v=[0-9a-f]* size=[0-9]* //' | tr '\n' ' ')"
done
detail "library archs: $(lipo -archs "$lib")"

# 2. A shell and its child. The line "holds" needs no record, that is,
# the child of the shell does not get the library.
d="$(newdir sipshell)"
run count "$d" /bin/bash -c "$prog all $work/sipshell.dat" > /dev/null 2> "$work/sipshell.err"
rc=$?
n="$(recs "$d")"
detail "/bin/bash child: exit code $rc, first stderr line: $(first_line "$work/sipshell.err")"
if [ "$rc" = 0 ] && [ "$n" = 0 ]; then
	say shell_child_gets_library holds
else
	say shell_child_gets_library "DOES NOT HOLD (exit=$rc, records=$n)"
fi

# 2b. Extra context: other system programs that start a child.
child_probe() { # NAME COMMAND...: run a system program that starts the test program
	local name="$1"
	shift
	local d
	d="$(newdir "sip-$name")"
	run count "$d" "$@" > /dev/null 2> "$work/$name.err"
	local rc=$?
	detail "$1: exit code $rc, records=$(recs "$d"), first stderr line: $(first_line "$work/$name.err")"
}
child_probe env /usr/bin/env "$prog" all "$work/env.dat"
child_probe sh /bin/sh -c "$prog all $work/sh.dat"
child_probe zsh /bin/zsh -c "$prog all $work/zsh.dat"

# 2b2. Did the shell load the library? The library removes its entry
# from the environment when it loads. The text "unset" means that it
# loaded. A path means that the shell ignored the variable.
for sh in /bin/bash /bin/zsh /bin/sh; do
	# shellcheck disable=SC2016 # the shell under test expands the variable
	out="$(DYLD_INSERT_LIBRARIES="$lib" NOSYNC_MODE=count "$sh" -c 'echo ${DYLD_INSERT_LIBRARIES:-unset}' 2>&1 | head -n 1 | cut -c 1-200)"
	detail "$sh sees DYLD_INSERT_LIBRARIES: $out"
done

# 2c. The library removes its own entry from DYLD_INSERT_LIBRARIES. A
# child of the program then starts without the library, and /bin/sh
# does not stop. NOSYNC_INHERIT=N keeps the entry for N more programs.
d="$(newdir spawn)"
out="$(run count "$d" "$prog" spawn "$work/spawn.dat" 2>&1)"
detail "spawn: $out, records=$(recs "$d")"
d="$(newdir inherit)"
out="$(NOSYNC_INHERIT=1 run count "$d" "$prog" spawn "$work/inherit.dat" 2>&1)"
detail "spawn with NOSYNC_INHERIT=1: $out, records=$(recs "$d")"
if printf '%s\n' "$out" | grep -q '^system=0 '; then
	say inherit_stops_sh "DOES NOT HOLD ($(printf '%s' "$out" | tr '\n' ' ' | cut -c 1-200))"
else
	say inherit_stops_sh holds
fi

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
	# 5b. The environment that a Go program gives to its child after the
	# constructor removed the library entry.
	d="$(newdir gospawn)"
	out="$(run count "$d" "$build/gospawn" "$work/gospawn.dat" 2>&1)"
	n="$(recs "$d")"
	detail "gospawn: $out, records=$n"
	if [ "$out" = "child ok" ] && [ "$n" = 1 ]; then
		say unsetenv_reaches_go_child holds
	else
		say unsetenv_reaches_go_child "DOES NOT HOLD (out=$out, records=$n)"
	fi
else
	say go_sync_is_fullfsync "skipped (no go)"
	say unsetenv_reaches_go_child "skipped (no go)"
fi

# 5c. A launcher that starts the real program with exec. The library
# removes its entry before the exec, so the real program has no library.
py="$(command -v python3 || true)"
case "$py" in
"" | /usr/bin/* | /bin/* | /System/*) say python_launcher_keeps_library "skipped (python3: ${py:-none})" ;;
*)
	real_py="$("$py" -c 'import os, sys; print(os.path.realpath(sys.executable))' 2> /dev/null || echo "$py")"
	pycode='import os, subprocess, sys
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o644)
os.write(fd, b"x")
os.fsync(fd)'
	d="$(newdir pylaunch)"
	run count "$d" "$real_py" -c "$pycode" "$work/pylaunch.dat" > /dev/null 2>&1
	n="$(recs "$d")"
	d="$(newdir pyinherit)"
	NOSYNC_INHERIT=1 run count "$d" "$real_py" -c "$pycode" "$work/pyinherit.dat" > /dev/null 2>&1
	detail "python3 $real_py: records=$n; with NOSYNC_INHERIT=1 records=$(recs "$d")"
	if [ "$n" -ge 1 ]; then say python_launcher_keeps_library holds; else say python_launcher_keeps_library "DOES NOT HOLD (records=$n)"; fi
	;;
esac

# 5d. NOSYNC_INHERIT=1 reaches the real interpreter behind a launcher
# (one more program). The children of the interpreter start without the
# library. The line "holds" needs exactly one record and exit code 0.
case "$py" in
"" | /usr/bin/* | /bin/* | /System/*) say inherit_one_level "skipped (python3: ${py:-none})" ;;
*)
	d="$(newdir pyone)"
	NOSYNC_INHERIT=1 run count "$d" "$real_py" -c "$pycode
sys.exit(subprocess.call('exit 0', shell=True))" "$work/pyone.dat" > /dev/null 2> "$work/pyone.err"
	rc=$?
	n="$(recs "$d")"
	detail "python3 with NOSYNC_INHERIT=1 and a shell child: exit code $rc, records=$n, first stderr line: $(first_line "$work/pyone.err")"
	if [ "$rc" = 0 ] && [ "$n" = 1 ]; then
		say inherit_one_level holds
	else
		say inherit_one_level "DOES NOT HOLD (exit=$rc, records=$n)"
	fi
	;;
esac

# 6. A missing library stops the program. A wrong path does not give a
# silent run without the library.
DYLD_INSERT_LIBRARIES=/nonexistent.dylib "$prog" errors > /dev/null 2>&1
rc=$?
if [ "$rc" != 0 ]; then say missing_library_stops holds; else say missing_library_stops "DOES NOT HOLD (exit=$rc)"; fi
exit 0
