#!/bin/sh
# tests/aa-dhu.sh - aa-dhu-on: the car is reported to Android Auto as Google / Desktop Head Unit.
#   - vendor/aawireless.c, extracted: the names at the top level and in headunit_info, all else unchanged,
#     with and without the names in the original, together with the EV + DPI rewrite, broken input refused
#   - MessageRouter::queueOutgoing itself: off = the same bytes, on = the new names, other messages untouched
#   - driving status and speed (SensorBatch) go out byte for byte, before and after the names are replaced
#   - usb-control/payload.sh: the markers set and clear the setting
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=${1:-$ROOT/vendor/aawireless.c}
CC=${CC:-cc}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

awk '/^\/\* ---- Minimal bounds-checked Protobuf wire reader\/writer ---- \*\// { on = 1 }
     on { print }
     /^\/\* ---- end of DHU identity ---- \*\// { exit }' "$SRC" > "$TMP/sdr.inc"
grep -q '^/\* ---- end of DHU identity' "$TMP/sdr.inc" || fail "DHU block not found"
awk '/^void _ZN13MessageRouter13queueOutgoingEhPvm\(/ { on = 1 }
     on && /Piggyback periodic 0x8003/ { print "}"; exit }
     on { print }' "$SRC" > "$TMP/queue.inc"
grep -q 'aaw_dhu_enabled()' "$TMP/queue.inc" || fail "queueOutgoing does not use the DHU names"

cat > "$TMP/t.c" <<'E2'
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define AAW_CPAAC_OFF_FLAG    "./cpaac.off"
#define AAW_DPI_RUN_FILE      "./aa.dpi"
#define AAW_DPI_IONIQAPP_FILE "./ioniqapp_aa_dpi"
#define AAW_DPI_OM_FILE       "./om_aa_dpi"
#define AAW_DISPLAY_CONF_FILE "./display.conf"
#define AAW_DHU_RUN_FILE      "./aa.dhu"
#define AAW_DHU_OM_FILE       "./om_aa_dhu"
#define AAW_DPI_MIN 80
#define AAW_DPI_MAX 400

static double g_now_ms = 1000.0;
static double aaw_mono_ms(void) { return g_now_ms += 2000.0; }
static int read_small_file(const char *path, char *buf, size_t cap)
{
	FILE *f = fopen(path, "r");
	if (!f) return -1;
	size_t n = fread(buf, 1, cap - 1, f);
	fclose(f);
	buf[n] = '\0';
	return 0;
}
static void cpaac_log_ext(const char *fmt, ...) { (void)fmt; }

#include "sdr.inc"

/* what queueOutgoing needs around it */
typedef void (*QueueOutgoingFn)(void *, uint8_t, void *, size_t);
static uint8_t g_sent[4096]; static size_t g_sent_len; static int g_sent_n;
static void fake_queue(void *r, uint8_t ch, void *buf, size_t len)
{
	(void)r; (void)ch;
	assert(len <= sizeof(g_sent));
	memcpy(g_sent, buf, len); g_sent_len = len; g_sent_n++;
}
static QueueOutgoingFn real_queue_outgoing_fn(void) { return fake_queue; }
static int g_ev_reentry, g_aa_sdr_has_1080p, g_aa_ev_active_fast, g_ev_on;
static pthread_mutex_t g_aa_ev_mu = PTHREAD_MUTEX_INITIALIZER;
static struct {
	int have_hdr; struct { uint8_t n_connectors, connectors[8]; } hdr;
	void *router, *sensor_self; uint8_t sensor_ch; int active, sub_6, sub_23, sub_25;
	int period_ms; double last_push_ms; uint32_t last_pushed_seq, sent_batches;
} g_aa_ev;
static int aa_ev_enabled(void) { return g_ev_on; }
static void aa_ev_refresh_locked(double now, int force) { (void)now; (void)force; }
static int aaw_sdr_scan_has_1080p(const uint8_t *p, size_t n) { (void)p; (void)n; return 1; }
void _ZN13MessageRouter13queueOutgoingEhPvm(void *router, uint8_t ch, void *buf, size_t len);
#include "queue.inc"

