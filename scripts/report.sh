#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Sum the per-process records of the nosync library and print a
# Markdown table: one row for each process name.
# Usage: scripts/report.sh RECORD_DIR [MAX_ROWS]
set -euo pipefail
dir="${1:?usage: report.sh RECORD_DIR [MAX_ROWS]}"
max="${2:-25}"
tab="$(printf '\t')"

if [ -z "$(find "$dir" -maxdepth 1 -name '*.rec' -print -quit 2>/dev/null)" ]; then
	echo "No process made a sync call."
	exit 0
fi

# All records, one after the other. Each record starts with the line
# "nosync-record 1".
all() { find "$dir" -maxdepth 1 -name '*.rec' -exec cat {} +; }

mode="$(all | awk '$1 == "mode" { m[$2] = 1 } END { s = ""; for (x in m) s = s (s == "" ? "" : "+") x; print s }')"

# One line per process name: name, processes, calls of each kind,
# total calls, total nanoseconds. Sorted by time, then by calls.
rows="$(all | awk -v OFS="$tab" '
	BEGIN { nk = split("fsync fdatasync sync syncfs msync sync_file_range open_sync", kind, " ") }
	$0 == "nosync-record 1" { ok = 1; name = "?"; next }
	!ok { next }
	$1 == "comm" { name = $2; procs[name]++; next }
	NF == 3 {
		c[name, $1] += $2; tot[name] += $2; ns[name] += $3
	}
	END {
		for (n in procs) {
			line = n OFS procs[n]
			for (i = 1; i <= nk; i++) line = line OFS (c[n, kind[i]] + 0)
			printf "%s%s%d%s%.0f\n", line, OFS, tot[n], OFS, ns[n]
		}
	}' | sort -t "$tab" -k11,11nr -k10,10nr)"

echo "### Sync calls (mode: ${mode:-unknown})"
echo
if [ "$mode" = "skip" ]; then
	echo "The library skipped these calls. The time column is near zero."
	echo
fi
echo "| Process | Processes | fsync | fdatasync | sync | syncfs | msync | sync_file_range | open O_SYNC | Calls | Time (ms) |"
echo "|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|"
printf '%s\n' "$rows" | awk -F "$tab" -v max="$max" '
	{
		for (i = 2; i <= 10; i++) sum[i] += $i
		sumns += $11
		if (NR <= max) {
			printf "| `%s` |", $1
			for (i = 2; i <= 10; i++) printf " %d |", $i
			printf " %.1f |\n", $11 / 1e6
		} else other++
	}
	END {
		if (other) printf "| (%d more names) | | | | | | | | | | |\n", other
		printf "| **Total** |"
		for (i = 2; i <= 10; i++) printf " **%d** |", sum[i]
		printf " **%.1f** |\n", sumns / 1e6
	}'
