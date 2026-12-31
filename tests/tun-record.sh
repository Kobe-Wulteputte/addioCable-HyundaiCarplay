#!/bin/sh
# tests/tun-record.sh - a record to the bridge that was cut off, because the bridge did not read for a second, must
# not take the records after it along. Runs tun_send() of vendor/cpaac.c on a real pipe.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
{
	cat <<'C'
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#define L(...) ((void)0)
static pthread_mutex_t g_tun_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_tun_up = -1;
static void tun_open(void) { }
C
	awk '/^static size_t g_tun_owed/ { print } /^static int tun_send\(/ { on = 1 } on { print } on && /^}/ { exit }' "$ROOT/vendor/cpaac.c"
	cat <<'C'
static unsigned char all[1 << 22], big[60000];
int main(void)
{
	int p[2];
	if (pipe(p)) return 1;
	fcntl(p[0], F_SETFL, O_NONBLOCK), fcntl(p[1], F_SETFL, O_NONBLOCK);
	g_tun_up = p[1];
	memset(big, 0x55, sizeof big);
	int lost = 0;
	for (int i = 0; i < 4; i++) lost += tun_send(2, big, sizeof big) != 0;	/* nobody reads: the pipe fills up */
	size_t n = 0;
	ssize_t r;
	while ((r = read(p[0], all + n, sizeof all - n)) > 0) n += (size_t)r;	/* now the bridge reads again */
	if (tun_send(3, NULL, 0) || tun_send(1, NULL, 0)) { puts("FAIL: not sent after the bridge came back"); return 1; }
	while ((r = read(p[0], all + n, sizeof all - n)) > 0) n += (size_t)r;
	char kinds[32] = "";
	size_t at = 0;
	while (at + 5 <= n) {
		size_t len = (size_t)all[at + 1] << 24 | (size_t)all[at + 2] << 16 | (size_t)all[at + 3] << 8 | all[at + 4];
		if (all[at] < 1 || all[at] > 4 || len > sizeof big || strlen(kinds) > 20) { puts("FAIL: the bridge reads garbage"); return 1; }
		sprintf(kinds + strlen(kinds), "%d", all[at]);
		at += 5 + len;
	}
	size_t k = strlen(kinds);
	if (!lost || at != n || k < 3 || strcmp(kinds + k - 2, "31")) { printf("FAIL: lost %d, records %s, %zu of %zu bytes\n", lost, kinds, at, n); return 1; }
	puts("tun-record: ok");
	return 0;
}
C
} > "$TMP/t.c"
cc -Wall -Wextra -o "$TMP/t" "$TMP/t.c" -lpthread
"$TMP/t"