static void touch(const char *p) { FILE *f = fopen(p, "w"); assert(f); fclose(f); }
static void put_str(PbBuf *b, uint32_t field, const char *s) { pb_buf_bytes(b, field, (const uint8_t *)s, strlen(s)); }
static void put_int(PbBuf *b, uint32_t field, uint64_t v) { pb_buf_tag(b, field, 0); pb_buf_varint(b, v); }

/* ServiceDiscoveryResponse with its message id; names: with the car's names or without any */
static void make_sdr(PbBuf *b, int names, int info)
{
	static const uint8_t hdr[2] = { 0, 6 };
	PbBuf s1, sss, svc, vc, mss, hi;
	pb_buf_init(b); pb_buf_put(b, hdr, 2);
	pb_buf_init(&s1); put_int(&s1, 1, 13);	/* a sensor of the car: driving status */
	pb_buf_init(&sss); pb_buf_bytes(&sss, 1, s1.data, s1.len);
	pb_buf_init(&svc); put_int(&svc, 1, 2); pb_buf_bytes(&svc, 2, sss.data, sss.len);
	pb_buf_bytes(b, 1, svc.data, svc.len);
	pb_buf_free(&svc);
	pb_buf_init(&vc); put_int(&vc, 1, 3); put_int(&vc, 5, 240);
	pb_buf_init(&mss); pb_buf_bytes(&mss, 4, vc.data, vc.len);
	pb_buf_init(&svc); put_int(&svc, 1, 3); pb_buf_bytes(&svc, 3, mss.data, mss.len);
	pb_buf_bytes(b, 1, svc.data, svc.len);
	pb_buf_free(&svc); pb_buf_free(&s1); pb_buf_free(&sss); pb_buf_free(&vc); pb_buf_free(&mss);
	if (names) { put_str(b, 2, "Hyundai"); put_str(b, 3, "IONIQ 5"); }
	put_str(b, 4, "2022"); put_str(b, 5, "id-123"); put_int(b, 6, 0);
	if (names) { put_str(b, 7, "LGE"); put_str(b, 8, "Gen5W"); }
	put_str(b, 9, "build"); put_str(b, 10, "1.0"); put_int(b, 13, 2); put_str(b, 14, "Car");
	if (info) {
		pb_buf_init(&hi);
		if (names) { put_str(&hi, 1, "Hyundai"); put_str(&hi, 2, "IONIQ 5"); }
		put_str(&hi, 3, "2022"); put_str(&hi, 4, "id-123");
		if (names) { put_str(&hi, 5, "LGE"); put_str(&hi, 6, "Gen5W"); }
		put_str(&hi, 7, "build"); put_str(&hi, 8, "1.0");
		pb_buf_bytes(b, 17, hi.data, hi.len);
		pb_buf_free(&hi);
	}
}

/* The one field <n> of a message holds the text <s> */
static void want_str(const uint8_t *p, size_t len, uint32_t n, const char *s)
{
	size_t pos = 0; PbField f; int rc, seen = 0;
	while ((rc = pb_next(p, len, &pos, &f)) > 0)
		if (f.field == n) { assert(f.wt == 2 && f.blen == strlen(s) && !memcmp(f.bytes, s, f.blen)); seen++; }
	assert(rc == 0 && seen == 1);
}

/* Everything but the names, in its order, is the same in both messages; inside field 17 too */
static void same_rest(const uint8_t *a, size_t al, const uint8_t *b, size_t bl, int top)
{
	size_t pa = 0, pb = 0; PbField fa, fb; int ra, rb;
	for (;;) {
#define NAME(x) (top ? (x == 2 || x == 3) : (x == 1 || x == 2))
		do ra = pb_next(a, al, &pa, &fa); while (ra > 0 && NAME(fa.field));
		do rb = pb_next(b, bl, &pb, &fb); while (rb > 0 && NAME(fb.field));
		assert(ra >= 0 && ra == rb);
		if (ra == 0) return;
		assert(fa.field == fb.field && fa.wt == fb.wt);
		if (top && fa.field == 17) { same_rest(fa.bytes, fa.blen, fb.bytes, fb.blen, 0); continue; }
		assert(fa.raw_len == fb.raw_len && !memcmp(a + fa.raw_off, b + fb.raw_off, fa.raw_len));
	}
}

