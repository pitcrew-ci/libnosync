// SPDX-License-Identifier: Apache-2.0
//
// nosync for macOS: a library that skips or counts sync calls.
//
// The library uses the dyld interpose section (__DATA,__interpose). A
// program loads it with DYLD_INSERT_LIBRARIES. dyld replaces each listed
// function in all other images. dyld does not replace the function in
// the image that holds the pairs. Thus a wrapper calls the real function
// by its normal name, and dlsym(RTLD_NEXT) is not necessary.
//
// The library wraps these functions:
//   fsync, fdatasync, sync, msync (MS_SYNC), open and openat (for the
//   O_SYNC and O_DSYNC flags), and fcntl with F_FULLFSYNC and
//   F_BARRIERFSYNC.
//
// NOSYNC_MODE and NOSYNC_DIR work as in src/nosync.c. The record format
// is the same. See src/nosync_common.h.
//
// Not wrapped: the $NOCANCEL variants and aio_fsync.

#include <errno.h>
#include <fcntl.h>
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
	X(K_MSYNC, "msync")                                               \
	X(K_OPEN_SYNC, "open_sync")                                       \
	X(K_FULLFSYNC, "fullfsync")                                       \
	X(K_BARRIERFSYNC, "barrierfsync")

// Some SDKs have no declaration of fdatasync.
int fdatasync(int);

#ifndef F_BARRIERFSYNC
#define F_BARRIERFSYNC 85
#endif

static int nosync_real_open(const char *path, int flags, mode_t mode)
{
	return open(path, flags, mode);
}

static const char *nosync_progname(void)
{
	return getprogname();
}

#include "nosync_common.h"

#define NOSYNC_INTERPOSE(repl, orig)                                      \
	__attribute__((used)) static const struct {                        \
		const void *replacement;                                   \
		const void *replacee;                                      \
	} nosync_interpose_##orig                                          \
		__attribute__((section("__DATA,__interpose"))) = {         \
		(const void *)(unsigned long)&repl,                        \
		(const void *)(unsigned long)&orig                         \
	}

__attribute__((constructor)) static void nosync_ctor(void)
{
	nosync_load_env();
	pthread_atfork(NULL, NULL, atfork_child);
}

static int nosync_fsync(int fd)
{
	FD_SYNC_CALL(K_FSYNC, fsync(fd), fd);
}
NOSYNC_INTERPOSE(nosync_fsync, fsync);

static int nosync_fdatasync(int fd)
{
	FD_SYNC_CALL(K_FDATASYNC, fdatasync(fd), fd);
}
NOSYNC_INTERPOSE(nosync_fdatasync, fdatasync);

static int nosync_fcntl(int fd, int cmd, ...)
{
	va_list ap;
	va_start(ap, cmd);
	long arg = va_arg(ap, long);
	va_end(ap);
	if (cmd == F_FULLFSYNC)
		FD_SYNC_CALL(K_FULLFSYNC, fcntl(fd, cmd, arg), fd);
	if (cmd == F_BARRIERFSYNC)
		FD_SYNC_CALL(K_BARRIERFSYNC, fcntl(fd, cmd, arg), fd);
	return fcntl(fd, cmd, arg);
}
NOSYNC_INTERPOSE(nosync_fcntl, fcntl);

static void nosync_sync(void)
{
	if (mode == MODE_SKIP) {
		record(K_SYNC, 0);
		return;
	}
	if (mode == MODE_OFF) {
		sync();
		return;
	}
	uint64_t t0 = now_ns();
	sync();
	record(K_SYNC, now_ns() - t0);
}
NOSYNC_INTERPOSE(nosync_sync, sync);

static int nosync_msync(void *addr, size_t len, int flags)
{
	if (mode == MODE_OFF || !(flags & MS_SYNC))
		return msync(addr, len, flags);
	if (mode == MODE_SKIP) {
		// MS_ASYNC does not wait. The real call still checks the
		// arguments, so a bad address still gives an error.
		int r = msync(addr, len, (flags & ~MS_SYNC) | MS_ASYNC);
		int e = errno;
		record(K_MSYNC, 0);
		errno = e;
		return r;
	}
	uint64_t t0 = now_ns();
	int r = msync(addr, len, flags);
	int e = errno;
	record(K_MSYNC, now_ns() - t0);
	errno = e;
	return r;
}
NOSYNC_INTERPOSE(nosync_msync, msync);

// Look at the flags of an open call. Count O_SYNC and O_DSYNC. In skip
// mode, return the flags without them.
static int open_flags(int flags)
{
	if (mode == MODE_OFF || !(flags & (O_SYNC | O_DSYNC)))
		return flags;
	record(K_OPEN_SYNC, 0);
	if (mode == MODE_SKIP)
		flags &= ~(O_SYNC | O_DSYNC);
	return flags;
}

// The mode argument is present only when the flags contain O_CREAT.
static int nosync_open(const char *path, int flags, ...)
{
	mode_t m = 0;
	if (flags & O_CREAT) {
		va_list ap;
		va_start(ap, flags);
		m = (mode_t)va_arg(ap, int);
		va_end(ap);
	}
	return open(path, open_flags(flags), m);
}
NOSYNC_INTERPOSE(nosync_open, open);

static int nosync_openat(int dirfd, const char *path, int flags, ...)
{
	mode_t m = 0;
	if (flags & O_CREAT) {
		va_list ap;
		va_start(ap, flags);
		m = (mode_t)va_arg(ap, int);
		va_end(ap);
	}
	return openat(dirfd, path, open_flags(flags), m);
}
NOSYNC_INTERPOSE(nosync_openat, openat);
