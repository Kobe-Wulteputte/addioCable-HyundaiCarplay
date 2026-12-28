#!/bin/sh
# tests/theme-sync.sh - verifies Issue #166 Day/Night theme sync across CarPlay (vendor/cpaac.c),
# Android Auto (vendor/aawireless.c), and USB marker handling (usb-control/payload.sh):
#   - All 5 modes: vehicle (default), sensor, either (dark if vehicle OR sensor), dark, light
#   - theme=sensor at dusk: a flipping light sensor does not flip the phone
#   - CarPlay live transitions via poll_vehicle_gui_theme() including live cpaac.theme changes
#   - Android Auto CAndroidAutoInterface::{init,deinit,dtor,sendNightModeData} + aaw_poll_vehicle_gui_theme()
#   - cpaac.off passthrough and post-deinit/post-dtor safety (zero calls on torn-down AA iface)
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CPAAC=${1:-$ROOT/vendor/cpaac.c}
AAW=${2:-$ROOT/vendor/aawireless.c}
PAYLOAD=${3:-$ROOT/usb-control/payload.sh}
CC=${CC:-cc}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

awk '/^\/\* Vehicle GUI Light\/Dark theme resolver/,/^\/\* Mirror AppProjection/' "$CPAAC" \
	| sed '$d' > "$TMP/cpaac_resolve.inc"
awk '/^\/\* ---- Vehicle Light\/Dark GUI Theme Sync/,/^static void \*cp_ctrl_thread/' "$CPAAC" \
	| sed '$d' > "$TMP/cpaac_theme.inc"
awk '/^typedef void    \(\*AaIfaceCtorFn\)/,/^static void install_dual_nav_got_hooks/' "$AAW" \
	| sed '$d' > "$TMP/aaw_theme.inc"

for w in 'cpaac_resolve_night_mode(' 'strcmp(m, "either")'; do
	grep -qF "$w" "$TMP/cpaac_resolve.inc" || fail "missing $w in cpaac_resolve.inc"
done
for w in '_Z31CarPlayAppFrameworkSetNightModeP26CarPlayAppFrameworkPrivatei(' 'poll_vehicle_gui_theme('; do
	grep -qF "$w" "$TMP/cpaac_theme.inc" || fail "missing $w in cpaac_theme.inc"
done
for w in 'aaw_hook_aa_send_night_mode(' 'aaw_poll_vehicle_gui_theme(' 'aaw_hook_aa_iface_deinit('; do
	grep -qF "$w" "$TMP/aaw_theme.inc" || fail "missing $w in aaw_theme.inc"
done

cat > "$TMP/t.c" <<'E2'
#define _GNU_SOURCE
#include <assert.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define EXPORT
#define CPAAC_RUNDIR "."
#define THEME_CONF "./cpaac.theme"
#define OFF_FLAG "./cpaac.off"
#define AAW_CPAAC_OFF_FLAG "./cpaac.off"
#define GUI_THEME_DAY_PATH "./GUI_THEME_DAY"
#define GUI_THEME_NIGHT_PATH "./GUI_THEME_NIGHT"

static int disabled(void) { return access(OFF_FLAG, F_OK) == 0; }
static double g_now = 1000.0;
static double mono_ms(void) { return g_now; }
static void note_send_time(const char *tag, double ms) { (void)tag; (void)ms; }
static void L(const char *fmt, ...) { (void)fmt; }
static void cpaac_log_ext(const char *fmt, ...) { (void)fmt; }
int cpaac_dual_nav_enabled(void) { return 0; }

static pthread_mutex_t g_sess_mu = PTHREAD_MUTEX_INITIALIZER;
static void *g_session = NULL;
static int g_aa_applied_night = -1;

/* Mock CarPlay real targets */
static int g_cp_fw_calls, g_cp_fw_last = -1;
static int32_t mock_cp_fw_set_night(void *priv, int is_night)
{
	(void)priv;
	g_cp_fw_calls++;
	g_cp_fw_last = is_night;
	return 0;
}

static int g_cp_sess_calls, g_cp_sess_last = -1;
static int32_t mock_cp_sess_set_night(void *session, uint8_t night, void *comp, void *ctx)
{
	(void)session; (void)comp; (void)ctx;
	g_cp_sess_calls++;
	g_cp_sess_last = (int)night;
	return 0;
}

