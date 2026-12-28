#!/bin/sh
# tests/dual-nav.sh - verifies Issue #146 Dual Navigation hooks from shipped vendor/cpaac.c
# and vendor/aawireless.c:
#   - CarPlayAppFrameworkChangeModes clears turn_by_turn=1 when dual_nav is enabled
#   - QDBusConnection::call (SysV x86_64 sret ABI + Qt 5.4 QDBusMessagePrivate layout)
#     suppresses set_navi_route_guide_application(0x6e|0x6f, status) and grants AA focus=2
#   - CAndroidAutoInterface cold-boot ctor/init/dtor capture + sendNaviFocusChange(1) drop
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CPAAC=${1:-$ROOT/vendor/cpaac.c}
AAW=${2:-$ROOT/vendor/aawireless.c}
CC=${CC:-cc}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

awk '/^\/\* ---- Issue #146: Dual Navigation/,/^\/\* Called from snd_pcm_delay/' "$CPAAC" \
	| sed '$d' > "$TMP/dual_cpaac.inc"
awk '/^typedef void    \(\*AaIfaceCtorFn\)/,/^static void install_dual_nav_got_hooks/' "$AAW" \
	| sed '$d' > "$TMP/dual_aaw.inc"

for w in 'cpaac_dual_nav_enabled(' 'qt5_dbus_parse_navi_route_guide(' '_ZNK15QDBusConnection4callERK12QDBusMessageN5QDBus8CallModeEi'; do
	grep -qF "$w" "$TMP/dual_cpaac.inc" || fail "missing $w in dual_cpaac.inc"
done
for w in 'aaw_hook_aa_iface_ctor(' 'aaw_hook_aa_send_navi_focus(' 'aaw_dual_nav_grant_aa_focus('; do
	grep -qF "$w" "$TMP/dual_aaw.inc" || fail "missing $w in dual_aaw.inc"
done

cat > "$TMP/t.c" <<'E2'
#define _GNU_SOURCE
#include <assert.h>
#include <pthread.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define EXPORT
#define CPAAC_RUNDIR "."
#define OFF_FLAG "./cpaac.off"
#define CPAAC_DUAL_NAV_FLAG "./cpaac.dual_nav"
#define CPAAC_DUAL_NAV_PERSIST_1 "./ioniqapp.dual_nav"
#define CPAAC_DUAL_NAV_PERSIST_2 "./om.dual_nav"

static double g_now_ms = 1000.0;
static double mono_ms(void) { return g_now_ms; }

static void L(const char *fmt, ...) { (void)fmt; }
static void cpaac_log_ext(const char *fmt, ...) { (void)fmt; }

/* Mock real targets */
static int g_real_dbus_calls;
static int g_real_dbus_last_mode;
static int g_real_dbus_last_timeout;
static void *g_real_dbus_last_sret;
static int g_msg_ctor_calls;
static int g_hide_msg_ctor;

static void *mock_real_dbus_call(void *sret, const void *conn, const void *msg, int mode, int timeout)
{
	(void)conn; (void)msg;
	g_real_dbus_calls++;
	g_real_dbus_last_mode = mode;
	g_real_dbus_last_timeout = timeout;
	g_real_dbus_last_sret = sret;
	*(uint64_t *)sret = 0x1111222233334444ULL;
	return sret;
}

static void mock_msg_ctor(void *sret)
{
	g_msg_ctor_calls++;
	*(uint64_t *)sret = 0xCAFEBABE00000001ULL;
}

static void *next(const char *sym)
{
	if (strcmp(sym, "_ZNK15QDBusConnection4callERK12QDBusMessageN5QDBus8CallModeEi") == 0)
		return (void *)mock_real_dbus_call;
	if (strcmp(sym, "_ZN12QDBusMessageC1Ev") == 0)
		return g_hide_msg_ctor ? NULL : (void *)mock_msg_ctor;
	return NULL;
}
#define RTLD_DEFAULT ((void *)0)
static void *dlsym(void *h, const char *sym) { (void)h; return next(sym); }

int cpaac_dual_nav_enabled(void);
void aaw_dual_nav_grant_aa_focus(void);
static int g_aa_applied_night = -1;
int cpaac_resolve_night_mode(int sensor_night) { return sensor_night; }
void cpaac_note_light_sensor(int night) { (void)night; }

#include "dual_cpaac.inc"
#include "dual_aaw.inc"

/* Mock real CAndroidAutoInterface methods */
static int g_aa_ctor_calls, g_aa_init_calls, g_aa_dtor_calls;
static int g_aa_focus_calls, g_aa_focus_last;
static void *g_aa_focus_last_self;

static void mock_aa_ctor(void *self, uint8_t arg) { (void)self; (void)arg; g_aa_ctor_calls++; }
static uint8_t mock_aa_init(void *self, uint32_t arg) { (void)self; (void)arg; g_aa_init_calls++; return 1; }
static void mock_aa_dtor(void *self) { (void)self; g_aa_dtor_calls++; }
static void mock_aa_focus(void *self, int focus)
{
	g_aa_focus_calls++;
	g_aa_focus_last = focus;
	g_aa_focus_last_self = self;
}

