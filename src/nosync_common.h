// SPDX-License-Identifier: Apache-2.0
//
// The record code of the nosync library. Each platform file includes this
// header one time. It holds the mode, the counters, the record file and
// the macro for the sync calls that take a file descriptor.
//
// Before the include, the platform file must define NOSYNC_KINDS(X): a
// list of X(enumerator, "name") items, one for each kind of call that the
// library counts. The platform file must also define the two static
// functions that this header declares.

#ifndef NOSYNC_COMMON_H
#define NOSYNC_COMMON_H

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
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

#define NOSYNC_KIND_ENUM(id, name) id,
#define NOSYNC_KIND_NAME(id, name) name,

enum kind { NOSYNC_KINDS(NOSYNC_KIND_ENUM) K_COUNT };

static const char *const kind_name[K_COUNT] = { NOSYNC_KINDS(NOSYNC_KIND_NAME) };

// The platform file defines these two functions.
// Open a file with the real open(), so that the call is not counted.
// Return -1 when the real function is not known.
static int nosync_real_open(const char *path, int flags, mode_t mode);
// The short name of the program.
static const char *nosync_progname(void);

static int mode; // enum mode
// Private copies of NOSYNC_DIR and of the program name. A program can
// overwrite its environment and argument area after the library loaded
// (PostgreSQL does this for the process title). Thus the library must
// not keep a pointer into that area. It copies the strings at init and
// uses only the copies. REC_DIR_MAX leaves room for the file name, so
// that the full path always fits in PATH_MAX.
#define REC_DIR_MAX (PATH_MAX - 64)
#define COMM_MAX 64
static char recdir_buf[REC_DIR_MAX];
static const char *recdir; // NULL, or recdir_buf
static char comm_buf[COMM_MAX];

// Copy the program name into comm_buf. Replace spaces, control
// characters and '|' with '_', so that the name is one field in a
// table.
static void copy_comm(void)
{
	const char *src = nosync_progname();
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

// Read NOSYNC_MODE and NOSYNC_DIR. Copy NOSYNC_DIR and the program name.
static void nosync_load_env(void)
{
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
}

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
	if (!recdir)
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

	// The real open makes sure that this call is not counted.
	fd = nosync_real_open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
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

#endif
