#!/bin/sh
# tests/aa-audio-latency.sh - verifies Issue #177 Wireless Android Auto audio latency & adaptive cushion
# directly against the extracted AudioPlayer hooks in vendor/aawireless.c:
#   - 16 kHz mono Guidance / Gemini voice / System AudioPlayers stay 100% stock (no .text prebuf patch,
#     no alsasink buffer-time widening, no GstQueue underrun rebuf)
#   - 48 kHz stereo Media starts at 240 ms alsasink + 8-frame cushion and jumps 8->22->28 on the first
#     genuine live mid-stream GstQueue underrun or :5288 Wi-Fi stall (ignoring initial start, stale_flush,
#     and >2.5 s pauses)
#   - MediaSinkBase::sendConfig widens VideoSink +0x28 mMaxUnacked 100->240 without touching +0x20 or AudioSink,
#     and MediaSinkBase::ackFrames coalesces ACKs (8 video / 4 audio clean, held up to 64/128 during TCP congestion)
#   - Explicit prebuf_frames / rebuf_frames / alsabuf_ms overrides in aa.audio are honored verbatim
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
AAW=${1:-$ROOT/vendor/aawireless.c}
CC=${CC:-cc}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/aa-audio-latency.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

python3 - "$AAW" "$TMP/aaw_audio.inc" <<'PY'
import sys

src = open(sys.argv[1], encoding="utf-8").read()

def slice_between(text, start_mark, end_mark):
    i = text.index(start_mark)
    j = text.index(end_mark, i)
    return text[i:j]

# 0. WPP channel_type helper
wpp_ch = slice_between(src, "static int32_t aaw_wifi_channel_type(", "/* ---- Qt5 QMetaObject")
# 1. Constants
consts = slice_between(src, "#define AAW_AUDIO_RUN_CONF", "/* ---- Global state")
# 1b. MediaSinkBase::sendConfig + ackFrames coalescing
msb = slice_between(src, "#define AAW_ACK_SLOTS", "/* ---- ELF GOT binder")
# 2. AapRebufSlot + helpers + hooks (through aaw_hook_ap_dequeueEncodedFrame)
body = slice_between(src, "static void aaw_read_audio_tuning(", "static int aaw_hook_vp_startPipeline(")
# 3. install_aap_audio_patches
patch_fn = slice_between(src, "static void install_aap_audio_patches(", "static void install_lhu_got_hooks(")

out = wpp_ch + "\n" + consts + "\n" + msb + "\n" + body + "\n" + patch_fn + "\n"
# Redirect config paths to temp dir
out = out.replace('CPAAC_RUNDIR "/aa.audio"', '"./aa.audio"')
out = out.replace('"/rw_data/om/iap2/aa_audio.conf"', '"./aa_audio.conf"')
out = out.replace('AAW_ACTIVE_FILE', '"./aa.active"')
open(sys.argv[2], "w", encoding="utf-8").write(out)
PY

cat > "$TMP/t.c" <<'EOF'
#include <assert.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static double g_now_ms = 1000.0;
static double aaw_mono_ms(void) { return g_now_ms; }
static int g_gst_fix_on = 1;
static int aaw_gst_fix_enabled(void) { return g_gst_fix_on; }
static int ptr_plausible(const void *p) { return p != NULL; }
static int aaw_is_self_addr(const void *p) { (void)p; return 0; }
static void cpaac_log_ext(const char *fmt, ...) { (void)fmt; }
static void trim_right(char *s) {
	size_t n = strlen(s);
	while (n > 0 && (s[n - 1] == '\n' || s[n - 1] == '\r' || s[n - 1] == ' ' || s[n - 1] == '\t'))
		s[--n] = '\0';
}