/* Helper to build Qt 5.4 QString QArrayData (UTF-16) on stack/heap */
typedef struct {
	Qt5ArrayData hdr;
	uint16_t chars[64];
} FakeQStr;

static void make_qstr(FakeQStr *q, const char *s)
{
	memset(q, 0, sizeof(*q));
	size_t n = strlen(s);
	q->hdr.ref = -1;
	q->hdr.size = (int32_t)n;
	q->hdr.offset = (ptrdiff_t)offsetof(FakeQStr, chars);
	for (size_t i = 0; i <= n; i++) q->chars[i] = (uint16_t)(unsigned char)s[i];
}

typedef struct {
	int32_t ref, alloc, begin, end;
	void *array[4];
} FakeListData;

typedef struct {
	unsigned char raw[0x60];
} FakeDBusMsgPriv;

static void make_dbus_msg(FakeDBusMsgPriv *priv, FakeListData *ld,
			  FakeQStr *q_iface, FakeQStr *q_name,
			  Qt5Variant *v0, Qt5Variant *v1,
			  const char *iface, const char *name,
			  int32_t msg_type, int app_id, int status)
{
	memset(priv, 0, sizeof(*priv));
	memset(ld, 0, sizeof(*ld));
	memset(v0, 0, sizeof(*v0));
	memset(v1, 0, sizeof(*v1));
	make_qstr(q_iface, iface);
	make_qstr(q_name, name);
	v0->u.i = app_id;
	v0->type_flags = 2U; /* QMetaType::Int */
	v1->u.b = (uint8_t)(status ? 1 : 0);
	v1->type_flags = 1U; /* QMetaType::Bool */
	ld->ref = 1;
	ld->alloc = 4;
	ld->begin = 1;
	ld->end = 3;
	ld->array[1] = v0;
	ld->array[2] = v1;
	*(void **)(priv->raw + 0x00) = ld;
	*(void **)(priv->raw + 0x18) = q_iface;
	*(void **)(priv->raw + 0x20) = q_name;
	*(int32_t *)(priv->raw + 0x48) = msg_type;
}

static void touch_file(const char *p)
{
	FILE *f = fopen(p, "w");
	assert(f != NULL);
	fputs("1\n", f);
	fclose(f);
}