static void *next(const char *sym)
{
	if (strcmp(sym, "_Z31CarPlayAppFrameworkSetNightModeP26CarPlayAppFrameworkPrivatei") == 0)
		return (void *)mock_cp_fw_set_night;
	return NULL;
}
#define RTLD_DEFAULT ((void *)0)
static void *dlsym(void *h, const char *sym)
{
	(void)h;
	if (strcmp(sym, "AirPlayReceiverSessionSetNightMode") == 0)
		return (void *)mock_cp_sess_set_night;
	return NULL;
}

#include "cpaac_resolve.inc"
#include "cpaac_theme.inc"
#include "aaw_theme.inc"

/* Mock Android Auto real targets */
static int g_aa_ctor_calls, g_aa_init_calls, g_aa_deinit_calls, g_aa_dtor_calls;
static int g_aa_night_calls, g_aa_night_last = -1;
static void mock_aa_ctor(void *self, uint8_t arg) { (void)self; (void)arg; g_aa_ctor_calls++; }
static uint8_t mock_aa_init(void *self, uint32_t arg) { (void)self; (void)arg; g_aa_init_calls++; return 1; }
static void mock_aa_deinit(void *self) { (void)self; g_aa_deinit_calls++; }
static void mock_aa_dtor(void *self) { (void)self; g_aa_dtor_calls++; }
static void mock_aa_send_night(void *self, uint8_t night)
{
	(void)self;
	g_aa_night_calls++;
	g_aa_night_last = (int)night;
}

static void set_file(const char *path, const char *content)
{
	if (!content) {
		unlink(path);
		return;
	}
	int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	assert(fd >= 0);
	assert(write(fd, content, strlen(content)) == (ssize_t)strlen(content));
	close(fd);
}

static void set_gui(int mode) /* -1=none, 0=day, 1=night */
{
	unlink(GUI_THEME_DAY_PATH);
	unlink(GUI_THEME_NIGHT_PATH);
	if (mode == 0) set_file(GUI_THEME_DAY_PATH, "");
	else if (mode == 1) set_file(GUI_THEME_NIGHT_PATH, "");
}