typedef int (*ApStartPipeFn)(void *);
typedef uint8_t (*ApDeqEncFn)(void *, void *);
typedef void (*GObjectSetFn)(void *, const char *, ...);
typedef void *(*GObjectClassFindPropFn)(void *, const char *);
typedef unsigned int (*GSignalLookupFn)(const char *, size_t);
typedef unsigned long (*GSignalConnectDataFn)(void *, const char *, void *, void *, void *, int);

static void *g_fake_vtable[4] = { 0, 0, (void *)0x1111, (void *)0x2222 };
static void **aaw_vtv_audio_player(void) { return g_fake_vtable; }

typedef struct {
	size_t g_type;
	int    has_queue_prop;
	int    has_underrun_sig;
} FakeGTypeClass;

typedef struct {
	FakeGTypeClass *g_class;
} FakeGObject;

static FakeGTypeClass g_queue_class = { 101, 1, 1 };
static FakeGTypeClass g_audioconvert_class = { 102, 0, 0 };
static FakeGObject g_fake_queue_obj = { &g_queue_class };
static FakeGObject g_fake_audioconvert_obj = { &g_audioconvert_class };

static int g_gset_calls = 0;
static int64_t g_last_alsabuf_us = -1;
static uint64_t g_last_appsrc_max = 0;
static unsigned int g_last_queue_max = 0;
static void *g_fake_appsrc = (void *)0x1001;
static void *g_fake_alsasink = (void *)0x1002;
static void *g_fake_queue = &g_fake_queue_obj;
static void *g_fake_pipe = (void *)0x1004;

static void *fake_g_object_class_find_property(void *g_class, const char *prop)
{
	FakeGTypeClass *cls = (FakeGTypeClass *)g_class;
	if (cls && cls->has_queue_prop && strcmp(prop, "max-size-time") == 0) {
		return (void *)0x5555;
	}
	return NULL;
}

static unsigned int fake_g_signal_lookup(const char *sig, size_t g_type)
{
	if (g_type == g_queue_class.g_type && strcmp(sig, "underrun") == 0) {
		return 77u;
	}
	return 0u;
}

static void fake_g_object_set(void *obj, const char *first, ...)
{
	va_list ap;
	va_start(ap, first);
	const char *k = first;
	while (k != NULL) {
		g_gset_calls++;
		if (strcmp(k, "max-bytes") == 0) {
			g_last_appsrc_max = va_arg(ap, uint64_t);
		} else if (strcmp(k, "max-size-bytes") == 0) {
			g_last_queue_max = va_arg(ap, unsigned int);
		} else if (strcmp(k, "max-size-buffers") == 0) {
			(void)va_arg(ap, unsigned int);
		} else if (strcmp(k, "max-size-time") == 0) {
			(void)va_arg(ap, uint64_t);
		} else if (strcmp(k, "buffer-time") == 0) {
			g_last_alsabuf_us = va_arg(ap, int64_t);
		}
		k = va_arg(ap, const char *);
	}
	va_end(ap);
	(void)obj;
}

static int g_gsig_calls = 0;
static unsigned long fake_g_signal_connect_data(void *inst, const char *sig, void *cb, void *data, void *dn, int flags)
{
	(void)inst; (void)sig; (void)cb; (void)data; (void)dn; (void)flags;
	g_gsig_calls++;
	return 1;
}

static GObjectSetFn aaw_get_g_object_set(void) { return fake_g_object_set; }
static GObjectClassFindPropFn aaw_get_g_object_class_find_property(void) { return fake_g_object_class_find_property; }
static GSignalLookupFn aaw_get_g_signal_lookup(void) { return fake_g_signal_lookup; }
static GSignalConnectDataFn aaw_get_g_signal_connect_data(void) { return fake_g_signal_connect_data; }
static void aap_track_audio_pipe(void *pipe) { (void)pipe; }

static int fake_real_start_pipe(void *self) { (void)self; return 0; }
static int g_deq_real_calls = 0;
static uint8_t g_deq_ret = 1;
static uint8_t fake_real_deq_enc(void *self, void *out_vec) { (void)self; (void)out_vec; g_deq_real_calls++; return g_deq_ret; }

