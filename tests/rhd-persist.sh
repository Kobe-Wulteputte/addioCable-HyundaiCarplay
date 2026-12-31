#!/bin/sh
# tests/rhd-persist.sh - verifies RHD cold-boot persistence, /info override,
# first-boot 0 -> 1 one-shot reconnect, rhd.conf overrides, and 90 s self-heal (#194).
# Extracts the shipped RHD persistence, AirPlayCopyServerInfo, and
# maybe_schedule_rhd_reconnect / CarPlayAppFrameworkSetConfig code directly from vendor/cpaac.c.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=${1:-$ROOT/vendor/cpaac.c}
CC=${CC:-cc}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

awk '/^\/\* ---- rhd persistence/ { on = 1 } on { print } /^\/\* ---- end of rhd persistence/ { exit }' "$SRC" > "$TMP/rhd.inc"
awk '/^EXPORT void \*AirPlayCopyServerInfo\(/ { on = 1 } on { print } on && /^}/ { exit }' "$SRC" > "$TMP/info.inc"
awk '/^typedef struct \{/ { buf = $0 "\n"; cap = 1; next } cap { buf = buf $0 "\n"; if (/RhdReconnArg/) { printf "%s", buf; on = 1; cap = 0 } else if (/^}/) { cap = 0; buf = "" } next } /^EXPORT int32_t _Z24CarPlayAppFrameworkStart/ { if (on) exit } on { print }' "$SRC" > "$TMP/reconn.inc"
awk '/^EXPORT int32_t _Z28CarPlayAppFrameworkSetConfig/ { on = 1 } on { print } on && /^}/ { exit }' "$SRC" > "$TMP/setcfg.inc"

grep -q '^static int resolve_effective_rhd(' "$TMP/rhd.inc" || { echo "FAIL: missing resolve_effective_rhd"; exit 1; }
grep -q '^EXPORT void \*AirPlayCopyServerInfo(' "$TMP/info.inc" || { echo "FAIL: missing AirPlayCopyServerInfo"; exit 1; }
grep -q '^static void maybe_schedule_rhd_reconnect(' "$TMP/reconn.inc" || { echo "FAIL: missing maybe_schedule_rhd_reconnect"; exit 1; }
grep -q '_Z28CarPlayAppFrameworkSetConfig' "$TMP/setcfg.inc" || { echo "FAIL: missing CarPlayAppFrameworkSetConfig"; exit 1; }

cat > "$TMP/test.c" <<'EOF2'
#define _GNU_SOURCE
#include <assert.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

#define EXPORT __attribute__((visibility("default")))
#define fsetxattr(fd, name, val, sz, flags) ((void)(fd), (void)(name), (void)(val), (void)(sz), (void)(flags), 0)
#define CPAAC_RUNDIR "."
#define RHD_PERSIST_CACHE "./rhd.cache"
#define RHD_CONF_FILE "./rhd.conf"
#define NORESIZE_RECONN_FLAG "./cpaac.noresize_reconn"
#define VS_INFO "./cpaac.vspi"
#define ERR_PARAM (-6705)
#define INFO_DUMPS 0

static double g_now_ms = 5000.0;
static double mono_ms(void) { return g_now_ms; }

static int g_off;
static int disabled(void) { return g_off; }

static void L(const char *f, ...)
{
	(void)f;
}

static pthread_mutex_t g_sess_mu = PTHREAD_MUTEX_INITIALIZER;
static uint32_t g_cp_cfg_width;
static void *g_cp_priv;
static void *g_resize_sess;
static int g_resize_reconnect;
static int g_cp_started = 1;
static int g_pcl_split_reconn_done;
static int g_last_synced_rhd = -1;
static int g_last_vs_rhd = -1;
static int g_wireless = 1;
static int session_is_wireless(void *s) { return s != NULL && g_wireless; }
static uint32_t effective_display_width(void) { return g_cp_cfg_width; }
static void sync_split_flag(uint32_t w) { (void)w; }
static void sync_rhd_flag(int r) { g_last_synced_rhd = r; }
static void maybe_schedule_resize_reconnect(void *p, void *s, const char *w, int a) { (void)p; (void)s; (void)w; (void)a; }

/* Minimal CF boolean + dict stand-in for AirPlayCopyServerInfo */
static const int k_yes_obj = 1, k_no_obj = 0;
static const void *k_yes_ptr = &k_yes_obj, *k_no_ptr = &k_no_obj;
struct cfl { const void *const *yes, *const *no; };
static const void *g_dict_rhd;
static const void *g_dict_night;
static int g_info_obj;

