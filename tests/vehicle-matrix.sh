#!/bin/sh
# tests/vehicle-matrix.sh - 13-vehicle Gen5W_L regression matrix + 0x8006 PNG strip +
# CAndroidAutoMain::deinit() profile-switch UAF/audio cleanup + wired ncm0 passthrough.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SRC=${1:-$ROOT/templates/iap2_bridge.sh.in}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# ---- Part A: 13-vehicle shell matrix (BusyBox 1.23.2 safe: zero awk -v) ----
OM=$TMP/om; R=$TMP/run; USB_WIFI=$TMP/none
DEFAULT_SSID=Hyundai-CarPlay; SSID=Hyundai-CarPlay
VBT_CONF=$TMP/VBTConfig.json; WLAN_ADDR_FILE=$TMP/wlan0_address
mkdir -p "$OM/iap2" "$R"
echo 02:00:00:44:55:66 > "$WLAN_ADDR_FILE"

for fn in vbt_name vbt_custom_name vbt_model_ssid refresh_vbt_name cpie_plain mac_hex carplay_ie_meta \
          eu_unit_detected no_vht_wanted ht40_only_wanted ampdu_lowlat_wanted ampdu_txaggr_off_wanted; do
	AWK_FN="$fn" awk '
		index($0, ENVIRON["AWK_FN"] "(){") == 1 { on = 1 }
		on { print }
		on && /}[[:space:]]*$/ && (/^}/ || index($0, ENVIRON["AWK_FN"] "(){") == 1) { exit }
	' "$SRC"
done > "$TMP/fns.sh"
usb_mounts() { :; }
. "$TMP/fns.sh"

# Check all 13 canonical profiles from vehicles.md:
#   <id>|<vbt_default_name>|<eu:1|0>|<want_ssid>|<want_mfg>|<want_model>|<want_eu_20mhz>
n_veh=0
while IFS='|' read -r vid vname is_eu w_ssid w_mfg w_model w_eu20; do
	[ -n "$vid" ] || continue
	printf '{"Default Device Name": "%s", "Device Name": "", "Model Code": "SWN05LGH", "Device Address": "02:00:00:11:22:33"}\n' "$vname" > "$VBT_CONF"
	IAP2_EU_RADIO=$TMP/no_eur; IAP2_EU_BT=$TMP/no_bt; IAP2_ETC_VER=$TMP/ver.txt
	if [ "$is_eu" = "1" ]; then
		printf '5W.EUR.S5W_L.001.001.260820\n' > "$IAP2_ETC_VER"
	else
		printf '5W.AUS.S5W_L.001.001.260820\n' > "$IAP2_ETC_VER"
	fi
	rm -f "$OM/iap2/no_vht" "$OM/iap2/ht40" "$OM/iap2/vht80" "$OM/iap2/ampdu_lowlat" "$OM/iap2/ampdu_stock" "$OM/iap2/ampdu_txaggr_on"
	got_ssid=$(vbt_model_ssid "$vname")
	[ "$got_ssid" = "$w_ssid" ] || fail "$vid: vbt_model_ssid('$vname')='$got_ssid', want '$w_ssid'"
	SSID=$got_ssid
	carplay_ie_meta
	[ "$_cp_mfg" = "$w_mfg" ] || fail "$vid: mfg='$_cp_mfg', want '$w_mfg'"
	[ "$_cp_model" = "$w_model" ] || fail "$vid: model='$_cp_model', want '$w_model'"
	if [ "$w_eu20" = "1" ]; then
		no_vht_wanted && ! ht40_only_wanted || fail "$vid: EU automatic default must be 20 MHz no_vht"
	else
		! no_vht_wanted && ! ht40_only_wanted || fail "$vid: non-EU automatic default must be 80 MHz VHT80"
	fi
	ampdu_lowlat_wanted || fail "$vid: ampdu_lowlat must be enabled by default"
	ampdu_txaggr_off_wanted || fail "$vid: car-to-phone bundling must be off by default (#34)"
	n_veh=$((n_veh + 1))
