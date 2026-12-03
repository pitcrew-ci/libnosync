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

#define EXPORT __attribute__((visibility("default")))

enum mode { MODE_OFF = 0, MODE_COUNT = 1, MODE_SKIP = 2 };

enum kind {
	K_FSYNC,
	K_FDATASYNC,
	K_SYNC,
	K_SYNCFS,
	K_MSYNC,
	K_SYNC_FILE_RANGE,
	K_OPEN_SYNC,
	K_COUNT
};

static const char *const kind_name[K_COUNT] = {
	"fsync", "fdatasync", "sync", "syncfs",
	"msync", "sync_file_range", "open_sync",
};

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

static int ready;          // 1 after init() completed
static int mode;           // enum mode
// Private copies of NOSYNC_DIR and of the program name. A program can
// overwrite its environment and argument area after the library loaded
// (PostgreSQL does this for the process title). Thus the library must
// not keep a pointer into that area. The library copies the strings at
// init and uses only the copies. REC_DIR_MAX leaves room for the file
// name, so that the full path always fits in PATH_MAX.
#define REC_DIR_MAX (PATH_MAX - 64)
#define COMM_MAX 64
static char recdir_buf[REC_DIR_MAX];
static const char *recdir; // NULL, or recdir_buf
static char comm_buf[COMM_MAX];

// Counters of this process. A forked child sets them to zero.
static uint64_t calls[K_COUNT];
static uint64_t nanos[K_COUNT];

// The record file, mapped into memory. NULL before the first call.
static char *rec;
static size_t rec_len;
static size_t rec_off[K_COUNT];
static int rec_failed;

// A small spin lock. It protects the counters and the record.
static int lock_word;

static void lock(void)
{
	while (__atomic_exchange_n(&lock_word, 1, __ATOMIC_ACQUIRE))
		;
}

static void unlock(void)
{
	__atomic_store_n(&lock_word, 0, __ATOMIC_RELEASE);
}

static void *next_sym(const char *name)
{
	return dlsym(RTLD_NEXT, name);
}

// A forked child has its own process ID. It must not write into the
// record of the parent. It starts with zero counters and a new record.
static void atfork_child(void)
{
	lock_word = 0;
	rec = NULL;
	rec_len = 0;
	rec_failed = 0;
	memset(calls, 0, sizeof(calls));
	memset(nanos, 0, sizeof(nanos));
}

// Copy the program name into comm_buf. Replace spaces, control
// characters and '|' with '_', so that the name is one field in a
// table.
static void copy_comm(void)
{
	const char *src = program_invocation_short_name;
	size_t i = 0;
	if (src)
		for (; src[i] && i + 1 < sizeof(comm_buf); i++) {
			unsigned char c = (unsigned char)src[i];
			comm_buf[i] = (c <= ' ' || c == '|' || c == 127) ? '_' : (char)c;
		}
	if (i == 0)
		comm_buf[i++] = '?';
	comm_buf[i] = '\0';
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

	const char *m = getenv("NOSYNC_MODE");
	if (m && strcmp(m, "skip") == 0)
		mode = MODE_SKIP;
	else if (m && strcmp(m, "count") == 0)
		mode = MODE_COUNT;
	else
		mode = MODE_OFF;

	copy_comm();

	// A NOSYNC_DIR that does not fit is not cut. The library makes no
	// record and writes one line to stderr.
	const char *d = getenv("NOSYNC_DIR");
	if (d && d[0]) {
		size_t dl = strlen(d);
		if (dl < sizeof(recdir_buf)) {
			memcpy(recdir_buf, d, dl + 1);
			recdir = recdir_buf;
		} else {
			static const char msg[] =
				"nosync: NOSYNC_DIR is too long; no records\n";
			recdir = NULL;
			ssize_t w = write(2, msg, sizeof(msg) - 1);
			(void)w; // Nothing to do when stderr fails.
		}
	}

	__atomic_store_n(&ready, 1, __ATOMIC_RELEASE);
}

__attribute__((constructor)) static void nosync_ctor(void)
{
	init();
	pthread_atfork(NULL, NULL, atfork_child);
}

static uint64_t now_ns(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec;
}

#define NUM_FMT "%020llu %020llu"
#define NUM_LEN 41

// Create the record file of this process. Call with the lock held.
static void rec_create(void)
{
	char path[PATH_MAX];
	char buf[1024];
	size_t len;
	int fd, n;

	rec_failed = 1; // Try one time only.
	if (!recdir || !real.open)
		return;

	n = snprintf(path, sizeof(path), "%s/%ld-%llu.rec", recdir,
		     (long)getpid(), (unsigned long long)now_ns());
	if (n < 0 || (size_t)n >= sizeof(path))
		return;

	n = snprintf(buf, sizeof(buf), "nosync-record 1\npid %ld\nmode %s\ncomm %s\n",
		     (long)getpid(), mode == MODE_SKIP ? "skip" : "count", comm_buf);
	if (n < 0)
		return;
	len = (size_t)n;
	for (int k = 0; k < K_COUNT; k++) {
		n = snprintf(buf + len, sizeof(buf) - len, "%s ", kind_name[k]);
		len += (size_t)n;
		rec_off[k] = len;
		n = snprintf(buf + len, sizeof(buf) - len, NUM_FMT "\n", 0ULL, 0ULL);
		len += (size_t)n;
	}

	// The real open() makes sure that this call is not counted.
	fd = real.open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
	if (fd < 0)
		return;
	if (write(fd, buf, len) != (ssize_t)len) {
		close(fd);
		return;
	}
	void *p = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	close(fd);
	if (p == MAP_FAILED)
		return;
	rec = p;
	rec_len = len;
	rec_failed = 0;
}

static void record(enum kind k, uint64_t ns)
{
	char tmp[NUM_LEN + 1];

	// A signal handler can call a sync function while this thread
	// holds the lock. Do not count that call, so that it cannot wait
	// for the lock forever.
	static __thread int busy;

	if (!recdir || busy)
		return;
	busy = 1;
	lock();
	calls[k]++;
	nanos[k] += ns;
	if (!rec && !rec_failed)
		rec_create();
	if (rec) {
		snprintf(tmp, sizeof(tmp), NUM_FMT, (unsigned long long)calls[k],
			 (unsigned long long)nanos[k]);
		memcpy(rec + rec_off[k], tmp, NUM_LEN);
	}
	unlock();
	busy = 0;
}

// Check that fd is an open file descriptor. A skipped call must still
// fail with EBADF for a bad descriptor, as the real call does.
static int fd_ok(int fd)
{
	return fcntl(fd, F_GETFD) != -1;
}

// Run a sync call that takes a file descriptor.
#define FD_SYNC_CALL(KIND, CALL, FD)                                \
	do {                                                        \
		init();                                             \
		if (mode == MODE_SKIP) {                            \
			if (!fd_ok(FD))                             \
				return -1;                          \
			record(KIND, 0);                            \
			return 0;                                   \
		}                                                   \
		if (mode == MODE_OFF)                               \
			return CALL;                                \
		uint64_t t0 = now_ns();                             \
		int r = CALL;                                       \
		int e = errno;                                      \
		record(KIND, now_ns() - t0);                        \
		errno = e;                                          \
		return r;                                           \
	} while (0)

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