static void want_dhu(const uint8_t *p, size_t len, int info)
{
	assert(len > 2 && p[0] == 0 && p[1] == 6);
	p += 2; len -= 2;
	want_str(p, len, 2, "Google"); want_str(p, len, 3, "Desktop Head Unit");
	want_str(p, len, 4, "2022"); want_str(p, len, 5, "id-123");
	size_t pos = 0; PbField f; int seen = 0;
	while (pb_next(p, len, &pos, &f) > 0) {
		if (f.field != 17) continue;
		seen++;
		want_str(f.bytes, f.blen, 1, "Google"); want_str(f.bytes, f.blen, 2, "Desktop Head Unit");
		want_str(f.bytes, f.blen, 4, "id-123");
	}
	assert(seen == info);
}

static void send_sdr(PbBuf *b)
{
	g_sent_n = 0;
	_ZN13MessageRouter13queueOutgoingEhPvm(&g_sent, 0, b->data, b->len);
	assert(g_sent_n == 1);
}

int main(void)
{
	PbBuf b;
	for (int names = 0; names < 2; names++) for (int info = 0; info < 2; info++) {
		uint8_t *out; size_t n;
		make_sdr(&b, names, info);
		assert(aaw_rewrite_sdr_dhu(b.data + 2, b.len - 2, &out, &n) == 0);
		want_dhu(out, n, info);
		same_rest(b.data + 2, b.len - 2, out + 2, n - 2, 1);
		free(out);

		/* off: the very same bytes */
		send_sdr(&b);
		assert(g_sent_len == b.len && !memcmp(g_sent, b.data, b.len));
		/* on, by each of the two files; cpaac.off wins */
		touch(AAW_DHU_RUN_FILE); send_sdr(&b); want_dhu(g_sent, g_sent_len, info);
		same_rest(b.data + 2, b.len - 2, g_sent + 2, g_sent_len - 2, 1);
		unlink(AAW_DHU_RUN_FILE);
		touch(AAW_DHU_OM_FILE); send_sdr(&b); want_dhu(g_sent, g_sent_len, info);
		touch(AAW_CPAAC_OFF_FLAG); send_sdr(&b);
		assert(g_sent_len == b.len && !memcmp(g_sent, b.data, b.len));
		unlink(AAW_CPAAC_OFF_FLAG);

		/* with EV and DPI: = the EV + DPI rewrite of the message, with the DHU names */
		FILE *f = fopen(AAW_DPI_RUN_FILE, "w"); assert(f); fputs("160\n", f); fclose(f);
		g_ev_on = 1;
		send_sdr(&b); want_dhu(g_sent, g_sent_len, info);
		uint8_t both[4096]; size_t both_len = g_sent_len;
		memcpy(both, g_sent, g_sent_len);
		unlink(AAW_DHU_OM_FILE);
		send_sdr(&b);
		assert(g_sent_len != b.len);	/* EV + DPI alone */
		same_rest(g_sent + 2, g_sent_len - 2, both + 2, both_len - 2, 1);
		g_ev_on = 0; unlink(AAW_DPI_RUN_FILE);
		pb_buf_free(&b);
	}

	/* a broken message goes out as it is; other messages and channels are not looked at */
	touch(AAW_DHU_RUN_FILE);
	uint8_t bad[] = { 0, 6, 0x12, 0x7f, 'x' }, other[] = { 0, 7, 0x12, 1, 'x' };
	_ZN13MessageRouter13queueOutgoingEhPvm(&g_sent, 0, bad, sizeof(bad));
	assert(g_sent_len == sizeof(bad) && !memcmp(g_sent, bad, sizeof(bad)));
	_ZN13MessageRouter13queueOutgoingEhPvm(&g_sent, 0, other, sizeof(other));
	assert(g_sent_len == sizeof(other) && !memcmp(g_sent, other, sizeof(other)));
	make_sdr(&b, 1, 1);
	_ZN13MessageRouter13queueOutgoingEhPvm(&g_sent, 3, b.data, b.len);
	assert(g_sent_len == b.len && !memcmp(g_sent, b.data, b.len));
	pb_buf_free(&b);

	/* the driving restrictions: SensorBatch (0x8003) on the sensor channel, with driving_status_data (13)
	 * { status(1) } and speed_data (3) { speed_e3(1) }, the same bytes, one for one, option on */
	static const int status[] = { 0x1b, 0, 0x1b, 0x1f, 1 };
	for (int ev = 0; ev < 2; ev++) for (size_t i = 0; i < sizeof(status) / sizeof(status[0]); i++) {
		static const uint8_t batch[2] = { 0x80, 0x03 };
		PbBuf d, m;
		g_ev_on = ev;
		pb_buf_init(&d); put_int(&d, 1, (uint64_t)status[i]);
		pb_buf_init(&m); pb_buf_put(&m, batch, 2); pb_buf_bytes(&m, 13, d.data, d.len);
		pb_buf_free(&d); pb_buf_init(&d); put_int(&d, 1, 13900);
		pb_buf_bytes(&m, 3, d.data, d.len);
		make_sdr(&b, 1, 0); send_sdr(&b); want_dhu(g_sent, g_sent_len, 0); pb_buf_free(&b);
		g_sent_n = 0;
		_ZN13MessageRouter13queueOutgoingEhPvm(&g_sent, 2, m.data, m.len);
		assert(g_sent_n == 1 && g_sent_len == m.len && !memcmp(g_sent, m.data, m.len));
		pb_buf_free(&d); pb_buf_free(&m);
	}
	return 0;
}
E2
(cd "$TMP" && "$CC" -g -Wall -Wextra -Werror -Wno-unused-variable ${SAN:-} -pthread -I. -o t t.c && ./t) || fail "C part"

