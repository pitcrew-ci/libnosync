#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build the preload library from src/nosync.c.
# Usage: scripts/build.sh OUTPUT.so
# CC selects the compiler (default: cc). CFLAGS adds flags.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${1:?usage: build.sh OUTPUT.so}"
mkdir -p "$(dirname "$out")"
# -U_FORTIFY_SOURCE: some distributions enable fortify by default. Then
# the libc headers define open() as an inline function, and this file
# cannot define its own open().
# shellcheck disable=SC2086 # CFLAGS can hold more than one flag
"${CC:-cc}" -O2 -fPIC -shared -fvisibility=hidden -U_FORTIFY_SOURCE \
	-Wall -Wextra ${CFLAGS:-} \
	-o "$out" "$here/src/nosync.c" -ldl -pthread