done <<'EOF'
1-IONIQ6|IONIQ 6|1|IONIQ6-CarPlay|Hyundai|IONIQ 6|1
2-IONIQ5|IONIQ 5|1|IONIQ5-CarPlay|Hyundai|IONIQ 5|1
3-EV6-WiFi|EV6|1|EV6-CarPlay|Kia|EV6|1
4-EV6-NoWiFi|EV6|1|EV6-CarPlay|Kia|EV6|1
5-Inster|Inster|1|Inster-CarPlay|Hyundai|Inster|1
6-Kona-OS|Kona|1|Kona-CarPlay|Hyundai|Kona|1
7-Tucson-NX4|Tucson|0|Tucson-CarPlay|Hyundai|Tucson|0
8-Elantra-CN7|Elantra|0|Elantra-CarPlay|Hyundai|Elantra|0
9-Sportage-NQ5|Sportage|1|Sportage-CarPlay|Kia|Sportage|1
10-Genesis-GV60|Genesis GV60|1|Genesis-CarPlay|Genesis|Genesis GV60|1
11-i30N-PDeN|i30 N|1|i30-CarPlay|Hyundai|i30 N|1
12-i30-PDePE2|i30|1|i30-CarPlay|Hyundai|i30|1
13-IONIQ-AE_PHEV|Ioniq|1|IONIQ-CarPlay|Hyundai|Ioniq|1
EOF
[ "$n_veh" = 13 ] || fail "expected 13 vehicles, ran $n_veh"

# Verify ampdu_lowlat opt-in works and ampdu_stock overrides it
: > "$OM/iap2/ampdu_lowlat"
ampdu_lowlat_wanted || fail "opt-in ampdu_lowlat flag did not enable lowlat"
: > "$OM/iap2/ampdu_stock"
! ampdu_lowlat_wanted || fail "ampdu_stock must override ampdu_lowlat"
! ampdu_txaggr_off_wanted || fail "ampdu_stock must bring car-to-phone bundling back"
rm -f "$OM/iap2/ampdu_stock"; : > "$OM/iap2/ampdu_txaggr_on"
! ampdu_txaggr_off_wanted || fail "ampdu_txaggr_on must bring car-to-phone bundling back"
rm -f "$OM/iap2/ampdu_txaggr_on"

# Verify width flag precedence: vht80 > ht40 > no_vht
: > "$OM/iap2/no_vht"; : > "$OM/iap2/ht40"
! no_vht_wanted && ht40_only_wanted || fail "ht40 must take precedence over stale no_vht"
: > "$OM/iap2/vht80"
! no_vht_wanted && ! ht40_only_wanted || fail "vht80 must take precedence over ht40/no_vht"

# ---- Parts B, C, D: C regression tests (run whenever host compiler is available) ----
CC_BIN=""
if [ -n "${CC:-}" ] && command -v "$CC" >/dev/null 2>&1; then
	CC_BIN=$CC
elif command -v cc >/dev/null 2>&1; then
	CC_BIN=cc
elif command -v clang >/dev/null 2>&1; then
	CC_BIN=clang
fi