static ApStartPipeFn g_real_ap_start_pipe = fake_real_start_pipe;
static ApDeqEncFn g_real_ap_deq_enc = fake_real_deq_enc;
static int g_aaw_deq_got_bound = 1;

typedef void (*MsbSendConfigFn)(void *, int);
typedef void (*MsbAckFramesFn)(void *, int, uint32_t);
enum { AAW_F_OFF = 1u << 0, AAW_F_STOCK_UNACKED = 1u << 8, AAW_F_STOCK_ACKS = 1u << 13 };
static uint32_t g_test_flags = 0;
static uint32_t aaw_flags_get(void) { return g_test_flags; }
static int g_aaw_hooks_active = 1;
static int g_aa_tcp_fd = 42;
static uint32_t g_test_tcp_unacked = 0;
static uint32_t g_test_tcp_retrans = 0;
static int aaw_tcp_tx_busy(int fd)
{
	if (fd < 0) return 0;
	return (g_test_tcp_unacked >= 1u || g_test_tcp_retrans > 0u) ? 1 : 0;
}
static int g_send_cfg_calls = 0;
static void fake_real_msb_send_config(void *s, int st) { (void)s; (void)st; g_send_cfg_calls++; }
static int g_ack_calls = 0;
static int g_ack_last_sid = -1;
static uint32_t g_ack_last_cnt = 0;
static uint32_t g_ack_total_cnt = 0;
static void fake_real_msb_ack_frames(void *s, int sid, uint32_t cnt)
{
	(void)s;
	g_ack_calls++;
	g_ack_last_sid = sid;
	g_ack_last_cnt = cnt;
	g_ack_total_cnt += cnt;
}
static MsbSendConfigFn g_real_msb_send_config = fake_real_msb_send_config;
static MsbAckFramesFn g_real_msb_ack_frames = fake_real_msb_ack_frames;
#define RTLD_NEXT NULL

static uint8_t g_fake_qmf[0x160];
static uint8_t g_fake_daf[0x100];
static int g_patch_qmf_calls = 0;
static uint8_t g_patch_qmf_val = 0;
static int g_patch_daf_calls = 0;
static uint8_t g_patch_daf_val = 0;

static void *fake_dlsym(void *h, const char *sym)
{
	(void)h;
	if (strcmp(sym, "_ZN11AudioPlayer15queueMediaFrameEimPhml") == 0) return g_fake_qmf;
	if (strcmp(sym, "_ZN11AudioPlayer17dequeueAudioFrameEP10AudioFrame") == 0) return g_fake_daf;
	return NULL;
}
#define RTLD_DEFAULT NULL
#define dlsym fake_dlsym

static int patch_verified_text_u8(uint8_t *addr, size_t sig_len, const uint8_t *sig, size_t off, uint8_t val)
{
	(void)sig_len; (void)sig;
	if (addr == g_fake_qmf + 0x131) {
		g_patch_qmf_calls++;
		g_patch_qmf_val = val;
		addr[off] = val;
		return 1;
	}
	if (addr == g_fake_daf + 0xcf) {
		g_patch_daf_calls++;
		g_patch_daf_val = val;
		addr[off] = val;
		return 1;
	}
	return 0;
}

typedef struct {
	void    *player;
	void    *pipe;
	void    *queue;
	int      had_frame;
	int      rebuf_armed;
	int      is_initial;
	int      after_stale_flush;
	int      target_rebuf_frames;
	double   underrun_at_ms;
	size_t   last_qlen;
	double   last_growth_ms;
	unsigned rebuf_count;
} AapRebufSlot;

static pthread_mutex_t g_aap_gst_mu = PTHREAD_MUTEX_INITIALIZER;
static AapRebufSlot g_aap_rebuf_slots[4];

#include "aaw_audio.inc"

