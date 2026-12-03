#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build the macOS library from src/nosync_darwin.c (arm64 and x86_64).
# Usage: scripts/build-macos.sh OUTPUT.dylib
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${1:?usage: build-macos.sh OUTPUT.dylib}"
mkdir -p "$(dirname "$out")"
clang -O2 -fPIC -dynamiclib -fvisibility=hidden -Wall -Wextra \
	-arch arm64 -arch x86_64 -mmacosx-version-min=11.0 \
	-install_name @rpath/libnosync.dylib \
	-o "$out" "$here/src/nosync_darwin.c"
codesign --force --sign - "$out"
lipo -archs "$out"