if [ -n "$CC_BIN" ]; then
	# Extract protobuf reader/writer + aaw_strip_nav_notification_images from vendor/aawireless.c
	awk '
		/Minimal bounds-checked Protobuf wire reader\/writer/ { on = 1 }
		on { print }
		on && /^static int pb_next\(/ { in_next = 1 }
		in_next && /^\}$/ { exit }
	' "$ROOT/vendor/aawireless.c" > "$TMP/pb.inc"
	awk '
		/^#define AAW_NAV_RAW_MAX/ { on = 1 }
		on { print }
		on && /^static void aaw_nav_emit_hex\(/ { exit }
	' "$ROOT/vendor/aawireless.c" | sed '$d' > "$TMP/strip.inc"

	# Extract aaw_hook_aam_deinit, aaw_hook_gst_element_set_state, and aaw_stop_tracked_audio_pipes
	awk '
		/^static int  g_aa_applied_night = -1;/ { on = 1 }
		on { print }
		on && /^__attribute__\(\(visibility\("default"\)\)\)/ { exit }
	' "$ROOT/vendor/aawireless.c" | sed '$d' > "$TMP/deinit.inc"
	awk '
		/^static int aaw_hook_gst_element_set_state\(/ { on = 1 }
		on { print }
		on && /^static void aaw_hook_mfi_queueEOSFrame\(/ { exit }
	' "$ROOT/vendor/aawireless.c" | sed '$d' > "$TMP/gst_stop.inc"

	cat > "$TMP/test_aaw.c" <<'EOC'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <pthread.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <dlfcn.h>

#include "pb.inc"
#include "strip.inc"

/* Stubs for aaw_hook_aam_deinit + real aaw_hook_gst_element_set_state / aaw_stop_tracked_audio_pipes */
typedef long (*AamDeinitFn)(void *);
typedef int (*GstSetStateFn)(void *, int);
typedef struct { void *pipe; int playing; } AapPipeSlot;
typedef struct { void *player; void *pipe; void *queue; int had_frame; } AapRebufSlot;
static AamDeinitFn g_real_aam_deinit = NULL;
static GstSetStateFn g_real_gst_set_state = NULL;
static pthread_mutex_t g_aap_gst_mu = PTHREAD_MUTEX_INITIALIZER;
static AapPipeSlot g_aap_audio_pipes[4];
static AapRebufSlot g_aap_rebuf_slots[4];
static int g_aaw_hooks_active = 1;
static int g_aa_tcp_fd = -1;
static int g_nav_end_sent = 0;
static int g_ack_reset = 0;
static int g_np_disc = 0;
static int g_ev_disc = 0;
static int g_seen_inv_inside_real = 0;
static uint64_t g_seen_gen_inside_real = 0;
static int g_gst_null_calls = 0;
static void *g_last_gst_null_pipe = NULL;

static void cpaac_log_ext(const char *fmt, ...) { (void)fmt; }
static void *resolve_lhu_real_sym(const char *s) { (void)s; return NULL; }
static double aaw_mono_ms(void) { return 12345.0; }
static int is_aa_5288_sock(int fd) { return fd >= 0; }
static int ptr_plausible(const void *p) { return p != NULL; }
static int aaw_is_self_addr(const void *p) { (void)p; return 0; }
static int aaw_gst_fix_enabled(void) { return 1; }
static void aaw_night_lock(void) {}
static void aaw_night_unlock(void) {}
static void aaw_ack_reset_all(void) { g_ack_reset++; }
static void aaw_nav_send(const char *m, size_t n) { if (n >= 3 && memcmp(m, "S\t0", 3) == 0) g_nav_end_sent++; }
static void aaw_np_on_disconnect(void) { g_np_disc++; }
static void aa_ev_on_disconnect(void) { g_ev_disc++; }
static void aap_clear_rebuf_for_pipe_locked(void *pipe)
{
	for (int i = 0; i < 4; i++) {
		if (g_aap_rebuf_slots[i].pipe == pipe) memset(&g_aap_rebuf_slots[i], 0, sizeof(g_aap_rebuf_slots[i]));
	}
}
static void aaw_stop_tracked_audio_pipes(void);

#include "deinit.inc"
#include "gst_stop.inc"

static int fake_gst_set_state(void *el, int st)
{
	/* Dereference el so touching an unmapped/freed GstPipeline triggers immediate SIGSEGV */
	volatile uint32_t magic = *(const uint32_t *)el;
	(void)magic;
	if (st == 1) {
		g_gst_null_calls++;
		g_last_gst_null_pipe = el;
	}
	return 1;
}

static long fake_real_deinit(void *self)
{
	(void)self;
	g_seen_inv_inside_real = __atomic_load_n(&g_aam_invalidated, __ATOMIC_ACQUIRE);
	g_seen_gen_inside_real = __atomic_load_n(&g_aam_deinit_gen, __ATOMIC_ACQUIRE);
	return 0;
}

static int test_strip_0x8006(void)
{
	/* Build a 14 KB 0x8006 NavigationNotification with a 10 KB PNG cue_icon (field 5)
	 * and a 3 KB lane image (NavigationLane field 2). */
	PbBuf maneuver, road, lane_dir, lane, step, dest, notif;
	pb_buf_init(&maneuver); pb_buf_init(&road); pb_buf_init(&lane_dir);
	pb_buf_init(&lane); pb_buf_init(&step); pb_buf_init(&dest); pb_buf_init(&notif);

	/* maneuver: type=32 (ROUNDABOUT_EXIT_CW), exit=2, angle=270 */
	pb_buf_tag(&maneuver, 1, 0); pb_buf_varint(&maneuver, 32);
	pb_buf_tag(&maneuver, 2, 0); pb_buf_varint(&maneuver, 2);
	pb_buf_tag(&maneuver, 3, 0); pb_buf_varint(&maneuver, 270);
	pb_buf_bytes(&step, 1, maneuver.data, maneuver.len);

	/* road: "Pacific Hwy" */
	const char *rname = "Pacific Hwy";
	pb_buf_bytes(&road, 1, (const uint8_t *)rname, strlen(rname));
	pb_buf_bytes(&step, 4, road.data, road.len);

	/* lane: field 1 = direction (shape=1, rec=1), field 2 = 3072 B fake PNG blob */
	pb_buf_tag(&lane_dir, 1, 0); pb_buf_varint(&lane_dir, 1);
	pb_buf_tag(&lane_dir, 2, 0); pb_buf_varint(&lane_dir, 1);
	pb_buf_bytes(&lane, 1, lane_dir.data, lane_dir.len);
	uint8_t *big_lane_img = (uint8_t *)malloc(3072);
	memset(big_lane_img, 0xAB, 3072);
	memcpy(big_lane_img, "\x89PNG\r\n\x1a\n", 8);
	pb_buf_bytes(&lane, 2, big_lane_img, 3072);
	pb_buf_bytes(&step, 3, lane.data, lane.len);

	/* step field 5 = 10240 B fake PNG cue_icon */
	uint8_t *big_png = (uint8_t *)malloc(10240);
	memset(big_png, 0xCD, 10240);
	memcpy(big_png, "\x89PNG\r\n\x1a\n", 8);
	pb_buf_bytes(&step, 5, big_png, 10240);

	pb_buf_bytes(&notif, 1, step.data, step.len);
	const char *dname = "Sydney";
	pb_buf_bytes(&dest, 1, (const uint8_t *)dname, strlen(dname));
	pb_buf_bytes(&notif, 2, dest.data, dest.len);

	if (notif.len < 13000) { fprintf(stderr, "raw 0x8006 too small: %zu\n", notif.len); return 1; }

	PbBuf out;
	pb_buf_init(&out);
	if (aaw_strip_nav_notification_images(notif.data, notif.len, &out) != 0 || out.oom) {
		fprintf(stderr, "strip failed\n");
		return 1;
	}
	if (out.len == 0 || out.len >= 512) {
		fprintf(stderr, "stripped size unexpected: %zu\n", out.len);
		return 1;
	}
	if (!memmem(out.data, out.len, "Pacific Hwy", 11) || !memmem(out.data, out.len, "Sydney", 6)) {
		fprintf(stderr, "stripped payload lost road/destination text\n");
		return 1;
	}
	if (memmem(out.data, out.len, "\x89PNG", 4) != NULL) {
		fprintf(stderr, "stripped payload still contains PNG bytes\n");
		return 1;
	}
	free(big_lane_img); free(big_png);
	pb_buf_free(&maneuver); pb_buf_free(&road); pb_buf_free(&lane_dir);
	pb_buf_free(&lane); pb_buf_free(&step); pb_buf_free(&dest);
	pb_buf_free(&notif); pb_buf_free(&out);
	return 0;
}

static int test_deinit_profile_switch(void)
{
	int sv[2];
	if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) return 1;
	g_aa_tcp_fd = sv[0];
	g_real_aam_deinit = fake_real_deinit;
	g_real_gst_set_state = fake_gst_set_state;

	/* Simulate:
	 *  slot 0: 16 kHz guidance pipe stopped (GST_STATE_NULL) & freed (munmap -> SIGSEGV if touched!)
	 *  slot 1: 48 kHz media pipe still actively PLAYING (must be transitioned to GST_STATE_NULL)
	 *  slot 2: idle non-playing pipe (playing==0) & unmapped (must NOT be touched) */
	uint32_t *pipe_stopped = (uint32_t *)mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	uint32_t *pipe_playing = (uint32_t *)mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	uint32_t *pipe_idle    = (uint32_t *)mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (pipe_stopped == MAP_FAILED || pipe_playing == MAP_FAILED || pipe_idle == MAP_FAILED) return 1;
	*pipe_stopped = 0x11111111u;
	*pipe_playing = 0x22222222u;
	*pipe_idle    = 0x33333333u;

	memset(g_aap_audio_pipes, 0, sizeof(g_aap_audio_pipes));
	g_aap_audio_pipes[0].pipe = pipe_stopped; g_aap_audio_pipes[0].playing = 1;
	g_aap_audio_pipes[1].pipe = pipe_playing; g_aap_audio_pipes[1].playing = 1;
	g_aap_audio_pipes[2].pipe = pipe_idle;    g_aap_audio_pipes[2].playing = 0;

	/* Guidance stops -> GST_STATE_NULL must clear slot 0 before unmap/free */
	(void)aaw_hook_gst_element_set_state(pipe_stopped, 1 /* GST_STATE_NULL */);
	if (g_aap_audio_pipes[0].pipe != NULL) {
		fprintf(stderr, "GST_STATE_NULL did not clear tracked pipe pointer\n");
		return 1;
	}
	munmap(pipe_stopped, 4096);
	munmap(pipe_idle, 4096);
	g_gst_null_calls = 0;
	g_last_gst_null_pipe = NULL;

	(void)aaw_hook_aam_deinit((void *)0x1234);

	if (g_seen_inv_inside_real != 1 || g_seen_gen_inside_real != 1) {
		fprintf(stderr, "deinit must invalidate BEFORE calling real deinit\n");
		return 1;
	}
	if (g_aam_deinit_done_gen != 1 || g_aa_tcp_fd != -1) {
		fprintf(stderr, "deinit did not clear tcp_fd or record done_gen\n");
		return 1;
	}
	if (g_gst_null_calls != 1 || g_last_gst_null_pipe != pipe_playing) {
		fprintf(stderr, "deinit must stop only actively playing pipe (calls=%d pipe=%p want=%p)\n",
			g_gst_null_calls, g_last_gst_null_pipe, (void *)pipe_playing);
		return 1;
	}
	if (g_aap_audio_pipes[1].pipe != NULL || g_aap_audio_pipes[2].pipe != NULL) {
		fprintf(stderr, "deinit did not clear all pipe slots\n");
		return 1;
	}
	if (g_nav_end_sent != 1 || g_ack_reset != 1 || g_np_disc != 1 || g_ev_disc != 1) {
		fprintf(stderr, "deinit missed cleanup (nav=%d ack=%d np=%d ev=%d)\n",
			g_nav_end_sent, g_ack_reset, g_np_disc, g_ev_disc);
		return 1;
	}
	char ch = 0;
	if (recv(sv[1], &ch, 1, MSG_DONTWAIT) != 0) {
		fprintf(stderr, "deinit did not shutdown :5288 socket\n");
		return 1;
	}
	munmap(pipe_playing, 4096);
	close(sv[0]); close(sv[1]);
	return 0;
}

int main(void)
{
	if (test_strip_0x8006() != 0) return 1;
	if (test_deinit_profile_switch() != 0) return 2;
	return 0;
}
EOC
	"$CC_BIN" -Wall -Wextra -Werror -Wno-unused-function -Wno-unused-variable -D_GNU_SOURCE -I"$TMP" "$TMP/test_aaw.c" -o "$TMP/test_aaw"
	"$TMP/test_aaw" || fail "aawireless 0x8006 strip / deinit test failed"

	# Part D: wired USB ncm0 passthrough + wireless teardown peer classifier from vendor/cpaac.c
	awk '
		/^#define WIRED_ACTIVE_FLAG/ { on = 1 }
		on { print }
		on && /^static int wired_passthrough_now\(/ { in_wp = 1 }
		in_wp && /^\}$/ { exit }
	' "$ROOT/vendor/cpaac.c" > "$TMP/wired.inc"
	awk '
		/^static int is_wireless_rtsp_peer\(/ { on = 1 }
		on { print }
		on && /^\}$/ { exit }
	' "$ROOT/vendor/cpaac.c" > "$TMP/peer.inc"
	cat > "$TMP/test_wired.c" <<EOC
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#define CPAAC_RUNDIR "$TMP/run"
#define WIRED_NCM0_CARRIER_PATH "$TMP/ncm0_carrier"
#include "wired.inc"
#include "peer.inc"
static void set_carrier(const char *v) {
	FILE *f = fopen(WIRED_NCM0_CARRIER_PATH, "w");
	fputs(v, f);
	fclose(f);
}
static struct sockaddr_storage mk4(const char *ip) {
	struct sockaddr_storage ss;
	memset(&ss, 0, sizeof(ss));
	struct sockaddr_in *s4 = (struct sockaddr_in *)&ss;
	s4->sin_family = AF_INET;
	inet_pton(AF_INET, ip, &s4->sin_addr);
	return ss;
}
static struct sockaddr_storage mk6(const char *ip, uint32_t scope) {
	struct sockaddr_storage ss;
	memset(&ss, 0, sizeof(ss));
	struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)&ss;
	s6->sin6_family = AF_INET6;
	inet_pton(AF_INET6, ip, &s6->sin6_addr);
	s6->sin6_scope_id = scope;
	return ss;
}
int main(void) {
	set_carrier("0\n");
	if (wired_passthrough_now() != 0) return 1;
	set_carrier("1\n");
	if (wired_passthrough_now() != 1) return 2;
	g_session_wireless = 1;
	if (wired_passthrough_now() != 0) return 3;
	g_session_wireless = 0;
	g_wired_active = 1;
	set_carrier("0\n");
	if (wired_passthrough_now() != 1) return 4;

	/* Verify cpaac_teardown_wireless_session NEVER shuts down wired USB ncm0 / 169.254.x.x :7000 sockets even when sess_is_wl==1 */
	struct sockaddr_storage loc4 = mk4("10.42.0.1");
	struct sockaddr_storage wl4 = mk4("10.42.0.50");
	struct sockaddr_storage ncm4 = mk4("169.254.12.34");
	struct sockaddr_storage lo4 = mk4("127.0.0.1");
	if (is_wireless_rtsp_peer(&loc4, &wl4, 3, 5, 1) != 1) return 10;
	if (is_wireless_rtsp_peer(&loc4, &ncm4, 3, 5, 1) != 0) return 11;
	if (is_wireless_rtsp_peer(&loc4, &lo4, 3, 5, 1) != 0) return 12;

	struct sockaddr_storage loc6_wl = mk6("fe80::1", 3);
	struct sockaddr_storage loc6_ncm = mk6("fe80::2", 5);
	struct sockaddr_storage peer6_wl = mk6("fe80::10", 3);
	struct sockaddr_storage peer6_ncm = mk6("fe80::20", 5);
	struct sockaddr_storage peer6_ncm_v4m = mk6("::ffff:169.254.12.34", 0);
	struct sockaddr_storage peer6_wl_v4m = mk6("::ffff:10.42.0.50", 0);
	struct sockaddr_storage peer6_noscope = mk6("fe80::30", 0);
	if (is_wireless_rtsp_peer(&loc6_wl, &peer6_wl, 3, 5, 1) != 1) return 13;
	if (is_wireless_rtsp_peer(&loc6_ncm, &peer6_ncm, 3, 5, 1) != 0) return 14;
	if (is_wireless_rtsp_peer(&loc6_ncm, &peer6_noscope, 0, 5, 1) != 0) return 15;
	if (is_wireless_rtsp_peer(&loc6_wl, &peer6_ncm_v4m, 3, 5, 1) != 0) return 16;
	if (is_wireless_rtsp_peer(&loc6_wl, &peer6_wl_v4m, 3, 5, 1) != 1) return 17;
	return 0;
}
EOC
	"$CC_BIN" -Wall -Wextra -Werror -Wno-unused-function -Wno-unused-variable -I"$TMP" "$TMP/test_wired.c" -o "$TMP/test_wired"
	"$TMP/test_wired" || fail "cpaac wired ncm0 passthrough test failed"
	echo "vehicle-matrix: ok ($n_veh vehicles + 0x8006 PNG strip + deinit UAF + wired ncm0)"
else
	echo "vehicle-matrix: ok ($n_veh vehicles; C checks skipped without compiler)"
fi