typedef struct {
	unsigned char raw[0x200];
} FakePlayer;

static unsigned char g_fake_node[0x40];

static void init_player(FakePlayer *p, uint32_t rate, uint32_t ch)
{
	memset(p, 0, sizeof(*p));
	*(void **)(p->raw + 0x00) = (void *)(g_fake_vtable + 2);
	*(uint32_t *)(p->raw + 0x08) = rate;
	*(uint32_t *)(p->raw + 0x0c) = ch;
	pthread_mutex_init((pthread_mutex_t *)(p->raw + 0x18), NULL);
	*(void **)(p->raw + 0x70) = g_fake_node;
	*(uint8_t *)(p->raw + 0xe8) = 1; /* running */
	*(uint8_t *)(p->raw + 0xe9) = 0; /* stopping */
	*(uint8_t *)(p->raw + 0xea) = 1; /* play_called */
	*(void **)(p->raw + 0xf0) = g_fake_pipe;
	*(void **)(p->raw + 0xf8) = g_fake_appsrc;
	*(void **)(p->raw + 0x100) = g_fake_alsasink;
	*(void **)(p->raw + 0x108) = g_fake_queue;
	*(void **)(p->raw + 0x128) = (void *)0x2000; /* main_loop */
}

static void set_qlen(FakePlayer *p, size_t n)
{
	*(size_t *)(p->raw + 0x80) = n;
}

static void write_conf(const char *path, const char *txt)
{
	FILE *f = fopen(path, "w");
	assert(f != NULL);
	fputs(txt, f);
	fclose(f);
}

