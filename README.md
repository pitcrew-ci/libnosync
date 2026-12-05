<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/brand/banner-dark.svg">
  <img src=".github/brand/banner.svg" alt="PitCrew libnosync" width="100%">
</picture>

# libnosync

A small preload library for Linux and macOS. It skips or counts `fsync` and other
sync calls in the programs that you start with it.

Many tools call `fsync` to make data safe from a power loss: package
managers, databases, compilers, `git`. A CI machine is deleted after
the job, so this safety often has no value there. Each call can wait
for the disk for milliseconds.

## Modes

The environment variable `NOSYNC_MODE` selects the mode.

| Value | Effect |
|---|---|
| `skip` | The sync calls return at once. The open calls remove `O_SYNC` and `O_DSYNC` from the flags. |
| `count` | The sync calls run as usual. The library counts each call and its time. |
| `off` | Any other value, or not set. The library does nothing. |

## Environment interface

- `NOSYNC_MODE`: `skip`, `count` or `off`.
- `NOSYNC_DIR`: a directory for the record files. When it is set and the
  mode is `skip` or `count`, each process writes one record file there.
  When the directory does not exist or is not writable, the process
  runs and writes no record. The library prints no error.

## Record format

Each record is a text file with the name `*.rec`. The first line is
`nosync-record 1`. The next lines give `pid`, `mode` and `comm` (the
program name). Then one line for each kind of call holds the number
and the time of the calls. The library maps the file into
memory and updates the numbers in place. A record stays readable when
the process ends with `exec`, `_exit` or a kill.

`scripts/report.sh RECORD_DIR [MAX_ROWS]` sums the records by program
name and prints a Markdown table.

## Release files

Each release has five library files. Each file has a `.sha256` file in
`sha256sum` format. The file `SHA256SUMS` lists all five.

- `libnosync-glibc-x86_64.so`
- `libnosync-glibc-aarch64.so`
- `libnosync-musl-x86_64.so`
- `libnosync-musl-aarch64.so`
- `libnosync-macos-universal.dylib`

The glibc files are built in Ubuntu 22.04 (glibc 2.35). They load on
that release and on newer ones. The musl files are built in Alpine.

## Use

Download the file for your libc and CPU. Check the SHA-256 sum. Then
set `LD_PRELOAD`:

```sh
sha256sum -c libnosync-glibc-x86_64.so.sha256
LD_PRELOAD=$PWD/libnosync-glibc-x86_64.so NOSYNC_MODE=skip make test
```

To count the calls and show a table:

```sh
mkdir -p /tmp/rec
LD_PRELOAD=$PWD/libnosync-glibc-x86_64.so NOSYNC_MODE=count NOSYNC_DIR=/tmp/rec make test
scripts/report.sh /tmp/rec
```

## macOS

The file `libnosync-macos-universal.dylib` has an `arm64` slice and an
`x86_64` slice. It needs macOS 11 or newer. It has an ad-hoc signature.
The library uses the dyld interpose section. A program loads it
through `DYLD_INSERT_LIBRARIES`:

```sh
shasum -a 256 -c libnosync-macos-universal.dylib.sha256
DYLD_INSERT_LIBRARIES=$PWD/libnosync-macos-universal.dylib NOSYNC_MODE=skip ./run-tests
```

The modes, `NOSYNC_DIR` and the record format are the same as on Linux.
The macOS library counts seven kinds of call: `fsync`, `fdatasync`,
`sync`, `msync`, `open_sync`, `fullfsync` and `barrierfsync`. The kinds
`fullfsync` and `barrierfsync` are the `fcntl` calls with `F_FULLFSYNC`
and `F_BARRIERFSYNC`. The other `fcntl` commands pass through and are
not counted.

The library works for the program that you start. A program that this
program starts does not get the library. At load time the library
removes its own entry from `DYLD_INSERT_LIBRARIES`, so `system()`,
`posix_spawn()` and `exec` start their children without it. A forked
child keeps the library. Do not start `make` or a shell script this
way: the library does not reach the programs that they start.