static int cfl_load(struct cfl *c) { c->yes = &k_yes_ptr; c->no = &k_no_ptr; return 1; }
static const void *cfl_get(const struct cfl *c, const void *d, const char *k)
{
	(void)c; (void)d;
	if (strcmp(k, "rightHandDrive") == 0) return g_dict_rhd;
	if (strcmp(k, "nightMode") == 0) return g_dict_night;
	return NULL;
}
static void cfl_set(const struct cfl *c, void *d, const char *k, const void *v)
{
	(void)c; (void)d;
	if (strcmp(k, "rightHandDrive") == 0) g_dict_rhd = v;
	else if (strcmp(k, "nightMode") == 0) g_dict_night = v;
}

static int g_cp_raw_night, g_cp_raw_night_seen, g_cp_applied_night = -1;
static int cpaac_resolve_night_mode(int fb) { return fb; }
static int vs_effective(void) { return 1; }
static int ultra_effective(void) { return 0; }
static void fix_ids(void *i) { (void)i; }
static int dock_edge(void) { return -1; }
static void dock_info(void *i, int e, int v) { (void)i; (void)e; (void)v; }
static void ultra_info(void *i) { (void)i; }
static void vs_panels(void *i, int u) { (void)i; (void)u; }
static void vs_info(void *i, int u, int r) { (void)i; (void)u; g_last_vs_rhd = r; }
static void dump_plist(const char *w, int n, const void *p) { (void)w; (void)n; (void)p; }
static int wired_info_enter(void *s) { (void)s; return 0; }
static void wired_info_leave(int w) { (void)w; }

typedef void *(*CopyInfoFn)(void *, void *, void *, void *, void *, void *);
typedef int32_t (*CpSetConfigFn)(void *, const void *);
typedef int32_t (*SrvCtlFn)(void *, uint32_t, const void *, void *, void *, void *);

static void *real_info(void *a, void *b, void *c, void *d, void *e, void *f)
{
	(void)a; (void)b; (void)c; (void)d; (void)e; (void)f;
	return &g_info_obj;
}
static int32_t real_set_cfg(void *p, const void *c) { (void)p; (void)c; return 0; }
static void *next(const char *sym)
{
	if (strcmp(sym, "AirPlayCopyServerInfo") == 0) return (void *)(uintptr_t)real_info;
	if (strcmp(sym, "_Z28CarPlayAppFrameworkSetConfigP26CarPlayAppFrameworkPrivateP25CarPlayAppFrameworkConfig") == 0)
		return (void *)(uintptr_t)real_set_cfg;
	return NULL;
}

static int g_died_calls;
static void *g_died_sess;
EXPORT void *CFStringCreateWithCString(void *alloc, const char *s, uint32_t enc)
{
	(void)alloc; (void)enc;
	return (void *)s;
}
EXPORT int32_t AirPlayReceiverServerControl(void *srv, uint32_t flags, const void *cmd,
                                            void *sess, void *params, void *out)
{
	(void)srv; (void)flags; (void)params; (void)out;
	if (cmd && strcmp((const char *)cmd, "sessionDied") == 0) {
		__atomic_add_fetch(&g_died_calls, 1, __ATOMIC_SEQ_CST);
		g_died_sess = sess;
	}
	return 0;
}

#include "rhd.inc"
#include "info.inc"
#include "reconn.inc"
#include "setcfg.inc"

static void write_file(const char *path, const char *s)
{
	int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	assert(fd >= 0);
	assert(write(fd, s, strlen(s)) == (ssize_t)strlen(s));
	close(fd);
}

static int read_file_byte(const char *path)
{
	int fd = open(path, O_RDONLY);
	if (fd < 0) return -1;
	char c = 0;
	ssize_t n = read(fd, &c, 1);
	close(fd);
	return n == 1 ? (int)c : -1;
}

static void make_priv(unsigned char priv[0x250], void *srv, void *sess)
{
	memset(priv, 0, 0x250);
	memcpy(priv + 0x238, &srv, sizeof srv);
	memcpy(priv + 0x240, &sess, sizeof sess);
}

static void make_cfg(unsigned char cfg[0x60], uint32_t w, int32_t rhd)
{
	memset(cfg, 0, 0x60);
	memcpy(cfg + 0x08, &w, sizeof w);
	memcpy(cfg + 0x3c, &rhd, sizeof rhd);
}