int main(void)
{
	(void)aaw_hook_aa_send_navi_focus;
	/* 1. Resolver truth table across all 5 modes */
	set_file(THEME_CONF, NULL);
	set_gui(0);
	assert(cpaac_resolve_night_mode(0) == 0);
	assert(cpaac_resolve_night_mode(1) == 0);
	set_gui(1);
	assert(cpaac_resolve_night_mode(0) == 1);
	assert(cpaac_resolve_night_mode(1) == 1);
	set_gui(-1);
	assert(cpaac_resolve_night_mode(0) == 0);
	assert(cpaac_resolve_night_mode(1) == 1);
	assert(cpaac_resolve_night_mode(-1) == -1);

	set_file(THEME_CONF, "theme=sensor\n");
	set_gui(1);
	assert(cpaac_resolve_night_mode(0) == 0);
	assert(cpaac_resolve_night_mode(1) == 1);
	assert(cpaac_resolve_night_mode(-1) == -1);

	set_file(THEME_CONF, "theme=either\n");
	set_gui(0);
	assert(cpaac_resolve_night_mode(0) == 0);
	assert(cpaac_resolve_night_mode(1) == 1); /* dark on tunnel/headlight sensor */
	assert(cpaac_resolve_night_mode(-1) == 0);
	set_gui(1);
	assert(cpaac_resolve_night_mode(0) == 1); /* dark on vehicle night UI */
	assert(cpaac_resolve_night_mode(1) == 1);
	assert(cpaac_resolve_night_mode(-1) == 1);
	set_gui(-1);
	assert(cpaac_resolve_night_mode(0) == 0);
	assert(cpaac_resolve_night_mode(1) == 1);
	assert(cpaac_resolve_night_mode(-1) == -1);

	set_file(THEME_CONF, "theme=dark\n");
	set_gui(0);
	assert(cpaac_resolve_night_mode(0) == 1);
	set_file(THEME_CONF, "theme=light\n");
	set_gui(1);
	assert(cpaac_resolve_night_mode(1) == 0);

	/* 2. CarPlay hook + live poll transitions */
	int fake_priv = 1, fake_sess = 2;
	g_session = &fake_sess;
	set_file(THEME_CONF, NULL); /* default: vehicle */
	set_gui(0);
	assert(_Z31CarPlayAppFrameworkSetNightModeP26CarPlayAppFrameworkPrivatei(&fake_priv, 1) == 0);
	assert(g_cp_fw_calls == 1 && g_cp_fw_last == 0); /* vehicle DAY overrides sensor=1 */
	poll_vehicle_gui_theme();
	assert(g_cp_sess_calls == 0);

	/* Switch live to theme=either while vehicle=DAY & sensor=1 -> flips dark immediately */
	set_file(THEME_CONF, "theme=either\n");
	poll_vehicle_gui_theme();
	assert(g_cp_sess_calls == 1 && g_cp_sess_last == 1);

	/* Sensor returns to DAY (0) while vehicle=DAY -> returns light */
	assert(_Z31CarPlayAppFrameworkSetNightModeP26CarPlayAppFrameworkPrivatei(&fake_priv, 0) == 0);
	assert(g_cp_fw_calls == 2 && g_cp_fw_last == 0);

	/* Vehicle switches to NIGHT while sensor=0 under theme=either -> flips dark live */
	set_gui(1);
	poll_vehicle_gui_theme();
	assert(g_cp_sess_calls == 2 && g_cp_sess_last == 1);

	/* Switch live to theme=sensor after 10 minutes of sensor=0 -> pushes light immediately without sensor toggle */
	g_now += DAY_HOLD_MS;
	set_file(THEME_CONF, "theme=sensor\n");
	poll_vehicle_gui_theme();
	assert(g_cp_sess_calls == 3 && g_cp_sess_last == 0);

	/* Switch live to theme=dark -> dark, then theme=light -> light */
	set_file(THEME_CONF, "theme=dark\n");
	poll_vehicle_gui_theme();
	assert(g_cp_sess_calls == 4 && g_cp_sess_last == 1);
	set_file(THEME_CONF, "theme=light\n");
	poll_vehicle_gui_theme();
	assert(g_cp_sess_calls == 5 && g_cp_sess_last == 0);

	/* 3. Android Auto GOT hooks + live poll + deinit/dtor safety */
	g_real_aa_iface_ctor = mock_aa_ctor;
	g_real_aa_iface_init = mock_aa_init;
	g_real_aa_iface_deinit = mock_aa_deinit;
	g_real_aa_iface_dtor = mock_aa_dtor;
	g_real_aa_send_night_mode = mock_aa_send_night;

	int fake_aa = 3;
	set_file(THEME_CONF, NULL); /* vehicle */
	set_gui(0);
	aaw_hook_aa_iface_ctor(&fake_aa, 1);
	assert(g_aa_ctor_calls == 1);
	assert(aaw_hook_aa_iface_init(&fake_aa, 0) == 1);
	assert(g_aa_init_calls == 1);
	assert(g_aa_night_calls == 1 && g_aa_night_last == 0); /* synced to vehicle DAY at init */

	/* AppProjection reports sensor=1 while vehicle=DAY -> overridden to 0 */
	aaw_hook_aa_send_night_mode(&fake_aa, 1);
	assert(g_aa_night_calls == 2 && g_aa_night_last == 0);

	/* Live switch to theme=either with sensor=1 -> AA flips dark immediately */
	set_file(THEME_CONF, "theme=either\n");
	aaw_poll_vehicle_gui_theme();
	assert(g_aa_night_calls == 3 && g_aa_night_last == 1);

	/* Live switch to theme=light -> AA flips light immediately */
	set_file(THEME_CONF, "theme=light\n");
	aaw_poll_vehicle_gui_theme();
	assert(g_aa_night_calls == 4 && g_aa_night_last == 0);

	/* Live switch to theme=sensor -> AA immediately pushes stored sensor=1 */
	set_file(THEME_CONF, "theme=sensor\n");
	aaw_poll_vehicle_gui_theme();
	assert(g_aa_night_calls == 5 && g_aa_night_last == 1);

	/* After deinit(), poll MUST NOT call sendNightModeData on torn-down AA iface */
	aaw_hook_aa_iface_deinit(&fake_aa);
	assert(g_aa_deinit_calls == 1);
	set_file(THEME_CONF, "theme=light\n");
	aaw_poll_vehicle_gui_theme();
	assert(g_aa_night_calls == 5);

	/* After dtor(), poll stays silent */
	aaw_hook_aa_iface_dtor(&fake_aa);
	assert(g_aa_dtor_calls == 1);
	set_file(THEME_CONF, "theme=dark\n");
	aaw_poll_vehicle_gui_theme();
	assert(g_aa_night_calls == 5);

	/* 4. theme=sensor at dusk with a dark vehicle UI: 20 flips, 30 s apart, change nothing */
	set_gui(1);
	set_file(THEME_CONF, "theme=sensor\n");
	aaw_hook_aa_iface_ctor(&fake_aa, 1);
	assert(aaw_hook_aa_iface_init(&fake_aa, 0) == 1);
	aaw_hook_aa_send_night_mode(&fake_aa, 0); /* first value counts at once */
	assert(g_aa_night_last == 0);
	for (int i = 0; i < 20; i++) {
		g_now += 30000.0;
		aaw_hook_aa_send_night_mode(&fake_aa, !(i & 1));
		assert(g_aa_night_last == 0);
		aaw_poll_vehicle_gui_theme();
		assert(g_aa_night_last == 0);
	}
	/* Dark for 3 minutes: one switch, from the poll; a repeated value does not restart the wait */
	int calls = g_aa_night_calls;
	aaw_hook_aa_send_night_mode(&fake_aa, 1);
	g_now += NIGHT_HOLD_MS - 1000.0;
	aaw_hook_aa_send_night_mode(&fake_aa, 1);
	aaw_poll_vehicle_gui_theme();
	assert(g_aa_night_calls == calls + 2 && g_aa_night_last == 0);
	g_now += 1000.0;
	aaw_poll_vehicle_gui_theme();
	aaw_poll_vehicle_gui_theme();
	assert(g_aa_night_calls == calls + 3 && g_aa_night_last == 1);
	/* Then flips every 4 minutes: stays dark */
	calls = g_aa_night_calls;
	for (int s = 0; s < 40 * 60; s++) {
		if (s % 240 == 0) aaw_hook_aa_send_night_mode(&fake_aa, (s / 240) & 1);
		aaw_poll_vehicle_gui_theme();
		assert(g_aa_night_last == 1);
		g_now += 1000.0;
	}
	assert(g_aa_night_calls == calls + 10);
	/* Light for 10 minutes: back to light */
	aaw_hook_aa_send_night_mode(&fake_aa, 0);
	assert(g_aa_night_last == 1);
	g_now += DAY_HOLD_MS;
	aaw_poll_vehicle_gui_theme();
	assert(g_aa_night_last == 0);
	/* theme=stock stays the raw value */
	set_file(THEME_CONF, "theme=stock\n");
	aaw_hook_aa_send_night_mode(&fake_aa, 1);
	assert(g_aa_night_last == 1);
	aaw_hook_aa_iface_dtor(&fake_aa);
	g_aa_night_calls = 5;

	/* cpaac.off passes raw sensor directly through */
	set_file(OFF_FLAG, "");
	set_file(THEME_CONF, "theme=dark\n");
	aaw_hook_aa_send_night_mode(&fake_aa, 0);
	assert(g_aa_night_calls == 6 && g_aa_night_last == 0);
	assert(_Z31CarPlayAppFrameworkSetNightModeP26CarPlayAppFrameworkPrivatei(&fake_priv, 0) == 0);
	assert(g_cp_fw_calls == 3 && g_cp_fw_last == 0);
	unlink(OFF_FLAG);

	puts("theme-sync C tests OK");
	return 0;
}
E2

"$CC" -std=c11 -Wall -Wextra -Werror -I"$TMP" -o "$TMP/t" "$TMP/t.c" -lpthread
( cd "$TMP" && ./t )

# Check USB payload syntax & theme-either marker wiring
sh -n "$PAYLOAD"
grep -q 'theme-either' "$PAYLOAD" || fail "theme-either missing from $PAYLOAD"
grep -q 'theme-vehicle theme-sensor theme-either theme-dark theme-light' "$PAYLOAD" \
	|| fail "theme-either missing from known marker list in $PAYLOAD"
grep -q 'theme.conf.tmp' "$PAYLOAD" || fail "atomic theme.conf write missing in $PAYLOAD"

echo "theme-sync checks passed"
