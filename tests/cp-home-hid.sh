#!/bin/sh
# tests/cp-home-hid.sh - shipped vendor/cpaac.c HID AC Home descriptor extension and poll_requi() routing (ioniqApp#81).
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=${1:-$ROOT/vendor/cpaac.c}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

part() { awk -v a="$1" -v b="$2" 'index($0, a) == 1 && !/\);$/ { on = 1 } on && b != "" && index($0, b) == 1 { exit } on { print } on && b == "" && /}$/ && !/^\t/ { exit }' "$SRC"; }
part 'static const uint8_t k_hid_btn_stock' '/* ---- diagnostics:' > "$TMP/hid.inc"
part 'static int requi_url_allowed' '/* From cp_ctrl_thread,' > "$TMP/requi.inc"
grep -q '^EXPORT int32_t AirPlayInfoArrayAddHIDDevice' "$TMP/hid.inc" || { echo "FAIL: AirPlayInfoArrayAddHIDDevice not extracted"; exit 1; }
grep -q '^static int send_hid_home_tap' "$TMP/requi.inc" && grep -q '^static int poll_requi' "$TMP/requi.inc" || { echo "FAIL: poll_requi not extracted"; exit 1; }

cat > "$TMP/t.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define EXPORT
#define ERR_PARAM (-6705)
#define REQUI_FILE "cpaac.requi"
#define REQUI_TTL_MS 15000.0
#define L(...) do { } while (0)

enum { SCR_UNKNOWN, SCR_NORMAL, SCR_PASSING };
static int g_screen = SCR_NORMAL;
static int g_dis = 0;
static int g_wired = 0;
static int disabled(void) { return g_dis; }
static int in_wired_info(void) { return g_wired; }

static pthread_mutex_t g_sess_mu = PTHREAD_MUTEX_INITIALIZER;
static void *g_session = NULL;
static void *g_cp_priv = NULL;
static int g_wireless = 1;
static int session_is_wireless(void *s) { return s != NULL && g_wireless; }

static struct {
	int pending;
	double since;
	char url[24];
} g_requi;

/* the touchscreen: tests/multitouch.sh */
static size_t mt_offer(uint32_t dev, const uint8_t *desc, size_t len, int wireless, const void *caller, uint8_t *out)
{
	(void)dev; (void)desc; (void)len; (void)wireless; (void)caller; (void)out;
	return 0;
}

/* Capture calls to real AirPlayInfoArrayAddHIDDevice */
static uint32_t last_add_id;
static uint8_t last_add_desc[64];
static size_t last_add_len;
static int add_calls;
static int32_t mock_add_hid(void **arr, uint32_t in_id, const char *name,
                            uint16_t vid, uint32_t cc, uint16_t pid,
                            const void *desc, size_t desc_len, void *disp_uuid)
{
	(void)arr; (void)name; (void)vid; (void)cc; (void)pid; (void)disp_uuid;
	add_calls++;
	last_add_id = in_id;
	last_add_len = desc_len < sizeof last_add_desc ? desc_len : sizeof last_add_desc;
	if (desc && last_add_len) memcpy(last_add_desc, desc, last_add_len);
	return 0;
}

/* Capture calls to AirPlayReceiverSessionSendHIDReport */
static int hid_calls;
static uint32_t hid_ids[8];
static uint8_t hid_bytes[8];
static size_t hid_lens[8];
static int32_t mock_send_hid(void *sess, uint32_t dev_id, const void *ptr, size_t len)
{
	(void)sess;
	if (hid_calls < 8) {
		hid_ids[hid_calls] = dev_id;
		hid_lens[hid_calls] = len;
		hid_bytes[hid_calls] = (ptr && len > 0) ? *(const uint8_t *)ptr : 0xff;
	}
	hid_calls++;
	return 0;
}

static void *next(const char *sym)
{
	if (strcmp(sym, "AirPlayInfoArrayAddHIDDevice") == 0) return (void *)mock_add_hid;
	if (strcmp(sym, "AirPlayReceiverSessionSendHIDReport") == 0) return (void *)mock_send_hid;
	return NULL;
}

/* Capture calls to want_ask_url */
static int ask_calls;
static int ask_untake;
static char ask_url[32];
static int want_ask_url(void *priv, int untake, const char *url, int32_t *rc, int32_t *ru)
{
	(void)priv;
	if (!g_session || !g_wireless) return 0;
	ask_calls++;
	ask_untake = untake;
	snprintf(ask_url, sizeof ask_url, "%s", url ? url : "");
	*rc = 0;
	*ru = 0;
	return 1;
}

#include "hid.inc"
#include "requi.inc"

static int bad;
#define CHECK(c, m) do { int ok_ = !!(c); printf("%s: %s\n", ok_ ? "ok" : "FAIL", m); bad |= !ok_; } while (0)

static void write_requi(const char *s)
{
	FILE *f = fopen(REQUI_FILE, "w");
	fputs(s, f);
	fclose(f);
}

