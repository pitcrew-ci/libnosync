// SPDX-License-Identifier: Apache-2.0
//
// A test program that uses the SQLite of the system. It makes a database
// and 10 inserts, each in its own transaction.
// Usage: sqlitesync DATABASE [full]
// The argument "full" turns on PRAGMA fullfsync.

#include <sqlite3.h>
#include <stdio.h>
#include <string.h>

static int run(sqlite3 *db, const char *sql)
{
	char *err = NULL;
	if (sqlite3_exec(db, sql, NULL, NULL, &err) != SQLITE_OK) {
		fprintf(stderr, "sqlite: %s: %s\n", sql, err ? err : "error");
		sqlite3_free(err);
		return 1;
	}
	return 0;
}

int main(int argc, char **argv)
{
	sqlite3 *db;
	if (argc < 2) {
		fprintf(stderr, "usage: sqlitesync DATABASE [full]\n");
		return 2;
	}
	if (sqlite3_open(argv[1], &db) != SQLITE_OK) {
		fprintf(stderr, "sqlite: cannot open %s\n", argv[1]);
		return 1;
	}
	if (run(db, "PRAGMA synchronous=FULL"))
		return 1;
	if (argc >= 3 && strcmp(argv[2], "full") == 0 && run(db, "PRAGMA fullfsync=ON"))
		return 1;
	if (run(db, "CREATE TABLE IF NOT EXISTS t (n INTEGER)"))
		return 1;
	for (int i = 0; i < 10; i++)
		if (run(db, "INSERT INTO t VALUES (1)"))
			return 1;
	sqlite3_close(db);
	return 0;
}