int main(void)
{
	unsigned char priv[0x250], cfg[0x60];
	int fake_srv = 1, fake_sess = 2;
	make_priv(priv, &fake_srv, &fake_sess);

	/* 1. Cold boot (t = 5 s) with rhd.cache = 1 and AppProjection live_rhd = 0 */
	unlink(RHD_CONF_FILE);
	write_file(RHD_PERSIST_CACHE, "1\n");
	g_rhd_proc_start_ms = 1000.0;
	g_now_ms = 6000.0;
	g_dict_rhd = k_no_ptr;
	AirPlayCopyServerInfo(NULL, NULL, NULL, NULL, NULL, NULL);
	assert(g_dict_rhd == k_yes_ptr);
	assert(g_last_served_info_rhd == 1);
	assert(g_last_synced_rhd == 1);
	assert(g_last_vs_rhd == 1);
	assert(read_file_byte(RHD_PERSIST_CACHE) == '1');
	puts("ok   cold boot with rhd.cache=1 forces /info rightHandDrive=true and preserves cache");

	/* 2. First-ever RHD discovery (live_rhd 0 -> 1 at t = 32 s, no prior cache) */
	unlink(RHD_PERSIST_CACHE);
	g_last_served_info_rhd = -1;
	g_rhd_reconn_done = 0;
	g_resize_sess = NULL;
	g_died_calls = 0;
	g_now_ms = 6000.0;
	g_dict_rhd = k_no_ptr;
	AirPlayCopyServerInfo(NULL, NULL, NULL, NULL, NULL, NULL);
	assert(g_dict_rhd == k_no_ptr);
	assert(g_last_served_info_rhd == 0);
	assert(read_file_byte(RHD_PERSIST_CACHE) == -1);

	g_now_ms = 33000.0;
	make_cfg(cfg, 1920, 1);
	_Z28CarPlayAppFrameworkSetConfigP26CarPlayAppFrameworkPrivateP25CarPlayAppFrameworkConfig(priv, cfg);
	for (int i = 0; i < 100 && __atomic_load_n(&g_died_calls, __ATOMIC_SEQ_CST) == 0; i++) usleep(10000);
	assert(read_file_byte(RHD_PERSIST_CACHE) == '1');
	assert(g_last_synced_rhd == 1);
	assert(__atomic_load_n(&g_died_calls, __ATOMIC_SEQ_CST) == 1);
	assert(g_died_sess == &fake_sess);
	assert(g_rhd_reconn_done == 1);
	/* Duplicate SetConfig(rhd=1) must not trigger a second reconnect */
	g_resize_sess = NULL;
	_Z28CarPlayAppFrameworkSetConfigP26CarPlayAppFrameworkPrivateP25CarPlayAppFrameworkConfig(priv, cfg);
	usleep(250000);
	assert(__atomic_load_n(&g_died_calls, __ATOMIC_SEQ_CST) == 1);
	/* Repeated resolve_effective_rhd(1) must not rewrite rhd.cache (same inode) */
	struct stat st1, st2;
	assert(stat(RHD_PERSIST_CACHE, &st1) == 0);
	assert(resolve_effective_rhd(1) == 1);
	assert(stat(RHD_PERSIST_CACHE, &st2) == 0);
	assert(st1.st_ino == st2.st_ino);
	puts("ok   first-ever RHD 0->1 writes rhd.cache once and triggers one-shot reconnect");

	/* 3. rhd.conf overrides (left / right / auto) */
	write_file(RHD_CONF_FILE, "left\n");
	assert(resolve_effective_rhd(1) == 0);
	g_dict_rhd = k_yes_ptr;
	AirPlayCopyServerInfo(NULL, NULL, NULL, NULL, NULL, NULL);
	assert(g_dict_rhd == k_no_ptr);
	assert(g_last_vs_rhd == 0);

	unlink(RHD_PERSIST_CACHE);
	write_file(RHD_CONF_FILE, "rhd=right\n");
	assert(resolve_effective_rhd(0) == 1);
	g_dict_rhd = k_no_ptr;
	AirPlayCopyServerInfo(NULL, NULL, NULL, NULL, NULL, NULL);
	assert(g_dict_rhd == k_yes_ptr);

	write_file(RHD_CONF_FILE, "auto\n");
	assert(resolve_effective_rhd(0) == 0);
	unlink(RHD_CONF_FILE);
	puts("ok   rhd.conf left / right / auto overrides cache and live state");

	/* 4. Transplant self-heal: after >= 90 s process age, live_rhd=0 clears stale cache */
	write_file(RHD_PERSIST_CACHE, "1\n");
	g_rhd_proc_start_ms = 1000.0;
	g_now_ms = 95000.0;
	assert(resolve_effective_rhd(0) == 0);
	assert(read_file_byte(RHD_PERSIST_CACHE) == '0');
	puts("ok   stale rhd.cache=1 self-heals to 0 when live_rhd=0 after 90 s");

	puts("PASS: rhd-persist");
	return 0;
}
EOF2

RDY="-rdynamic"
[ "$(uname)" = Darwin ] && RDY="-Wl,-export_dynamic"
(cd "$TMP" && "$CC" -O2 -Wall -Wextra $RDY -o test test.c -lpthread -ldl && ./test)