A launcher starts the real program with `exec`. The real program then
has no library. The `python3` of Homebrew is a launcher.
`NOSYNC_INHERIT=1` keeps the library for one more program. The value is
a count from 1 to 8. Each program that loads the library lowers it by
one. A system program such as `/bin/sh` can stop when it gets the
library (see below).

Limits:

- On Apple silicon some system programs stop with exit code 134 when
  you insert the library (`/bin/sync` and `/usr/bin/env`; `/bin/sh` on
  macOS 15). These programs are `arm64e` programs, and the library has
  no `arm64e` slice. This is the probable cause, but it is not proved:
  `/bin/bash` and `/bin/zsh` are also `arm64e` programs, and they load
  the library. On an Intel Mac the system programs load the library. This was
  measured on three GitHub runners: `macos-15`, `macos-26` and
  `macos-15-intel`. SIP was off on all of them. A Mac with SIP on is not
  measured.
- `/bin/bash` and `/bin/zsh` can pass the variable to their child
  programs. Do not depend on a shell to remove it. Start the target
  program directly. Use the Bash form `VAR=value program`. Do not use
  `env VAR=value program`.
- A program with the hardened runtime and no entitlement for library
  injection ignores `DYLD_INSERT_LIBRARIES`.
- Do not set `DYLD_INSERT_LIBRARIES` for the whole session. Set it for
  one command.

Not tested: the `$NOCANCEL` variants and `aio_fsync`.

## Safety

- In `skip` mode the data stays in memory until the kernel writes it.
  When the machine stops without a clean shutdown, recent writes can be
  lost. Do not use `skip` for data that must survive the job.
- A setuid program: the loader ignores `LD_PRELOAD`. Nothing breaks, and
  the library has no effect. There is no automatic test for this.

## Blind spots

The library works only for programs that call the libc functions.

- Static binaries do not load preload libraries. They run normally and
  make no record. Go programs make system calls directly, so the
  library has no effect on them.
- Setuid programs ignore `LD_PRELOAD`.
- `io_uring` sync operations do not go through libc. The library does
  not see them.
- A musl file in a glibc process: the musl file has byte 7 of the ELF
  header (`EI_OSABI`) set to `0xff`. The glibc loader refuses it, prints
  one line such as `ERROR: ld.so: object '...' from LD_PRELOAD cannot be
  preloaded (ELF file OS ABI invalid): ignored.` on stderr, and the
  program runs without the library. This was measured on glibc 2.31,
  2.35 and the host glibc, on x86_64 only. aarch64 is not measured. The
  line appears once for each process.
- A glibc file in a musl process stops the process with exit 127: the
  musl loader cannot resolve the glibc symbols. Choose the file by the
  libc of the target. The caller (`pit`) must detect the libc first, for
  example by the file `/lib/ld-musl-<arch>.so.1`, before it sets
  `LD_PRELOAD`.
- A 32-bit program cannot load a 64-bit library.
- `sudo` removes `LD_PRELOAD` from the environment.

## Development

- `tests/run.sh` builds the library and a test program, and checks each
  mode. Set `NOSYNC_TEST_DIR` to a directory on a real disk. On tmpfs,
  `fsync` costs nothing, and the time check is not done.
- `tests/libc-mismatch.sh` checks a musl library in a glibc process and
  a static program.
- `tests/bench.sh [ROWS]` runs a `sqlite3` benchmark.
- `tests/run-macos.sh` builds the macOS library and a test program, and
  checks each mode. Run it on macOS. `tests/limits-macos.sh` prints one
  `ASSUMPTION` line for each limit of the macOS library.
- `scripts/build-macos.sh OUTPUT.dylib` builds the macOS library.
- `scripts/build.sh OUTPUT.so` builds the library. `CC` and `CFLAGS`
  change the compiler and the flags.
- `scripts/build-in-docker.sh LIBC ARCH OUTDIR` builds in a container.
  `LIBC` is `glibc` or `musl`. `ARCH` is `x86_64` or `aarch64`.

## Credits

This library builds on the idea of libeatmydata by Stewart Smith and of
nosync by Mikolaj Izdebski. It is an independent implementation. It
shares no code with them.

## License

Apache License 2.0. See [LICENSE](LICENSE).