# --- the markers ---
mkdir -p "$TMP/bin" "$TMP/run"
for c in mount systemctl chsmack; do printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/$c"; chmod +x "$TMP/bin/$c"; done
PATH=$TMP/bin:$PATH; export PATH
sed -e "s|/tmp/|$TMP/|g; s|/rw_data|$TMP/rw|g; s|/etc/systemd|$TMP/etc|g; s|/run/|$TMP/run/|g" \
	-e 's|^reboot_hu() {$|reboot_hu() { return 0|' "$ROOT/usb-control/payload.sh" > "$TMP/payload.sh"
grep -q '^reboot_hu() { return 0' "$TMP/payload.sh" || fail "reboot_hu not replaced"
stick() {	# <marker> [<text>]
	rm -rf "$TMP/usb"; mkdir -p "$TMP/usb" "$TMP/run/iap2bt"; rm -f "$TMP/run/iap2bt/aa.reconn"
	cp "$TMP/payload.sh" "$TMP/usb/payload.sh"; printf '%s' "${2:-}" > "$TMP/usb/$1"
	sh "$TMP/usb/payload.sh" "$TMP/usb" > "$TMP/out" 2>&1 || fail "$1: $(cat "$TMP/out")"
	[ -f "$TMP/run/iap2bt/aa.reconn" ] || fail "$1: no reconnect"
}
stick aa-dhu-on
[ -f "$TMP/rw/om/iap2/aa_dhu" ] && [ -f "$TMP/run/iap2bt/aa.dhu" ] && [ -f "$TMP/usb/aa-dhu-on.done" ] || fail "aa-dhu-on"
stick aa-dhu-off
[ ! -e "$TMP/rw/om/iap2/aa_dhu" ] && [ ! -e "$TMP/run/iap2bt/aa.dhu" ] && [ -f "$TMP/usb/aa-dhu-off.done" ] || fail "aa-dhu-off"
stick aa-dhu-on.txt
[ -f "$TMP/rw/om/iap2/aa_dhu" ] || fail "aa-dhu-on.txt"
stick aa-dhu-on unit	# a word from the test build is of no effect any more
[ -f "$TMP/rw/om/iap2/aa_dhu" ] && [ ! -s "$TMP/run/iap2bt/aa.dhu" ] || fail "aa-dhu-on with a word"
grep -q 'aa_dhu" \]' "$ROOT/templates/iap2_bridge.sh.in" || fail "not set again at boot"
echo "PASS: aa-dhu (names replaced, all else unchanged, with EV + DPI, off = same bytes, driving status and speed untouched, markers)"
