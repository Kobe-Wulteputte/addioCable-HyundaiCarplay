#!/bin/sh
# tests/aa-audio-latency.sh - verifies Issue #177 Wireless Android Auto audio latency & adaptive cushion
# directly against the extracted AudioPlayer hooks in vendor/aawireless.c:
#   - 16 kHz mono Guidance / Gemini voice / System AudioPlayers stay 100% stock (no .text prebuf patch,
#     no alsasink buffer-time widening, no GstQueue underrun rebuf)
#   - 48 kHz stereo Media starts at 240 ms alsasink + 8-frame cushion and steps 8->14->20->26->28 ONLY on
#     genuine live mid-stream GstQueue underruns (ignoring initial start, stale_flush, and >2.5 s pauses)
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

# 1. Constants
consts = slice_between(src, "#define AAW_AUDIO_RUN_CONF", "/* ---- Global state")
# 2. AapRebufSlot + helpers + hooks (through aaw_hook_ap_dequeueEncodedFrame)
body = slice_between(src, "static void aaw_read_audio_tuning(", "static int aaw_hook_vp_startPipeline(")
# 3. install_aap_audio_patches
patch_fn = slice_between(src, "static void install_aap_audio_patches(", "static void install_lhu_got_hooks(")

out = consts + "\n" + body + "\n" + patch_fn + "\n"
# Redirect config paths to temp dir
out = out.replace('CPAAC_RUNDIR "/aa.audio"', '"./aa.audio"')
out = out.replace('"/rw_data/om/iap2/aa_audio.conf"', '"./aa_audio.conf"')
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
typedef unsigned long (*GSignalConnectDataFn)(void *, const char *, void *, void *, void *, int);

static void *g_fake_vtable[4] = { 0, 0, (void *)0x1111, (void *)0x2222 };
static void **aaw_vtv_audio_player(void) { return g_fake_vtable; }

static int g_gset_calls = 0;
static int64_t g_last_alsabuf_us = -1;
static uint64_t g_last_appsrc_max = 0;
static unsigned int g_last_queue_max = 0;
static void *g_fake_appsrc = (void *)0x1001;
static void *g_fake_alsasink = (void *)0x1002;
static void *g_fake_queue = (void *)0x1003;
static void *g_fake_pipe = (void *)0x1004;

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
static GSignalConnectDataFn aaw_get_g_signal_connect_data(void) { return fake_g_signal_connect_data; }
static void aap_track_audio_pipe(void *pipe) { (void)pipe; }

static int fake_real_start_pipe(void *self) { (void)self; return 0; }
static int g_deq_real_calls = 0;
static uint8_t fake_real_deq_enc(void *self, void *out_vec) { (void)self; (void)out_vec; g_deq_real_calls++; return 1; }

static ApStartPipeFn g_real_ap_start_pipe = fake_real_start_pipe;
static ApDeqEncFn g_real_ap_deq_enc = fake_real_deq_enc;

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

	/* Genuine live underruns (< 2500 ms) step 8 -> 14 -> 20 -> 26 -> 28 -> 28 */
	int expected_hold[] = { 8, 14, 20, 26, 28, 28 };
	int expected_next[] = { 14, 20, 26, 28, 28, 28 };
	for (int k = 0; k < 6; k++) {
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

	puts("PASS: aa-audio-latency (16kHz voice stock, 48kHz adaptive 8->14->20->26->28, stale/pause/override)");
	return 0;
}
EOF

"$CC" -Wall -Wextra -Werror -O2 -I"$TMP" "$TMP/t.c" -lpthread -o "$TMP/t"
( cd "$TMP" && ./t )
