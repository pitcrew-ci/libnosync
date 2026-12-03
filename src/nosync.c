// SPDX-License-Identifier: Apache-2.0
//
// nosync: an LD_PRELOAD library that skips or counts sync calls.
//
// The library wraps these libc functions:
//   fsync, fdatasync, sync, syncfs, msync (MS_SYNC), sync_file_range,
//   and open, open64, openat, openat64 and their fortify variants
//   (for the O_SYNC and O_DSYNC flags).
//
// The environment variable NOSYNC_MODE selects the mode:
//   skip   The sync calls return at once. The open calls remove
//          O_SYNC and O_DSYNC from the flags.
//   count  The library calls the real function. It counts each call
//          and the time of each call.
//   off    (or any other value, or not set) The library calls the real
//          function and does nothing else.
//
// When NOSYNC_DIR is set and the mode is skip or count, each process
// writes one record file into that directory. The process creates the
// file at its first sync call. The file is a small text file with fixed
// field widths. The library maps the file into memory and updates the
// numbers in place. Thus the record stays correct when the process
// ends with _exit() or exec(), or when it is killed.
//
// The library uses only these libc interfaces: dlsym(RTLD_NEXT),
// mmap, clock_gettime, pthread_atfork, fcntl, close, write, getpid,
// getenv, snprintf and strcmp. It also reads program_invocation_short_name,
// a GNU extension that musl provides too. The library copies the values
// of getenv and of program_invocation_short_name at init. It keeps no
// pointer into the environment or argument area. Keep this list short: it is the
// part of the code that depends on the libc.

#define _GNU_SOURCE
#undef _FORTIFY_SOURCE

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define NOSYNC_KINDS(X)                                                   \
	X(K_FSYNC, "fsync")                                               \
	X(K_FDATASYNC, "fdatasync")                                       \
	X(K_SYNC, "sync")                                                 \
	X(K_SYNCFS, "syncfs")                                             \
	X(K_MSYNC, "msync")                                               \
	X(K_SYNC_FILE_RANGE, "sync_file_range")                           \
	X(K_OPEN_SYNC, "open_sync")

// The real functions, from the next object in the search order.
static struct {
	int (*fsync)(int);
	int (*fdatasync)(int);
	void (*sync)(void);
	int (*syncfs)(int);
	int (*msync)(void *, size_t, int);
	int (*sync_file_range)(int, off_t, off_t, unsigned int);
	int (*open)(const char *, int, ...);
	int (*open64)(const char *, int, ...);
	int (*openat)(int, const char *, int, ...);
	int (*openat64)(int, const char *, int, ...);
	int (*open_2)(const char *, int);
	int (*open64_2)(const char *, int);
	int (*openat_2)(int, const char *, int);
	int (*openat64_2)(int, const char *, int);
} real;

static int ready; // 1 after init() completed

static int nosync_real_open(const char *path, int flags, mode_t mode)
{
	return real.open ? real.open(path, flags, mode) : -1;
}

static const char *nosync_progname(void)
{
	return program_invocation_short_name;
}

#include "nosync_common.h"

static void *next_sym(const char *name)
{
	return dlsym(RTLD_NEXT, name);
}

static void init(void)
{
	if (__atomic_load_n(&ready, __ATOMIC_ACQUIRE))
		return;

	// Two threads can run this code at the same time. Both store the
	// same values, so that is safe.
	real.fsync = next_sym("fsync");
	real.fdatasync = next_sym("fdatasync");
	real.sync = next_sym("sync");
	real.syncfs = next_sym("syncfs");
	real.msync = next_sym("msync");
	real.sync_file_range = next_sym("sync_file_range");
	real.open = next_sym("open");
	real.open64 = next_sym("open64");
	real.openat = next_sym("openat");
	real.openat64 = next_sym("openat64");
	real.open_2 = next_sym("__open_2");
	real.open64_2 = next_sym("__open64_2");
	real.openat_2 = next_sym("__openat_2");
	real.openat64_2 = next_sym("__openat64_2");

	nosync_load_env();

	__atomic_store_n(&ready, 1, __ATOMIC_RELEASE);
}

__attribute__((constructor)) static void nosync_ctor(void)
{
	init();
	pthread_atfork(NULL, NULL, atfork_child);
}

#define NOSYS(fn) ((fn) ? 0 : (errno = ENOSYS, 1))

EXPORT int fsync(int fd)
{
	init();
	if (NOSYS(real.fsync))
		return -1;
	FD_SYNC_CALL(K_FSYNC, real.fsync(fd), fd);
}

EXPORT int fdatasync(int fd)
{
	init();
	if (NOSYS(real.fdatasync))
		return -1;
	FD_SYNC_CALL(K_FDATASYNC, real.fdatasync(fd), fd);
}

