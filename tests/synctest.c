// SPDX-License-Identifier: Apache-2.0
//
// A test program for the nosync library. tests/run.sh runs it with
// and without the library. Each subcommand prints one or more lines
// that the script compares.

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#ifdef __APPLE__
#include <spawn.h>
#endif
#include <time.h>
#include <unistd.h>

static void die(const char *what)
{
	perror(what);
	exit(2);
}

static double now_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

static int open_rw(const char *path)
{
	int fd = open(path, O_RDWR | O_CREAT, 0644);
	if (fd < 0)
		die(path);
	return fd;
}

static void write_block(int fd, off_t off)
{
	char buf[4096];
	memset(buf, 'x', sizeof(buf));
	if (pwrite(fd, buf, sizeof(buf), off) != (ssize_t)sizeof(buf))
		die("pwrite");
}

// loop PATH N: write one block and call fsync, N times. Print the time
// in milliseconds.
static int cmd_loop(const char *path, int n)
{
	int fd = open_rw(path);
	double t0 = now_ms();
	for (int i = 0; i < n; i++) {
		write_block(fd, (off_t)i * 4096);
		if (fsync(fd) != 0)
			die("fsync");
	}
	printf("%.0f\n", now_ms() - t0);
	close(fd);
	return 0;
}

#ifdef __APPLE__
int fdatasync(int); // some SDKs have no declaration

#ifndef F_BARRIERFSYNC
#define F_BARRIERFSYNC 85
#endif
#endif

static const char *result(int r)
{
	static char buf[8][32];
	static int i;
	char *b = buf[i++ % 8];
	if (r == 0)
		snprintf(b, 32, "0");
	else if (errno == EINVAL)
		snprintf(b, 32, "EINVAL");
	else if (errno == ESPIPE)
		snprintf(b, 32, "ESPIPE");
	else if (errno == EBADF)
		snprintf(b, 32, "EBADF");
	else
		snprintf(b, 32, "errno%d", errno);
	return b;
}

// errors: call the sync functions on a pipe and on a bad descriptor.
// The real functions fail on a pipe. In skip mode they return 0. With a
// bad descriptor they fail with EBADF in all modes.
static int cmd_errors(void)
{
	int p[2];
	if (pipe(p) != 0)
		die("pipe");
#ifdef __APPLE__
	printf("pipe fsync=%s", result(fsync(p[1])));
	printf(" fdatasync=%s", result(fdatasync(p[1])));
	printf(" fullfsync=%s", result(fcntl(p[1], F_FULLFSYNC)));
	printf(" barrierfsync=%s\n", result(fcntl(p[1], F_BARRIERFSYNC)));
	printf("badfd fsync=%s", result(fsync(-1)));
	printf(" fdatasync=%s", result(fdatasync(-1)));
	printf(" fullfsync=%s", result(fcntl(-1, F_FULLFSYNC)));
	printf(" barrierfsync=%s\n", result(fcntl(-1, F_BARRIERFSYNC)));
#else
	printf("pipe fsync=%s", result(fsync(p[1])));
	printf(" fdatasync=%s", result(fdatasync(p[1])));
	printf(" sync_file_range=%s\n", result(sync_file_range(p[1], 0, 0, SYNC_FILE_RANGE_WRITE)));
	printf("badfd fsync=%s", result(fsync(-1)));
	printf(" fdatasync=%s", result(fdatasync(-1)));
	printf(" syncfs=%s", result(syncfs(-1)));
	printf(" sync_file_range=%s\n", result(sync_file_range(-1, 0, 0, 0)));
#endif
	return 0;
}

// all PATH: call each wrapped function one time.
static int cmd_all(const char *path)
{
	int fd = open_rw(path);
	write_block(fd, 0);
	if (fsync(fd) != 0)
		die("fsync");
	if (fdatasync(fd) != 0)
		die("fdatasync");
	sync();
#ifndef __APPLE__
	if (syncfs(fd) != 0)
		die("syncfs");
#endif
	void *m = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (m == MAP_FAILED)
		die("mmap");
	((char *)m)[0] = 'y';
	if (msync(m, 4096, MS_SYNC) != 0)
		die("msync");
	if (msync(m, 4096, MS_ASYNC) != 0) // not counted
		die("msync async");
	munmap(m, 4096);
#ifdef __APPLE__
	// The drive can refuse these calls (for example in a virtual
	// machine). The library counts the call in all cases.
	if (fcntl(fd, F_FULLFSYNC) != 0)
		perror("F_FULLFSYNC");
	if (fcntl(fd, F_BARRIERFSYNC) != 0)
		perror("F_BARRIERFSYNC");
#else
	if (sync_file_range(fd, 0, 4096, SYNC_FILE_RANGE_WRITE) != 0)
		die("sync_file_range");
#endif
	close(fd);
	fd = open(path, O_WRONLY | O_SYNC);
	if (fd < 0)
		die("open O_SYNC");
	close(fd);
	return 0;
}

