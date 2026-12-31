#!/bin/sh
# tests/mute-keys.sh - PAUSE and PLAY for "pause on mute" (ioniqApp#58): the shipped media_key() of vendor/cpaac.c,
# the button descriptor with and without the option, and what stands in the way of Play.
# And the same for Android Auto: aaw_media_key() of vendor/aawireless.c.
# Usage: tests/mute-keys.sh [cpaac.c] [aawireless.c]
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=${1:-$ROOT/vendor/cpaac.c}
AAW=${2:-$ROOT/vendor/aawireless.c}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

part() { awk -v a="$1" -v b="$2" 'index($0, a) == 1 && !/\);$/ { on = 1 } on && index($0, b) == 1 { exit } on { print }' "$SRC"; }
part 'static const uint8_t k_hid_btn_stock' '/* ---- diagnostics:' | sed 's|"/rw_data/om/iap2/mute_pause"|"mute_pause"|' > "$TMP/hid.inc"
part '/* Press + release a button' '/* External CarPlay RequestUI' > "$TMP/tap.inc"
part 'static const char *media_key' '/* ---- end of mute keys' > "$TMP/key.inc"
awk '/^\/\* ---- mute keys/ { on = 1 } /^\/\* ---- end of mute keys/ { exit } on { print }' "$AAW" > "$TMP/aa.inc"
grep -q '^int aaw_media_key' "$TMP/aa.inc" && grep -q 'return NULL;' "$TMP/key.inc" && grep -q '^static int send_hid_tap' "$TMP/tap.inc" || { echo "FAIL: code not found in $SRC"; exit 1; }