int main(void)
{
	void *arr = NULL;
	uint8_t other_desc[8] = {0x05, 0x0b, 0x09, 0x01, 0xa1, 0x01, 0x00, 0xc0};

	/* 1. Non-matching descriptor passes through unchanged */
	AirPlayInfoArrayAddHIDDevice(&arr, 1, "Telephony", 0x1004, 0x10, 0x771f, other_desc, sizeof other_desc, NULL);
	CHECK(last_add_len == sizeof other_desc && !g_hid_btn_ready, "non-matching HID descriptor passes through");

	/* 2. Wired USB CarPlay info build passes stock Consumer descriptor untouched */
	g_wired = 1;
	AirPlayInfoArrayAddHIDDevice(&arr, 2, "Buttons", 0x1004, 0x10, 0x771f, k_hid_btn_stock, sizeof k_hid_btn_stock, NULL);
	CHECK(last_add_len == 33 && !g_hid_btn_ready, "wired CarPlay Consumer HID descriptor untouched");
	g_wired = 0;

	/* 3. Wireless Consumer descriptor gets 36-byte AC Home (0x0223, bit 4) extension */
	AirPlayInfoArrayAddHIDDevice(&arr, 7, "Buttons", 0x1004, 0x10, 0x771f, k_hid_btn_stock, sizeof k_hid_btn_stock, NULL);
	CHECK(last_add_len == 36 && g_hid_btn_ready == 1 && g_hid_btn_id == 7, "wireless Consumer HID extended to 36 B");
	CHECK(last_add_desc[16] == 0x0a && last_add_desc[17] == 0x23 && last_add_desc[18] == 0x02, "AC Home usage 0x0223 appended");
	CHECK(last_add_desc[26] == 0x05 && last_add_desc[30] == 0x03, "5 button bits + 3 padding bits (1-byte report)");

	/* Set up mock CarPlayAppFrameworkPrivate (+0x1e8 borrow=0, +0x1f0 cur_screen, +0x240 session) */
	unsigned char priv_buf[0x300];
	memset(priv_buf, 0, sizeof priv_buf);
	int dummy_sess = 1;
	g_session = &dummy_sess;
	*(void **)(priv_buf + 0x240) = g_session;
	g_cp_priv = priv_buf;

	/* 4. CarPlay ALREADY on screen (cur=1) + "\n" -> HID AC Home tap ONLY (no RequestUI) */
	*(int32_t *)(priv_buf + 0x1f0) = 1;
	ask_calls = hid_calls = 0;
	write_requi("\n");
	CHECK(poll_requi(1000.0) == 0, "cur=1 empty requi completes immediately");
	CHECK(ask_calls == 0 && hid_calls == 2, "cur=1 empty requi skips RequestUI and sends HID press+release");
	CHECK(hid_ids[0] == 7 && hid_bytes[0] == 0x10 && hid_lens[0] == 1 &&
	      hid_ids[1] == 7 && hid_bytes[1] == 0x00 && hid_lens[1] == 1, "HID tap sends 0x10 then 0x00 on dev 7");

	/* 5. CarPlay ALREADY on screen (cur=1) + "home\n" -> HID AC Home tap ONLY */
	ask_calls = hid_calls = 0;
	write_requi("home\n");
	CHECK(poll_requi(2000.0) == 0 && ask_calls == 0 && hid_calls == 2 && hid_bytes[0] == 0x10 && hid_bytes[1] == 0x00,
	      "cur=1 'home' sends HID AC Home tap");

	/* 6. CarPlay NOT on screen (cur=0) + "\n" -> Untake + RequestUI("") + HID AC Home tap */
	*(int32_t *)(priv_buf + 0x1f0) = 0;
	ask_calls = hid_calls = 0;
	write_requi("\n");
	CHECK(poll_requi(3000.0) == 0, "cur=0 empty requi completes");
	CHECK(ask_calls == 1 && ask_untake == 1 && strcmp(ask_url, "") == 0, "cur=0 brings CarPlay forward via Untake+RequestUI");
	CHECK(hid_calls == 2 && hid_bytes[0] == 0x10 && hid_bytes[1] == 0x00, "cur=0 then sends HID AC Home tap");

	/* 7. "maps:\n" still calls RequestUI("maps:") without HID Home */
	*(int32_t *)(priv_buf + 0x1f0) = 1;
	ask_calls = hid_calls = 0;
	write_requi("maps:\n");
	CHECK(poll_requi(4000.0) == 0 && ask_calls == 1 && strcmp(ask_url, "maps:") == 0 && hid_calls == 0,
	      "maps: uses RequestUI without HID Home");

	return bad;
}
EOF
${CC:-cc} -std=gnu11 -w -I"$TMP" -o "$TMP/t" "$TMP/t.c" -ldl -lpthread
cd "$TMP" && ./t > out || { cat out; echo "cp-home-hid: FAILED"; exit 1; }
cat "$TMP/out"
echo "cp-home-hid: ok"