static void show_fd(const char *label, int fd)
{
	struct stat st;
	int fl = fcntl(fd, F_GETFL);
	if (fl < 0 || fstat(fd, &st) != 0)
		die("fcntl/fstat");
	printf("%s sync=%d dsync=%d mode=%04o\n", label,
	       (fl & O_SYNC) == O_SYNC, (fl & O_DSYNC) == O_DSYNC,
	       (unsigned)(st.st_mode & 07777));
	close(fd);
}

// oflags DIR: open new files with O_SYNC or O_DSYNC and a mode. Print
// the flags that the kernel keeps and the mode of the file.
static int cmd_oflags(const char *dir)
{
	char p[4096];
	int dfd = open(dir, O_RDONLY | O_DIRECTORY);
	if (dfd < 0)
		die(dir);
	umask(0);

	snprintf(p, sizeof(p), "%s/o1", dir);
	unlink(p);
	show_fd("open", open(p, O_WRONLY | O_CREAT | O_SYNC, 0640));

	unlink(p);
	show_fd("open-dsync", open(p, O_WRONLY | O_CREAT | O_DSYNC, 0604));

	unlinkat(dfd, "o2", 0);
	show_fd("openat", openat(dfd, "o2", O_WRONLY | O_CREAT | O_EXCL | O_SYNC, 0751));

	// No O_CREAT: the program passes no mode argument.
	show_fd("open-nocreat", open(p, O_RDONLY | O_SYNC));
	close(dfd);
	return 0;
}

// fork PATH: the parent calls fsync one time. The child calls it two
// times and ends with _exit(). Each process must have its own record.
static int cmd_fork(const char *path)
{
	int fd = open_rw(path);
	write_block(fd, 0);
	fsync(fd);
	pid_t pid = fork();
	if (pid < 0)
		die("fork");
	if (pid == 0) {
		fsync(fd);
		fsync(fd);
		_exit(0);
	}
	int st;
	waitpid(pid, &st, 0);
	return WIFEXITED(st) && WEXITSTATUS(st) == 0 ? 0 : 1;
}

#ifdef __APPLE__
// fcntl FILE: call the fcntl commands that the library must pass
// through. Print "fcntl ok" or the first failure.
static int cmd_fcntl(const char *path)
{
	int fd = open_rw(path);
	int fl = fcntl(fd, F_GETFL);
	if (fl < 0)
		return printf("fcntl F_GETFL failed\n"), 1;
	if (fcntl(fd, F_SETFL, fl | O_NONBLOCK) != 0)
		return printf("fcntl F_SETFL (set) failed\n"), 1;
	if (!(fcntl(fd, F_GETFL) & O_NONBLOCK))
		return printf("fcntl F_SETFL did not set O_NONBLOCK\n"), 1;
	if (fcntl(fd, F_SETFL, fl) != 0)
		return printf("fcntl F_SETFL (clear) failed\n"), 1;
	if (fcntl(fd, F_GETFL) & O_NONBLOCK)
		return printf("fcntl F_SETFL did not clear O_NONBLOCK\n"), 1;

	char buf[PATH_MAX];
	if (fcntl(fd, F_GETPATH, buf) != 0)
		return printf("fcntl F_GETPATH failed\n"), 1;
	const char *base = strrchr(path, '/');
	base = base ? base + 1 : path;
	size_t bl = strlen(base), pl = strlen(buf);
	if (pl < bl || strcmp(buf + pl - bl, base) != 0)
		return printf("fcntl F_GETPATH wrong path\n"), 1;

	struct flock fk;
	memset(&fk, 0, sizeof(fk));
	fk.l_type = F_WRLCK;
	fk.l_whence = SEEK_SET;
	if (fcntl(fd, F_SETLK, &fk) != 0)
		return printf("fcntl F_SETLK failed\n"), 1;
	memset(&fk, 0, sizeof(fk));
	fk.l_type = F_WRLCK;
	fk.l_whence = SEEK_SET;
	if (fcntl(fd, F_GETLK, &fk) != 0)
		return printf("fcntl F_GETLK failed\n"), 1;
	close(fd);
	printf("fcntl ok\n");
	return 0;
}
#endif