EXPORT int syncfs(int fd)
{
	init();
	if (NOSYS(real.syncfs))
		return -1;
	FD_SYNC_CALL(K_SYNCFS, real.syncfs(fd), fd);
}

EXPORT int sync_file_range(int fd, off_t off, off_t n, unsigned int flags)
{
	init();
	if (NOSYS(real.sync_file_range))
		return -1;
	FD_SYNC_CALL(K_SYNC_FILE_RANGE, real.sync_file_range(fd, off, n, flags), fd);
}

EXPORT void sync(void)
{
	init();
	if (!real.sync)
		return;
	if (mode == MODE_SKIP) {
		record(K_SYNC, 0);
		return;
	}
	if (mode == MODE_OFF) {
		real.sync();
		return;
	}
	uint64_t t0 = now_ns();
	real.sync();
	record(K_SYNC, now_ns() - t0);
}

EXPORT int msync(void *addr, size_t len, int flags)
{
	init();
	if (NOSYS(real.msync))
		return -1;
	if (mode == MODE_OFF || !(flags & MS_SYNC))
		return real.msync(addr, len, flags);
	if (mode == MODE_SKIP) {
		// MS_ASYNC does not wait. The real call still checks the
		// arguments, so a bad address still gives an error.
		int r = real.msync(addr, len, (flags & ~MS_SYNC) | MS_ASYNC);
		int e = errno;
		record(K_MSYNC, 0);
		errno = e;
		return r;
	}
	uint64_t t0 = now_ns();
	int r = real.msync(addr, len, flags);
	int e = errno;
	record(K_MSYNC, now_ns() - t0);
	errno = e;
	return r;
}

// open and openat: the mode argument is present only when the flags
// contain O_CREAT or O_TMPFILE. See open(2).
static int needs_mode(int flags)
{
	return (flags & O_CREAT) || (flags & O_TMPFILE) == O_TMPFILE;
}

// Look at the flags of an open call. Count O_SYNC and O_DSYNC. In skip
// mode, return the flags without them.
static int open_flags(int flags)
{
	init();
	if (mode == MODE_OFF || !(flags & (O_SYNC | O_DSYNC)))
		return flags;
	record(K_OPEN_SYNC, 0);
	if (mode == MODE_SKIP)
		flags &= ~(O_SYNC | O_DSYNC);
	return flags;
}

#define OPEN_WRAPPER(NAME)                                       \
	EXPORT int NAME(const char *path, int flags, ...)        \
	{                                                        \
		mode_t m = 0;                                    \
		if (needs_mode(flags)) {                         \
			va_list ap;                              \
			va_start(ap, flags);                     \
			m = (mode_t)va_arg(ap, int);             \
			va_end(ap);                              \
		}                                                \
		flags = open_flags(flags);                       \
		if (NOSYS(real.NAME))                            \
			return -1;                               \
		return real.NAME(path, flags, m);                \
	}

#define OPENAT_WRAPPER(NAME)                                         \
	EXPORT int NAME(int dirfd, const char *path, int flags, ...) \
	{                                                            \
		mode_t m = 0;                                        \
		if (needs_mode(flags)) {                             \
			va_list ap;                                  \
			va_start(ap, flags);                         \
			m = (mode_t)va_arg(ap, int);                 \
			va_end(ap);                                  \
		}                                                    \
		flags = open_flags(flags);                           \
		if (NOSYS(real.NAME))                                \
			return -1;                                   \
		return real.NAME(dirfd, path, flags, m);             \
	}

OPEN_WRAPPER(open)
OPEN_WRAPPER(open64)
OPENAT_WRAPPER(openat)
OPENAT_WRAPPER(openat64)

// The fortify variants. A program built with _FORTIFY_SOURCE calls them
// when the flags do not need a mode argument.
EXPORT int __open_2(const char *path, int flags)
{
	flags = open_flags(flags);
	if (NOSYS(real.open_2))
		return -1;
	return real.open_2(path, flags);
}

EXPORT int __open64_2(const char *path, int flags)
{
	flags = open_flags(flags);
	if (NOSYS(real.open64_2))
		return -1;
	return real.open64_2(path, flags);
}

EXPORT int __openat_2(int dirfd, const char *path, int flags)
{
	flags = open_flags(flags);
	if (NOSYS(real.openat_2))
		return -1;
	return real.openat_2(dirfd, path, flags);
}

EXPORT int __openat64_2(int dirfd, const char *path, int flags)
{
	flags = open_flags(flags);
	if (NOSYS(real.openat64_2))
		return -1;
	return real.openat64_2(dirfd, path, flags);
}