cat > "$TMP/t.c" <<'EOF'
#define _GNU_SOURCE
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#define EXPORT
#define ERR_PARAM (-6705)
#define L(...) do { } while (0)
static int off, wired, wireless = 1, bad;
static int disabled(void) { return off; }
static int in_wired_info(void) { return wired; }
/* the touchscreen: tests/multitouch.sh */
static size_t mt_offer(uint32_t dev, const uint8_t *desc, size_t len, int wireless, const void *caller, uint8_t *out)
{
	(void)dev; (void)desc; (void)len; (void)wireless; (void)caller; (void)out;
	return 0;
}
static pthread_mutex_t g_sess_mu = PTHREAD_MUTEX_INITIALIZER;
static void *g_session;
static unsigned g_session_no, g_audio_takes;
static int session_is_wireless(void *s) { return s && wireless; }
static double clk = 1e6;
static double mono_ms(void) { return clk; }
static uint8_t desc[64], keys[16];
static size_t desc_len;
static int nkeys, rc;
static int32_t add_hid(void **a, uint32_t id, const char *n, uint16_t v, uint32_t c, uint16_t p, const void *d, size_t len, void *u)
{ (void)a; (void)id; (void)n; (void)v; (void)c; (void)p; (void)u; memcpy(desc, d, len); desc_len = len; return 0; }
static int32_t send_key(void *s, uint32_t id, const void *p, size_t len)
{ (void)s; if (nkeys < 16 && id == 7 && len == 1) keys[nkeys++] = *(const uint8_t *)p; return rc; }
static void *next(const char *s) { return strstr(s, "AddHID") ? (void *)add_hid : (void *)send_key; }
#include "hid.inc"
typedef int32_t (*SendHidFn)(void *, uint32_t, const void *, size_t);
#include "tap.inc"
/* Android Auto */
#define AA_MEDIA_STATE_PLAYING 2u
#define cpaac_log_ext(...) do { } while (0)
typedef void (*AaSendKeyEventFn)(void *, unsigned int, int);
static pthread_mutex_t g_np_mu = PTHREAD_MUTEX_INITIALIZER;
static uint32_t g_np_media_state;
static int aa_wireless = 1, g_aa_inited, locked, aa_down, aa_up, aa_bad;
static void *g_aa_iface;
static int aaw_np_wireless_active(void) { return aa_wireless; }
static double aaw_mono_ms(void) { return clk; }
static void aaw_night_lock(void) { locked++; }
static void aaw_night_unlock(void) { locked--; }
static void aa_key(void *self, unsigned int code, int action)
{ if (self != g_aa_iface || code != 85 || locked != 1) aa_bad = 1; if (action) aa_up++; else aa_down++; }
static AaSendKeyEventFn g_real_aa_send_key_event = aa_key;
#include "aa.inc"
#include "key.inc"
#define CHECK(c, m) do { int ok_ = !!(c); printf("%s: %s\n", ok_ ? "ok" : "FAIL", m); bad |= !ok_; } while (0)
static void info(void) { void *a = NULL; AirPlayInfoArrayAddHIDDevice(&a, 7, "Buttons", 1, 2, 3, k_hid_btn_stock, sizeof k_hid_btn_stock, NULL); }
/* the key that arrived (press and release), 0 = none */
static int key(int play) { nkeys = 0; clk += 100; const char *no = media_key(play); return no ? 0 : nkeys == 2 && keys[1] == 0 ? keys[0] : -1; }
/* 1 = play/pause was pressed and released in Android Auto, 0 = nothing; CarPlay must get no key */
static int aa(int play, double later)
{
	aa_down = aa_up = nkeys = 0; clk += later;
	const char *no = media_key(play);
	return aa_bad || nkeys || locked || aa_down != aa_up || aa_down != !no ? -1 : aa_down;
}
/* bits of the report the descriptor describes; checks that the usages match the count */
static int report_bits(void)
{
	int bits = 0, size = 0, count = 0, usages = 0, first = 1;
	for (size_t i = 6; i < desc_len;) {
		int n = desc[i] & 3, tag = desc[i] & 0xfc, v = n ? desc[i + 1] : 0;
		if (tag == 0x08) usages++;
		if (tag == 0x74) size = v;
		if (tag == 0x94) count = v;
		if (tag == 0x80) { bits += size * count; if (first && usages != count) return -1; first = 0; }
		i += (size_t)n + 1;
	}
	return bits;
}
int main(void)
{
	int s1, s2;
	info();
	CHECK(desc_len == 36 && !memchr(desc, 0xb1, desc_len) && report_bits() == 8, "option off: no Pause key, one byte");
	g_session = &s1; g_session_no = 1;
	CHECK(key(0) == 0, "option switched on after connecting: no key without a descriptor for it");
	fclose(fopen("mute_pause", "w"));
	info();
	CHECK(desc_len == 38 && desc[19] == 0x09 && desc[20] == 0xb1 && report_bits() == 8, "option on: Pause is the 6th key, still one byte");
	CHECK(key(1) == 0, "Play without a pause of ours: nothing");
	CHECK(key(0) == 0x20 && key(1) == 0x01, "Pause, then Play");
	CHECK(key(1) == 0, "Play only once");
	key(0); g_audio_takes++;
	CHECK(key(1) == 0, "the car took the sound (its radio): it stays");
	clk += 9000; key(0); g_audio_takes++; key(0);
	CHECK(key(1) == 0, "also when Pause was pressed twice");
	clk += 9000; key(0); g_audio_takes++; clk += 9000; key(0);
	CHECK(key(1) == 0x01, "a later mute counts on its own");
	key(0); g_session = &s2; g_session_no = 2;
	CHECK(key(1) == 0, "another session");
	key(0); g_session = NULL;
	CHECK(key(1) == 0 && key(0) == 0, "no session");
	g_session = &s2; g_mic_ms = (int64_t)clk;
	CHECK(key(0) == 0, "Siri or a call: no Pause");
	clk += 2000;
	CHECK(key(0) == 0x20, "after it");
	g_mic_ms = (int64_t)clk;
	CHECK(key(1) == 0, "Siri or a call: no Play");
	clk += 2000;
	wireless = 0;
	CHECK(key(0) == 0, "by cable: nothing");
	wireless = 1; rc = -1;
	CHECK(key(0) == 0 && key(1) == 0, "refused by the receiver: not counted as paused");
	rc = 0; off = 1;
	CHECK(key(0) == 0, "addioCable off");
	off = 0; wireless = 1; g_session = NULL;
	g_aa_iface = &s1; g_aa_inited = 1; g_np_media_state = 2;
	CHECK(aa(1, 9000) == 0, "Android Auto plays: no Play");
	CHECK(aa(0, 9000) == 1, "Android Auto plays: Pause");
	g_np_media_state = 3;
	CHECK(aa(0, 9000) == 0, "Android Auto paused: the toggle is not pressed for Pause");
	CHECK(aa(1, 100) == 1, "Android Auto paused: Play");
	g_np_media_state = 2;
	CHECK(aa(0, 9000) == 1 && aa(0, 300) == 0 && aa(1, 300) == 1 && aa(1, 300) == 0 && aa(0, 300) == 1,
	      "quick mute and unmute, before the phone tells its state");
	CHECK(aa(0, 1900) == 1, "still playing after 2 s: once more");
	g_aa_inited = 0;
	CHECK(aa(0, 9000) == 0, "Android Auto is ending: no key");
	g_aa_inited = 1; off = 1;
	CHECK(aa(0, 9000) == 0, "addioCable off");
	off = 0; g_session = &s1; g_np_media_state = 0; rc = 0;
	CHECK(key(0) == 0x20, "no Android Auto: CarPlay gets its key");
	return bad;
}
EOF
${CC:-cc} -std=gnu11 -Wall -Wno-unused -I"$TMP" -o "$TMP/t" "$TMP/t.c" -lpthread
cd "$TMP" && ./t || { echo "mute-keys: FAILED"; exit 1; }
# the shim notes when the car takes the sound, and answers the two commands
grep -q 'main_audio.type == 1) __atomic_add_fetch(&g_audio_takes' "$SRC" && grep -q 'strcmp(cmd, "PAUSE\\n") == 0' "$SRC" || { echo "FAIL: not connected"; exit 1; }
echo "mute-keys: ok"