#ifdef __APPLE__
extern char **environ;

// spawn FILE: call fsync one time, run system("exit 0"), then start
// this program with "all" through posix_spawn. Print both statuses.
// The library must not stop these children (see NOSYNC_INHERIT).
static int cmd_spawn(const char *self, const char *path)
{
	int fd = open_rw(path);
	write_block(fd, 0);
	fsync(fd);
	close(fd);
	int sys = system("exit 0");

	char path2[4096];
	snprintf(path2, sizeof(path2), "%s.child", path);
	char *args[] = { (char *)self, (char *)"all", path2, NULL };
	pid_t pid;
	int child = -1;
	if (posix_spawn(&pid, self, NULL, NULL, args, environ) == 0) {
		int st;
		if (waitpid(pid, &st, 0) == pid)
			child = st;
	}
	printf("system=%d child=%d\n", sys, child);
	return 0;
}
#endif
// clobber PATH: overwrite the argument and environment strings with NUL
// bytes, as the process title code of PostgreSQL does. Then the parent
// calls fsync one time and a forked child calls it two times. Do not
// call getenv after the overwrite.
static int cmd_clobber(char **argv, char **envp, const char *path)
{
	char *lo = argv[0];
	char *hi = lo;
	for (char **a = argv; *a; a++)
		if (*a + strlen(*a) + 1 > hi)
			hi = *a + strlen(*a) + 1;
	for (char **e = envp; *e; e++)
		if (*e + strlen(*e) + 1 > hi)
			hi = *e + strlen(*e) + 1;
	int fd = open_rw(path);
	write_block(fd, 0);
	memset(lo, 0, (size_t)(hi - lo));
	fsync(fd);
	pid_t pid = fork();
	if (pid < 0)
		die("fork");
	if (pid == 0) {
		fsync(fd);
		fsync(fd);
		_exit(0);
	}
	int st;
	waitpid(pid, &st, 0);
	return WIFEXITED(st) && WEXITSTATUS(st) == 0 ? 0 : 1;
}

static const char *thr_path;
static int thr_n;

static void *thr_main(void *arg)
{
	char p[4096];
	snprintf(p, sizeof(p), "%s.%ld", thr_path, (long)arg);
	int fd = open_rw(p);
	for (int i = 0; i < thr_n; i++) {
		write_block(fd, 0);
		fdatasync(fd);
	}
	close(fd);
	return NULL;
}

// threads PATH T N: T threads call fdatasync N times each.
static int cmd_threads(const char *path, int t, int n)
{
	pthread_t th[64];
	if (t > 64)
		t = 64;
	thr_path = path;
	thr_n = n;
	for (long i = 0; i < t; i++)
		pthread_create(&th[i], NULL, thr_main, (void *)i);
	for (int i = 0; i < t; i++)
		pthread_join(th[i], NULL);
	return 0;
}

int main(int argc, char **argv, char **envp)
{
	if (argc >= 3 && strcmp(argv[1], "clobber") == 0)
		return cmd_clobber(argv, envp, argv[2]);
	if (argc >= 4 && strcmp(argv[1], "loop") == 0)
		return cmd_loop(argv[2], atoi(argv[3]));
	if (argc >= 2 && strcmp(argv[1], "errors") == 0)
		return cmd_errors();
	if (argc >= 3 && strcmp(argv[1], "all") == 0)
		return cmd_all(argv[2]);
#ifdef __APPLE__
	if (argc >= 3 && strcmp(argv[1], "spawn") == 0)
		return cmd_spawn(argv[0], argv[2]);
	if (argc >= 3 && strcmp(argv[1], "fcntl") == 0)
		return cmd_fcntl(argv[2]);
#endif
	if (argc >= 3 && strcmp(argv[1], "oflags") == 0)
		return cmd_oflags(argv[2]);
	if (argc >= 3 && strcmp(argv[1], "fork") == 0)
		return cmd_fork(argv[2]);
	if (argc >= 5 && strcmp(argv[1], "threads") == 0)
		return cmd_threads(argv[2], atoi(argv[3]), atoi(argv[4]));
	fprintf(stderr, "usage: synctest loop|errors|all|oflags|fork|threads|fcntl|spawn ...\n");
	return 2;
}