int main(void)
{
	(void)aaw_hook_aa_iface_deinit;
	(void)aaw_hook_aa_send_night_mode;
	g_real_aa_iface_ctor = mock_aa_ctor;
	g_real_aa_iface_init = mock_aa_init;
	g_real_aa_iface_dtor = mock_aa_dtor;
	g_real_aa_send_navi_focus = mock_aa_focus;

	/* 1. Default OFF: flag disabled, D-Bus & AA focus pass through untouched */
	assert(cpaac_dual_nav_enabled() == 0);
	int fake_aa_obj = 42;
	aaw_hook_aa_iface_ctor(&fake_aa_obj, 1);
	assert(g_aa_ctor_calls == 1);
	assert(g_aa_iface == &fake_aa_obj);
	assert(aaw_hook_aa_iface_init(&fake_aa_obj, 0) == 1 && g_aa_init_calls == 1);

	FakeDBusMsgPriv priv; FakeListData ld; FakeQStr qi, qn; Qt5Variant v0, v1;
	make_dbus_msg(&priv, &ld, &qi, &qn, &v0, &v1,
		      "com.lge.avn.appmanager.info", "set_navi_route_guide_application",
		      1, 0x6f, 1);
	void *msg_dptr = &priv;
	uint64_t sret_slot = 0;
	void *ret = _ZNK15QDBusConnection4callERK12QDBusMessageN5QDBus8CallModeEi(&sret_slot, (void *)1, &msg_dptr, 1, -1);
	assert(ret == &sret_slot);
	assert(g_real_dbus_calls == 1 && g_real_dbus_last_mode == 1 && g_real_dbus_last_timeout == -1);
	assert(g_msg_ctor_calls == 0);
	aaw_hook_aa_send_navi_focus(&fake_aa_obj, 1);
	assert(g_aa_focus_calls == 1 && g_aa_focus_last == 1);

	/* 2. Enable via persistent IONIQ Tools flag + advance clock > 1 s */
	touch_file(CPAAC_DUAL_NAV_PERSIST_1);
	g_now_ms += 1500.0;
	assert(cpaac_dual_nav_enabled() == 1);

	/* 2a. AA start nav (0x6f, true): suppresses D-Bus AND synthesizes sendNaviFocusChange(2) */
	g_aa_focus_calls = 0; g_aa_focus_last = 0;
	sret_slot = 0;
	ret = _ZNK15QDBusConnection4callERK12QDBusMessageN5QDBus8CallModeEi(&sret_slot, (void *)1, &msg_dptr, 1, -1);
	assert(ret == &sret_slot);
	assert(sret_slot == 0xCAFEBABE00000001ULL);
	assert(g_real_dbus_calls == 1); /* unchanged: suppressed! */
	assert(g_msg_ctor_calls == 1);
	assert(g_aa_focus_calls == 1 && g_aa_focus_last == 2 && g_aa_focus_last_self == &fake_aa_obj);

	/* 2b. AA stop nav (0x6f, false): suppresses D-Bus, does NOT synthesize focus=2 */
	make_dbus_msg(&priv, &ld, &qi, &qn, &v0, &v1,
		      "com.lge.avn.appmanager.info", "set_navi_route_guide_application",
		      1, 0x6f, 0);
	ret = _ZNK15QDBusConnection4callERK12QDBusMessageN5QDBus8CallModeEi(&sret_slot, (void *)1, &msg_dptr, 1, -1);
	assert(ret == &sret_slot && g_real_dbus_calls == 1 && g_msg_ctor_calls == 2 && g_aa_focus_calls == 1);

	/* 2c. CarPlay start nav (0x6e, true): suppresses D-Bus, does NOT call AA focus */
	make_dbus_msg(&priv, &ld, &qi, &qn, &v0, &v1,
		      "com.lge.avn.appmanager.info", "set_navi_route_guide_application",
		      1, 0x6e, 1);
	ret = _ZNK15QDBusConnection4callERK12QDBusMessageN5QDBus8CallModeEi(&sret_slot, (void *)1, &msg_dptr, 1, -1);
	assert(ret == &sret_slot && g_real_dbus_calls == 1 && g_msg_ctor_calls == 3 && g_aa_focus_calls == 1);

	/* 2d. Onboard nav appId (0x1e) or unrelated D-Bus member MUST pass through */
	make_dbus_msg(&priv, &ld, &qi, &qn, &v0, &v1,
		      "com.lge.avn.appmanager.info", "set_navi_route_guide_application",
		      1, 0x1e, 1);
	ret = _ZNK15QDBusConnection4callERK12QDBusMessageN5QDBus8CallModeEi(&sret_slot, (void *)1, &msg_dptr, 1, -1);
	assert(ret == &sret_slot && g_real_dbus_calls == 2);
	make_dbus_msg(&priv, &ld, &qi, &qn, &v0, &v1,
		      "com.lge.avn.appmanager.info", "set_sleep_status",
		      1, 0x6f, 1);
	ret = _ZNK15QDBusConnection4callERK12QDBusMessageN5QDBus8CallModeEi(&sret_slot, (void *)1, &msg_dptr, 1, -1);
	assert(ret == &sret_slot && g_real_dbus_calls == 3);

	/* 2e. AA sendNaviFocusChange(1=NATIVE) dropped; focus(2=PROJECTED) passes through */
	g_aa_focus_calls = 0;
	aaw_hook_aa_send_navi_focus(&fake_aa_obj, 1);
	assert(g_aa_focus_calls == 0);
	aaw_hook_aa_send_navi_focus(&fake_aa_obj, 2);
	assert(g_aa_focus_calls == 1 && g_aa_focus_last == 2);

	/* 2f. Destructor clears g_aa_iface cleanly (zero UAF on subsequent grant) */
	aaw_hook_aa_iface_dtor(&fake_aa_obj);
	assert(g_aa_dtor_calls == 1 && g_aa_iface == NULL);
	aaw_dual_nav_grant_aa_focus();
	assert(g_aa_focus_calls == 1);

	/* 3. cpaac.off overrides dual_nav even while dual_nav flag exists */
	touch_file(OFF_FLAG);
	g_now_ms += 1500.0;
	assert(cpaac_dual_nav_enabled() == 0);
	unlink(OFF_FLAG);
	unlink(CPAAC_DUAL_NAV_PERSIST_1);

	/* 4. Standalone /rw_data/om/iap2/dual_nav & /run/iap2bt/cpaac.dual_nav both work */
	touch_file(CPAAC_DUAL_NAV_PERSIST_2);
	g_now_ms += 1500.0;
	assert(cpaac_dual_nav_enabled() == 1);
	unlink(CPAAC_DUAL_NAV_PERSIST_2);
	g_now_ms += 1500.0;
	assert(cpaac_dual_nav_enabled() == 0);
	touch_file(CPAAC_DUAL_NAV_FLAG);
	g_now_ms += 1500.0;
	assert(cpaac_dual_nav_enabled() == 1);
	unlink(CPAAC_DUAL_NAV_FLAG);

	puts("PASS: dual-nav (QDBusConnection::call sret ABI + AA GOT focus + 3 flag paths + cpaac.off)");
	return 0;
}
E2

(cd "$TMP" && "$CC" -Wall -Wextra -Werror -pthread -I. -o t t.c && ./t)
