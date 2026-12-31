#!/bin/sh
# tests/multitouch.sh - two fingers in CarPlay (ioniqApp#131): the description for the phone, the 12-byte reports, and
# when the stock single touch stays. Runs the code of vendor/cpaac.c with stand-ins for Qt and libAirPlay.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CC=${CC:-cc}
[ "$(uname)" = Linux ] || { echo "multitouch.sh: skipped (needs Linux)"; exit 0; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
awk '/^\/\* ---- two fingers in CarPlay/ { f = 1 } f { print } /^\/\* ---- end of two fingers/ { exit }' "${1:-$ROOT/vendor/cpaac.c}" |
	sed "s|/rw_data/om/iap2/multitouch|$TMP/flag|" > "$TMP/mt.inc"
[ -s "$TMP/mt.inc" ] || { echo "FAIL: code not found"; exit 1; }
# the library that describes the touchscreen and sends the stock reports
cat > "$TMP/fw.c" <<'C'
#include <stddef.h>
#include <stdint.h>
int32_t AirPlayReceiverSessionSendHIDReport(void *, uint32_t, const void *, size_t);
void *fw_here(void) { return __builtin_return_address(0) ? (void *)fw_here : 0; }
int32_t fw_post(void *s, uint32_t id, int tip, int x, int y)
{
	uint8_t r[5] = { (uint8_t)tip, (uint8_t)x, (uint8_t)(x >> 8), (uint8_t)y, (uint8_t)(y >> 8) };
	return AirPlayReceiverSessionSendHIDReport(s, id, r, 5);
}
C
printf 'void *other_here(void) { return (void *)other_here; }\n' > "$TMP/other.c"
# Qt, and its Wayland part which hands it the touch events. Qt comes first, as it may on the car
cat > "$TMP/gui.c" <<'C'
int qt;
void _ZN22QWindowSystemInterface16handleTouchEventEP7QWindowmP12QTouchDeviceRK5QListINS_10TouchPointEE6QFlagsIN2Qt16KeyboardModifierEE(void *w, unsigned long t, void *d, const void *p, int m) { (void)w; (void)t; (void)d; (void)p; (void)m; qt++; }
void _ZN22QWindowSystemInterface16handleTouchEventEP7QWindowP12QTouchDeviceRK5QListINS_10TouchPointEE6QFlagsIN2Qt16KeyboardModifierEE(void *w, void *d, const void *p, int m) { _ZN22QWindowSystemInterface16handleTouchEventEP7QWindowmP12QTouchDeviceRK5QListINS_10TouchPointEE6QFlagsIN2Qt16KeyboardModifierEE(w, 0, d, p, m); }
C
cat > "$TMP/wl.c" <<'C'
void _ZN22QWindowSystemInterface16handleTouchEventEP7QWindowP12QTouchDeviceRK5QListINS_10TouchPointEE6QFlagsIN2Qt16KeyboardModifierEE(void *, void *, const void *, int);
void wl_touch(const void *p) { _ZN22QWindowSystemInterface16handleTouchEventEP7QWindowP12QTouchDeviceRK5QListINS_10TouchPointEE6QFlagsIN2Qt16KeyboardModifierEE((void *)0, (void *)0, p, 0); }
C
cat > "$TMP/t.c" <<'C'
#define _GNU_SOURCE
#include <assert.h>
#include <dlfcn.h>
#include <link.h>
#include <pthread.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#define EXPORT __attribute__((visibility("default")))
#define ERR_PARAM (-6705)
static int logs;
#define L(...) (logs++, printf(__VA_ARGS__), printf("\n"))
typedef int32_t (*SendHidFn)(void *, uint32_t, const void *, size_t);
static pthread_mutex_t g_sess_mu = PTHREAD_RECURSIVE_MUTEX_INITIALIZER_NP;
static char sess[8];
static void *g_session = sess;
static unsigned char priv[0x300];
static void *g_cp_priv = priv;
static int torn, sent;
extern int qt;
void wl_touch(const void *);
static size_t len;
static uint8_t last[64];
static int session_is_wireless(void *s) { return s != NULL; }
static int cpaac_teardown_wireless_session(void) { __atomic_store_n(&torn, 1, __ATOMIC_SEQ_CST); return 1; }
static int32_t air(void *s, uint32_t d, const void *r, size_t n) { assert(s == sess && (d == 7 || d == 9)); memcpy(last, r, len = n); sent++; return 0; }
static void *next(const char *n) { assert(strcmp(n, "AirPlayReceiverSessionSendHIDReport") == 0); return (void *)air; }
#include "mt.inc"
void *fw_here(void), *other_here(void);
int32_t fw_post(void *, uint32_t, int, int, int);

static const uint8_t stock[33] = { 0x05,0x0d,0x09,0x04,0xa1,0x01,0x09,0x42,0x25,0x01,0x75,0x01,0x81,0x02,0x95,0x07,0x81,0x03 };
static uint8_t desc[64];
static size_t desc_len;
static void add(const uint8_t *p, size_t n) { memcpy(desc + desc_len, p, n); desc_len += n; }
static void make(int bits)
{
	const uint8_t a[] = { 0x05,0x0d,0x09,0x04,0xa1,0x01,0x09,0x42,0x15,0x00,0x25,0x01,0x75,0x01,0x95,0x01,0x81,0x02,0x95,0x07,0x81,0x03,
		0x05,0x01,0x75,(uint8_t)bits,0x95,0x01,0x26,0x80,0x07,0x09,0x30,0x81,0x02,0x26,0xd0,0x02,0x09,0x31,0x81,0x02,0xc0 };
	desc_len = 0; add(a, sizeof a);
}
struct f { int id, state; double x, y; };
static void touch(int n, const struct f *f)
{
	static struct qt_touch_point p[4];
	struct { int ref, alloc, begin, end; void *item[8]; } d = { 1, 8, 2, 2 + n, { 0 } };
	for (int i = 0; i < n; i++) {
		memset(&p[i], 0x55, sizeof p[i]);
		p[i].id = f[i].id; p[i].state = f[i].state;
		p[i].area[0] = f[i].x - 4; p[i].area[1] = f[i].y - 4; p[i].area[2] = p[i].area[3] = 8;
		d.item[2 + i] = &p[i];
	}
	struct qt_list l = { (void *)&d };
	int before = qt;
	wl_touch(&l);
	assert(qt == before + 1);	/* the car always gets its own events */
}
#define T(...) touch(sizeof((struct f[]){ __VA_ARGS__ }) / sizeof(struct f), (struct f[]){ __VA_ARGS__ })
static void is(int t1, int x1, int y1, int t2, int x2, int y2)
{
	const int v[] = { 0, t1, x1 & 255, x1 >> 8, y1 & 255, y1 >> 8, 1, t2, x2 & 255, x2 >> 8, y2 & 255, y2 >> 8 };
	assert(len == 12);
	for (int i = 0; i < 12; i++) if (last[i] != v[i]) { printf("byte %d: %d, not %d\n", i, last[i], v[i]); abort(); }
}
static void flag(int on) { if (on) fclose(fopen(MULTITOUCH_FLAG, "w")); else unlink(MULTITOUCH_FLAG); }

int main(void)
{
	uint8_t out[128];
	*(int32_t *)(priv + 0x1f0) = 1;
	make(16);
	/* off by default: nothing changes, nothing is logged */
	assert(mt_offer(7, desc, desc_len, 1, fw_here(), out) == 0 && !logs);
	fw_post(sess, 7, 1, 100, 200); assert(len == 5 && last[0] == 1);
	fw_post(sess, 7, 0, 100, 200); T({ 1, 1, 5, 5 }, { 2, 1, 9, 9 }); assert(sent == 2);
	flag(1);
	assert(mt_offer(7, desc, desc_len, 0, fw_here(), out) == 0);		/* the cable */
	assert(mt_offer(7, desc, desc_len, 1, other_here(), out) == 0);		/* reports would not be seen */
	assert(mt_offer(7, stock, sizeof stock, 1, fw_here(), out) == 0);	/* no x and y */
	make(8); assert(mt_offer(7, desc, desc_len, 1, fw_here(), out) == 0);	/* another report */
	const uint8_t keys[] = { 0x05,0x0c,0x09,0x01,0xa1,0x01,0x05,0x0c,0xc0 };
	make(16);
	size_t n = mt_offer(7, desc, desc_len, 1, fw_here(), out);
	assert(n > 60 && n < sizeof out && out[0] == 0x05 && out[1] == 0x0d && out[n - 1] == 0xc0);
	assert(mt_offer(9, keys, sizeof keys, 1, fw_here(), out + 100) == 0 && g_mt.on);	/* the button device after it */
	int bits = 0, size = 0, count = 0, depth = 0, w = 0, h = 0, max = 0;
	for (size_t i = 0; i < n; i += 1 + (out[i] & 3)) {
		int v = (out[i] & 3) == 2 ? out[i + 1] | out[i + 2] << 8 : out[i + 1];
		switch (out[i] & 0xfc) {
		case 0x74: size = v; break;
		case 0x94: count = v; break;
		case 0x24: max = v; break;
		case 0x80: bits += size * count; break;
		case 0xa0: depth++; break;
		case 0xc0: depth--; break;
		case 0x08: if (v == 0x30) w += max; else if (v == 0x31) h += max; break;
		}
	}
	assert(bits == 96 && depth == 0 && w == 2 * 1920 && h == 2 * 720);

	/* one finger; the picture is 640 px to the right (split screen) */
	T({ 4, 1, 1000, 300 }); fw_post(sess, 7, 1, 360, 300); is(1, 360, 300, 0, 0, 0);
	T({ 4, 2, 1010, 300 }); fw_post(sess, 7, 1, 370, 300); is(1, 370, 300, 0, 0, 0);
	/* the second one goes down, moves, the first moves, the second lifts */
	T({ 4, 4, 1010, 300 }, { 5, 1, 1100, 350 }); is(1, 370, 300, 1, 460, 350);
	T({ 4, 4, 1010, 300 }, { 5, 2, 1150, 360 }); is(1, 370, 300, 1, 510, 360);
	int k = sent; T({ 4, 4, 1010, 300 }, { 5, 4, 1150, 360 }); assert(sent == k);
	T({ 4, 2, 950, 290 }, { 5, 4, 1150, 360 }); fw_post(sess, 7, 1, 310, 290); is(1, 310, 290, 1, 510, 360);
	T({ 4, 4, 950, 290 }, { 5, 8, 1150, 360 }); is(1, 310, 290, 0, 510, 360);
	/* again, and now the first one lifts before the second */
	T({ 4, 4, 950, 290 }, { 6, 1, 700, 10 }); is(1, 310, 290, 1, 60, 10);
	T({ 4, 8, 950, 290 }, { 6, 2, 600, 10 }); is(1, 310, 290, 1, 0, 10);	/* outside: at the edge */
	fw_post(sess, 7, 0, 310, 290); is(0, 310, 290, 1, 0, 10);
	T({ 6, 8, 600, 10 }); is(0, 310, 290, 0, 0, 10);
	/* a second finger alone is not sent, and the buttons are left as they are */
	k = sent; T({ 8, 1, 700, 100 }, { 9, 1, 800, 100 }); T({ 8, 8, 700, 100 }, { 9, 8, 800, 100 }); assert(sent == k);
	assert(AirPlayReceiverSessionSendHIDReport(sess, 9, "\x10", 1) == 0 && len == 1);
	/* the car takes a touch away without lifting it: the next finger is the first one again */
	T({ 20, 1, 700, 100 }, { 21, 1, 800, 100 }); T({ 22, 1, 900, 200 });
	assert(g_mt.first.id == 22 && g_mt.second.id == -1);
	fw_post(sess, 7, 1, 260, 200); is(1, 260, 200, 0, 0, 10);
	T({ 22, 4, 900, 200 }, { 23, 1, 1000, 200 }); is(1, 260, 200, 1, 360, 200);
	T({ 22, 4, 900, 200 }); is(1, 260, 200, 0, 360, 200);
	fw_post(sess, 7, 0, 260, 200); T({ 22, 8, 900, 200 });
	/* a picture in another scale: finger 1 goes on, finger 2 stays out */
	T({ 1, 1, 400, 400 }); fw_post(sess, 7, 1, 200, 200); T({ 1, 2, 900, 400 }); fw_post(sess, 7, 1, 450, 200);
	T({ 1, 4, 900, 400 }, { 2, 1, 500, 500 }); fw_post(sess, 7, 1, 450, 200); is(1, 450, 200, 0, 360, 200);
	fw_post(sess, 7, 0, 450, 200); T({ 1, 8, 900, 400 }, { 2, 8, 500, 500 });
	assert(!torn);

	/* a new session in which AppProjection's reports do not come through: back to one finger by itself */
	assert(mt_offer(7, desc, desc_len, 1, fw_here(), out) == n);
	for (int i = 0; i < 6; i++) { assert(!g_mt.failed); T({ 1, 1, 50, 50 }); T({ 1, 8, 50, 50 }); }
	for (int i = 0; i < 200 && !__atomic_load_n(&torn, __ATOMIC_SEQ_CST); i++) usleep(10000);
	assert(torn && mt_offer(7, desc, desc_len, 1, fw_here(), out) == 0);
	flag(0);
	return 0;
}
C
printf '{ AirPlayReceiverSessionSendHIDReport; };\n' > "$TMP/list"
"$CC" -shared -fPIC -Wl,-z,lazy -o "$TMP/libfw.so" "$TMP/fw.c"
"$CC" -shared -fPIC -o "$TMP/libother.so" "$TMP/other.c"
"$CC" -shared -fPIC -Wl,-soname,libQt5Gui.so.5 -Wl,-Bsymbolic-functions -o "$TMP/libQt5Gui.so.5" "$TMP/gui.c"
"$CC" -shared -fPIC -Wl,-z,relro,-z,now -o "$TMP/libwl.so" "$TMP/wl.c" "$TMP/libQt5Gui.so.5"
"$CC" -Wall -Wextra -Werror -Wno-missing-field-initializers -Wno-cast-function-type -o "$TMP/t" "$TMP/t.c" \
	-Wl,--dynamic-list="$TMP/list" -L"$TMP" "$TMP/libQt5Gui.so.5" -lwl -lfw -lother -Wl,-rpath,"$TMP" -lpthread -ldl
"$TMP/t" > "$TMP/out" 2>&1 || { cat "$TMP/out"; echo "FAIL"; exit 1; }
[ -z "${VERBOSE:-}" ] || cat "$TMP/out"
echo "multitouch.sh: OK"