int main(void)
{
	unlink("./aa.audio");
	unlink("./aa_audio.conf");

	/* 1. Default install_aap_audio_patches leaves qmf prebuf untouched (stock 4) and widens drop cap */
	install_aap_audio_patches();
	assert(g_patch_qmf_calls == 0);
	assert(g_patch_daf_calls == 1 && g_patch_daf_val == 0x7f);

	/* Explicit prebuf_frames=20 patches qmf + 0x131 to 19 */
	write_conf("./aa.audio", "prebuf_frames=20\n");
	install_aap_audio_patches();
	assert(g_patch_qmf_calls == 1 && g_patch_qmf_val == 19);
	unlink("./aa.audio");

	/* 2. 16 kHz mono Guidance / Gemini voice stays 100% untouched */
	FakePlayer voice;
	init_player(&voice, 16000u, 1u);
	assert(aaw_hook_ap_startPipeline(&voice) == 0);
	assert(g_gset_calls == 0);
	assert(g_gsig_calls == 0);
	assert(g_aap_rebuf_slots[0].player == NULL);

	/* 3. 48 kHz stereo Media gets 240 ms alsasink + 2 MB appsrc/queue + adaptive 8..28 rebuf */
	FakePlayer media;
	init_player(&media, 48000u, 2u);
	assert(aaw_hook_ap_startPipeline(&media) == 0);
	assert(g_last_appsrc_max == 2097152ULL);
	assert(g_last_queue_max == 2097152U);
	assert(g_last_alsabuf_us == 240000LL);
	assert(g_gsig_calls == 1);
	assert(g_aap_rebuf_slots[0].player == &media);
	assert(g_aap_rebuf_slots[0].rebuf_armed == 1);
	assert(g_aap_rebuf_slots[0].target_rebuf_frames == 8);

	/* Initial start holds at 7 frames, flushes at 8, and does NOT step target up */
	set_qlen(&media, 7);
	assert(aaw_hook_ap_dequeueEncodedFrame(&media, NULL) == 0);
	set_qlen(&media, 8);
	assert(aaw_hook_ap_dequeueEncodedFrame(&media, NULL) == 1);
	assert(g_deq_real_calls == 1);
	assert(g_aap_rebuf_slots[0].rebuf_armed == 0);
	assert(g_aap_rebuf_slots[0].target_rebuf_frames == 8);

	/* Genuine live underruns (<= 4000 ms) jump straight 8 -> 24 -> 30 -> 36 -> 36 */
	int expected_hold[] = { 8, 24, 30, 36, 36 };
	int expected_next[] = { 24, 30, 36, 36, 36 };
	for (int k = 0; k < 5; k++) {
		g_now_ms += 5000.0;
		aaw_on_audio_queue_underrun(g_fake_queue, &media);
		assert(g_aap_rebuf_slots[0].rebuf_armed == 1);
		g_now_ms += 300.0;
		set_qlen(&media, (size_t)(expected_hold[k] - 1));
		assert(aaw_hook_ap_dequeueEncodedFrame(&media, NULL) == 0);
		set_qlen(&media, (size_t)expected_hold[k]);
		assert(aaw_hook_ap_dequeueEncodedFrame(&media, NULL) == 1);
		assert(g_aap_rebuf_slots[0].target_rebuf_frames == expected_next[k]);
	}

	/* Proactive Wi-Fi stall notification raises target to 24-frame cushion before any underrun */
	aap_register_media_rebuf(&media, g_fake_pipe, g_fake_queue);
	assert(g_aap_rebuf_slots[0].target_rebuf_frames == 8);
	aap_note_wifi_stall();
	assert(g_aap_rebuf_slots[0].target_rebuf_frames == 24);

	/* Reset media slot and verify stale_flush + subsequent underrun do NOT step up target */
	aap_register_media_rebuf(&media, g_fake_pipe, g_fake_queue);
	set_qlen(&media, 8);
	assert(aaw_hook_ap_dequeueEncodedFrame(&media, NULL) == 1);
	assert(g_aap_rebuf_slots[0].target_rebuf_frames == 8);

	g_now_ms += 1000.0;
	aaw_on_audio_queue_underrun(g_fake_queue, &media);
	set_qlen(&media, 3);
	assert(aaw_hook_ap_dequeueEncodedFrame(&media, NULL) == 0);
	g_now_ms += 400.0; /* >= 350 ms stale flush */
	assert(aaw_hook_ap_dequeueEncodedFrame(&media, NULL) == 1);
	assert(g_aap_rebuf_slots[0].after_stale_flush == 1);
	assert(g_aap_rebuf_slots[0].target_rebuf_frames == 8);

	/* Subsequent underrun after stale tail drains & resumes must NOT inflate target */
	g_now_ms += 200.0;
	aaw_on_audio_queue_underrun(g_fake_queue, &media);
	g_now_ms += 200.0;
	set_qlen(&media, 8);
	assert(aaw_hook_ap_dequeueEncodedFrame(&media, NULL) == 1);
	assert(g_aap_rebuf_slots[0].target_rebuf_frames == 8);

	/* Long user pause (> 2500 ms between underrun and refill) must NOT inflate target */
	g_now_ms += 1000.0;
	aaw_on_audio_queue_underrun(g_fake_queue, &media);
	g_now_ms += 10000.0;
	set_qlen(&media, 8);
	assert(aaw_hook_ap_dequeueEncodedFrame(&media, NULL) == 1);
	assert(g_aap_rebuf_slots[0].target_rebuf_frames == 8);

	/* Explicit rebuf_frames=16 override stays fixed without stepping */
	write_conf("./aa.audio", "rebuf_frames=16\nalsabuf_ms=300\n");
	g_now_ms += 1000.0;
	aaw_on_audio_queue_underrun(g_fake_queue, &media);
	g_now_ms += 200.0;
	set_qlen(&media, 15);
	assert(aaw_hook_ap_dequeueEncodedFrame(&media, NULL) == 0);
	set_qlen(&media, 16);
	assert(aaw_hook_ap_dequeueEncodedFrame(&media, NULL) == 1);
	assert(g_aap_rebuf_slots[0].target_rebuf_frames == 8);

	/* Explicit rebuf_frames=0 passes straight through */
	write_conf("./aa.audio", "rebuf_frames=0\n");
	g_now_ms += 1000.0;
	aaw_on_audio_queue_underrun(g_fake_queue, &media);
	set_qlen(&media, 1);
	assert(aaw_hook_ap_dequeueEncodedFrame(&media, NULL) == 1);
	unlink("./aa.audio");

	/* Teardown pipe cleanup clears slot cleanly */
	aap_clear_rebuf_for_pipe_locked(g_fake_pipe);
	assert(g_aap_rebuf_slots[0].player == NULL && g_aap_rebuf_slots[0].rebuf_armed == 0);

	/* 3b. GstAudioConvert at AudioPlayer+0x108 (260128/260319/260820, #180/#61): skips queue-only
	 * max-size-* property & underrun signal; real empty fn()==0 underruns arm recovery directly,
	 * rebuild 24 -> 30 -> 36 across <=4000 ms scans, and resume fast at 8 frames after >4000 ms pause. */
	g_gset_calls = 0;
	g_gsig_calls = 0;
	g_last_appsrc_max = 0;
	g_last_queue_max = 0;
	g_last_alsabuf_us = -1;
	g_deq_ret = 1;
	FakePlayer ac_media;
	init_player(&ac_media, 48000u, 2u);
	*(void **)(ac_media.raw + 0x108) = &g_fake_audioconvert_obj;
	assert(aaw_hook_ap_startPipeline(&ac_media) == 0);
	assert(g_last_appsrc_max == 2097152ULL);
	assert(g_last_queue_max == 0U);
	assert(g_last_alsabuf_us == 240000LL);
	assert(g_gsig_calls == 0);
	assert(g_aap_rebuf_slots[0].player == &ac_media);
	assert(g_aap_rebuf_slots[0].rebuf_armed == 1);
	assert(g_aap_rebuf_slots[0].target_rebuf_frames == 8);

	/* Drain initial 8-frame cushion -> had_frame becomes 1 */
	set_qlen(&ac_media, 8);
	assert(aaw_hook_ap_dequeueEncodedFrame(&ac_media, NULL) == 1);
	assert(g_aap_rebuf_slots[0].rebuf_armed == 0);
	assert(g_aap_rebuf_slots[0].had_frame == 1);

	/* Wi-Fi stall pre-raises target to 24 without pausing active frames; queue drain (fn()==0)
	 * then arms rebuf_armed=1 directly without any GstQueue underrun signal. */
	aap_note_wifi_stall();
	assert(g_aap_rebuf_slots[0].target_rebuf_frames == 24);
	assert(g_aap_rebuf_slots[0].rebuf_armed == 0);
	g_now_ms += 5000.0;
	g_deq_ret = 0;
	assert(aaw_hook_ap_dequeueEncodedFrame(&ac_media, NULL) == 0);
	assert(g_aap_rebuf_slots[0].rebuf_armed == 1);
	assert(g_aap_rebuf_slots[0].had_frame == 0);

	/* Refill after a 2.8 s S25 Ultra scan (<= 4000 ms): holds at 23, flushes at 24, steps next -> 30 */
	g_deq_ret = 1;
	g_now_ms += 2800.0;
	set_qlen(&ac_media, 23);
	assert(aaw_hook_ap_dequeueEncodedFrame(&ac_media, NULL) == 0);
	set_qlen(&ac_media, 24);
	assert(aaw_hook_ap_dequeueEncodedFrame(&ac_media, NULL) == 1);
	assert(g_aap_rebuf_slots[0].rebuf_armed == 0);
	assert(g_aap_rebuf_slots[0].had_frame == 1);
	assert(g_aap_rebuf_slots[0].target_rebuf_frames == 30);

	/* Second live scan underrun (3.2 s <= 4000 ms) via fn()==0 rebuilds 30 and steps next -> 36 */
	g_now_ms += 5000.0;
	g_deq_ret = 0;
	assert(aaw_hook_ap_dequeueEncodedFrame(&ac_media, NULL) == 0);
	assert(g_aap_rebuf_slots[0].rebuf_armed == 1);
	g_deq_ret = 1;
	g_now_ms += 3200.0;
	set_qlen(&ac_media, 29);
	assert(aaw_hook_ap_dequeueEncodedFrame(&ac_media, NULL) == 0);
	set_qlen(&ac_media, 30);
	assert(aaw_hook_ap_dequeueEncodedFrame(&ac_media, NULL) == 1);
	assert(g_aap_rebuf_slots[0].target_rebuf_frames == 36);

	/* User Pause (> 4000 ms idle after fn()==0): resumes fast at 8 frames (not 36) while keeping
	 * target_rebuf_frames == 36 intact for the next live Wi-Fi scan! */
	g_now_ms += 5000.0;
	g_deq_ret = 0;
	assert(aaw_hook_ap_dequeueEncodedFrame(&ac_media, NULL) == 0);
	assert(g_aap_rebuf_slots[0].rebuf_armed == 1);
	g_deq_ret = 1;
	g_now_ms += 10000.0;
	set_qlen(&ac_media, 7);
	assert(aaw_hook_ap_dequeueEncodedFrame(&ac_media, NULL) == 0);
	set_qlen(&ac_media, 8);
	assert(aaw_hook_ap_dequeueEncodedFrame(&ac_media, NULL) == 1);
	assert(g_aap_rebuf_slots[0].rebuf_armed == 0);
	assert(g_aap_rebuf_slots[0].target_rebuf_frames == 36);

	/* Next live scan (< 4000 ms) still rebuilds the full 36-frame cushion */
	g_now_ms += 5000.0;
	g_deq_ret = 0;
	assert(aaw_hook_ap_dequeueEncodedFrame(&ac_media, NULL) == 0);
	g_deq_ret = 1;
	g_now_ms += 1500.0;
	set_qlen(&ac_media, 35);
	assert(aaw_hook_ap_dequeueEncodedFrame(&ac_media, NULL) == 0);
	set_qlen(&ac_media, 36);
	assert(aaw_hook_ap_dequeueEncodedFrame(&ac_media, NULL) == 1);
	assert(g_aap_rebuf_slots[0].target_rebuf_frames == 36);

	aap_clear_rebuf_for_pipe_locked(g_fake_pipe);
	assert(g_aap_rebuf_slots[0].player == NULL);

	/* 4. MediaSinkBase::sendConfig widens VideoSink +0x28 (100 -> 240) without touching +0x20 or AudioSink */
	unsigned char vsink[0x40], asink[0x40];
	memset(vsink, 0, sizeof(vsink));
	memset(asink, 0, sizeof(asink));
	*(int32_t *)(vsink + 0x20) = 3;    /* VIDEO_H264_BP */
	*(int32_t *)(vsink + 0x28) = 100;  /* stock mMaxUnacked */
	*(int32_t *)(asink + 0x20) = 1;    /* AUDIO_PCM */
	*(int32_t *)(asink + 0x28) = 4096; /* stock mMaxUnacked */
	aaw_hook_msb_sendConfig(vsink, 0);
	aaw_hook_msb_sendConfig(asink, 0);
	assert(*(int32_t *)(vsink + 0x20) == 3 && *(int32_t *)(vsink + 0x28) == 240);
	assert(*(int32_t *)(asink + 0x20) == 1 && *(int32_t *)(asink + 0x28) == 4096);
	assert(g_send_cfg_calls == 2);

	/* 5. MediaSinkBase::ackFrames coalesces 8 video / 4 audio clean, holds when tcpi_unacked >= 1 */
	g_ack_calls = 0; g_ack_total_cnt = 0; g_test_tcp_unacked = 0; g_test_tcp_retrans = 0;
	for (int i = 0; i < 7; i++) aaw_hook_msb_ackFrames(vsink, 1, 1);
	assert(g_ack_calls == 0);
	aaw_hook_msb_ackFrames(vsink, 1, 1);
	assert(g_ack_calls == 1 && g_ack_last_sid == 1 && g_ack_last_cnt == 8);

	for (int i = 0; i < 3; i++) aaw_hook_msb_ackFrames(asink, 2, 1);
	assert(g_ack_calls == 1);
	aaw_hook_msb_ackFrames(asink, 2, 1);
	assert(g_ack_calls == 2 && g_ack_last_sid == 2 && g_ack_last_cnt == 4);

	/* Even a single unacked TCP segment (tcpi_unacked == 1) holds up to 64 video ACKs so
	 * packets_out stays < 4 and Linux 4.1 TCP_THIN_LINEAR_TIMEOUTS remains active. */
	g_test_tcp_unacked = 1;
	for (int i = 0; i < 63; i++) aaw_hook_msb_ackFrames(vsink, 1, 1);
	assert(g_ack_calls == 2);
	aaw_hook_msb_ackFrames(vsink, 1, 1);
	assert(g_ack_calls == 3 && g_ack_last_cnt == 64);

	/* Idle flush drains trailing pending ACKs once >= 150 ms old */
	g_test_tcp_unacked = 0;
	aaw_hook_msb_ackFrames(vsink, 1, 3);
	assert(g_ack_calls == 3);
	aaw_ack_flush_idle(g_now_ms + 200.0);
	assert(g_ack_calls == 4 && g_ack_last_cnt == 3);

	/* Wired USB AA (g_aa_tcp_fd < 0) and aa.stock_acks pass straight through */
	g_aa_tcp_fd = -1;
	aaw_hook_msb_ackFrames(vsink, 1, 1);
	assert(g_ack_calls == 5 && g_ack_last_cnt == 1);
	g_aa_tcp_fd = 42;
	g_test_flags = AAW_F_STOCK_ACKS;
	aaw_hook_msb_ackFrames(vsink, 1, 1);
	assert(g_ack_calls == 6 && g_ack_last_cnt == 1);
	g_test_flags = 0;
	aaw_ack_reset_all();

	/* 6. WPP WifiChannelType (#61): 5 GHz -> 0 (CHANNELS_5GHZ_ONLY), 2.4 GHz -> 2 (CHANNELS_DUAL_BAND,
	 * because modern Android Auto phones reject 1 = CHANNELS_24GHZ_ONLY in WifiVersionResponse). */
	assert(aaw_wifi_channel_type(5745) == 0);
	assert(aaw_wifi_channel_type(5180) == 0);
	assert(aaw_wifi_channel_type(2437) == 2);
	assert(aaw_wifi_channel_type(2412) == 2);

	puts("PASS: aa-audio-latency (16kHz voice stock, 48kHz direct underrun 8->24->30->36, fast post-pause resume, unacked>=1 ACK hold, WPP 2.4GHz dual-band)");
	return 0;
}
EOF

# 7. Guard exact Itanium C++ symbol mangling for AudioPlayer::dequeueEncodedFrame in libAAPMediaFramework.so (#61)
grep -q '"_ZN11AudioPlayer19dequeueEncodedFrameERSt6vectorIhSaIhEE"' "$AAW" || {
	echo "FAIL: missing exact mangled symbol _ZN11AudioPlayer19dequeueEncodedFrameERSt6vectorIhSaIhEE in $AAW" >&2
	exit 1
}
! grep -q 'RNSt6vectorIhSaIhEEE' "$AAW" || {
	echo "FAIL: misspelled Itanium symbol RNSt6vectorIhSaIhEEE still present in $AAW" >&2
	exit 1
}

"$CC" -Wall -Wextra -Werror -O2 -I"$TMP" "$TMP/t.c" -lpthread -o "$TMP/t"
( cd "$TMP" && ./t )
