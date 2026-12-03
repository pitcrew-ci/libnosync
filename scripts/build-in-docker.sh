#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build the library in a container.
# Usage: scripts/build-in-docker.sh LIBC ARCH OUTDIR
#   LIBC   glibc (image ubuntu:22.04) or musl (image alpine:3.22)
#   ARCH   x86_64 or aarch64
# The script writes OUTDIR/libnosync-LIBC-ARCH.so. The container runs
# tests/run.sh first. The musl file gets an EI_OSABI mark (see below).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
libc="${1:?usage: build-in-docker.sh LIBC ARCH OUTDIR}"
arch="${2:?usage: build-in-docker.sh LIBC ARCH OUTDIR}"
outdir="${3:?usage: build-in-docker.sh LIBC ARCH OUTDIR}"

case "$libc" in
glibc)
	image=ubuntu:22.04
	setup='apt-get update -q && apt-get install -yq --no-install-recommends gcc libc6-dev'
	;;
musl)
	image=alpine:3.22
	setup='apk add --no-cache gcc musl-dev bash coreutils findutils gawk'
	;;
*) echo "unknown LIBC: $libc" >&2; exit 2 ;;
esac
case "$arch" in
x86_64) platform=linux/amd64 ;;
aarch64) platform=linux/arm64 ;;
*) echo "unknown ARCH: $arch" >&2; exit 2 ;;
esac

mkdir -p "$outdir"
outdir="$(cd "$outdir" && pwd)"
name="libnosync-$libc-$arch.so"

# The container copies the read-only source to /work and builds there.
# The test run needs a writable copy.
inner='set -euo pipefail
cp -r /src /work
cd /work
bash tests/run.sh
scripts/build.sh /out/'$name'
strip --strip-unneeded /out/'$name'
'
if [ "$libc" = musl ]; then
	# Mark the musl file: set byte 7 of the ELF header (EI_OSABI) to 0xff.
	# A glibc loader then refuses the file with one error line, and the
	# program runs without the library. A musl loader does not read this
	# byte and loads the file. Do this after strip.
	inner="$inner"'printf "\377" | dd of=/out/'$name' bs=1 seek=7 conv=notrunc status=none
'
fi

docker run --rm --platform "$platform" \
	-v "$here:/src:ro" -v "$outdir:/out" \
	"$image" sh -c "$setup && bash -c \"\$1\"" sh "$inner"
