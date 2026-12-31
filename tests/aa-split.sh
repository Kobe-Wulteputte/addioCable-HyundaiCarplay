#!/bin/sh
# tests/aa-split.sh - verifies Issue #149 Wireless Android Auto cold-boot & live Split-Screen sync
# extracted directly from vendor/aawireless.c:
#   - aaw_sdr_scan_has_1080p(): detects codec_resolution==3 (1920x1080) in ServiceDiscoveryResponse
#     (full-screen -> 1, split-screen -> 0, audio-only/empty/malformed -> -1)
#   - aaw_split_mismatch_should_bounce():
#     * Cold-boot #149 (want_split=1, sdr_1080p=1) -> bounces once, never loops if reload fails
#     * Post-bounce split match (want_split=1, sdr_1080p=0) -> resets guard
#     * Live Settings toggle ON -> OFF (want_split 1 -> 0, sdr_1080p=0) -> bounces once to restore 1080p
#     * Live Settings toggle OFF -> ON (want_split 0 -> 1, sdr_1080p=1) -> bounces once to enter split
#     * Non-wide 8" cold boot (want_split=0, sdr_1080p=0, last_want=-1) -> 0 (no false-positive bounce)
#     * PCL unavailable (-1) or SDR unknown (-1) -> 0 without mutating state
#   - Source invariants: SDR scan runs before !do_ev && custom_dpi <= 0 fast return; opt-out guards
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=${1:-$ROOT/vendor/aawireless.c}
CC=${CC:-cc}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

awk '/^\/\* ---- Minimal bounds-checked Protobuf wire reader\/writer ---- \*\// { on = 1 }
     /^static int aa_parse_sensor_entry_type\(/ { on = 0 }
     /^\/\* ---- Issue #149: Wireless Android Auto cold-boot & live Split-Screen sync ----/ { on = 1 }
     on { print }
     /^\/\* ---- end of Issue #149 AA Split-Screen sync ---- \*\// { exit }' "$SRC" > "$TMP/split.inc"

for sym in 'aaw_sdr_scan_has_1080p(' 'aaw_split_mismatch_should_bounce(' 'pcl_aa_split_read_with('; do
	grep -qF "$sym" "$TMP/split.inc" || fail "missing $sym in extracted split.inc"
done

# Verify source invariants in vendor/aawireless.c
grep -qF 'APP_SETTING_CONNECTIVITY_ANDROID_AUTO_SS' "$SRC" || fail "missing PCL key"
grep -qF 'AAW_NOSPLIT_RECONN_FLAG' "$SRC" || fail "missing aa.nosplit_reconn opt-out"
awk '
	/caap, "onStandbyStatus"/ { saw_sb = NR }
	/caap, "onStartAAPInterface"/ { saw_start = NR; exit }
	END { exit !(saw_sb > 0 && saw_start > saw_sb) }
' "$SRC" || fail "onStandbyStatus(11) must be queued before onStartAAPInterface"
awk '
	/^static void reset_aa_dlm_and_tcp\(/ { in_fn = 1 }
	in_fn && /syms->req_byebye\(/ { saw_bb = NR }
	in_fn && /shutdown\(tfd, SHUT_RDWR\)/ { saw_sd = NR; exit }
	END { exit !(saw_bb > 0 && saw_sd > saw_bb) }
' "$SRC" || fail "reset_aa_dlm_and_tcp must send ByeByeRequest before shutdown(SHUT_RDWR)"
awk '
	/u8\[0\] == 0x00 && u8\[1\] == 0x06/ { in_sdr = 1 }
	in_sdr && /aaw_sdr_scan_has_1080p\(/ { saw_scan = NR }
	in_sdr && /if \(!do_ev && custom_dpi <= 0\)/ { saw_fast = NR; exit }
	END { exit !(saw_scan > 0 && saw_fast > saw_scan) }
' "$SRC" || fail "aaw_sdr_scan_has_1080p must run before !do_ev && custom_dpi <= 0 fast path"

cat > "$TMP/t.c" <<'E2'
#define _GNU_SOURCE
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "split.inc"

static const char *test_pcl_user0 = NULL;
static const char *test_pcl_drv = NULL;
static const char *test_pcl_user_drv = NULL;

static int mock_pcl_read(unsigned int ldbid, const char *key,
			 unsigned int user_no, unsigned int seat_no,
			 unsigned char *buf, unsigned int buf_sz)
{
	const char *val = NULL;
	if (ldbid != 0 || seat_no != 0 || !key || !buf || buf_sz == 0) return -1;
	if (strcmp(key, "APP_SETTING_PROFILE_CURRENT_DRIVER") == 0 && user_no == 0) {
		val = test_pcl_drv;
	} else if (strcmp(key, "APP_SETTING_CONNECTIVITY_ANDROID_AUTO_SS") == 0) {
		val = (user_no == 0) ? test_pcl_user0 : test_pcl_user_drv;
	}
	if (!val) return -1;
	size_t n = strlen(val);
	if (n >= buf_sz) n = buf_sz - 1;
	memcpy(buf, val, n);
	buf[n] = '\0';
	return (int)n;
}

static void put_u32(PbBuf *b, uint32_t field, uint64_t val)
{
	pb_buf_tag(b, field, 0);
	pb_buf_varint(b, val);
}

static void make_vc(PbBuf *out, uint32_t codec_res, uint32_t hm, uint32_t density)
{
	pb_buf_init(out);
	put_u32(out, 1, codec_res);
	put_u32(out, 2, 1);
	put_u32(out, 4, hm);
	put_u32(out, 5, density);
}

static void make_sdr(PbBuf *sdr, int include_1080p, int include_video)
{
	pb_buf_init(sdr);

	/* Service id=2: SensorSourceService */
	PbBuf s1, sss, svc_s;
	pb_buf_init(&s1); put_u32(&s1, 1, 1);
	pb_buf_init(&sss); pb_buf_bytes(&sss, 1, s1.data, s1.len);
	pb_buf_init(&svc_s); put_u32(&svc_s, 1, 2); pb_buf_bytes(&svc_s, 2, sss.data, sss.len);
	pb_buf_bytes(sdr, 1, svc_s.data, svc_s.len);
	pb_buf_free(&s1); pb_buf_free(&sss); pb_buf_free(&svc_s);

	if (include_video) {
		PbBuf vc1080, vc720, vc480, mss, svc_v;
		pb_buf_init(&mss);
		put_u32(&mss, 1, 3); /* H264 */
		if (include_1080p) {
			make_vc(&vc1080, 3, 360, 240);
			pb_buf_bytes(&mss, 4, vc1080.data, vc1080.len);
			pb_buf_free(&vc1080);
		}
		make_vc(&vc720, 2, 0, 240);
		make_vc(&vc480, 1, 0, 240);
		pb_buf_bytes(&mss, 4, vc720.data, vc720.len);
		pb_buf_bytes(&mss, 4, vc480.data, vc480.len);
		pb_buf_free(&vc720);
		pb_buf_free(&vc480);

		pb_buf_init(&svc_v);
		put_u32(&svc_v, 1, 3);
		pb_buf_bytes(&svc_v, 3, mss.data, mss.len);
		pb_buf_bytes(sdr, 1, svc_v.data, svc_v.len);
		pb_buf_free(&mss);
		pb_buf_free(&svc_v);
	}

	/* Service id=4: Audio-only MediaSinkService */
	PbBuf mss_a, svc_a;
	pb_buf_init(&mss_a); put_u32(&mss_a, 1, 1); put_u32(&mss_a, 2, 3);
	pb_buf_init(&svc_a); put_u32(&svc_a, 1, 4); pb_buf_bytes(&svc_a, 3, mss_a.data, mss_a.len);
	pb_buf_bytes(sdr, 1, svc_a.data, svc_a.len);
	pb_buf_free(&mss_a); pb_buf_free(&svc_a);
}

int main(void)
{
	/* 1. SDR 1080p scanner tests */
	PbBuf full_sdr, split_sdr, novid_sdr;
	make_sdr(&full_sdr, 1, 1);
	make_sdr(&split_sdr, 0, 1);
	make_sdr(&novid_sdr, 0, 0);

	assert(aaw_sdr_scan_has_1080p(full_sdr.data, full_sdr.len) == 1);
	assert(aaw_sdr_scan_has_1080p(split_sdr.data, split_sdr.len) == 0);
	assert(aaw_sdr_scan_has_1080p(novid_sdr.data, novid_sdr.len) == -1);
	assert(aaw_sdr_scan_has_1080p(NULL, 0) == -1);
	assert(aaw_sdr_scan_has_1080p(full_sdr.data, 0) == -1);
	/* Truncated/corrupt protobuf must return -1 safely */
	assert(aaw_sdr_scan_has_1080p(full_sdr.data, full_sdr.len - 2) == -1);
	const uint8_t bad_varint[3] = { 0x0A, 0xFF, 0xFF };
	assert(aaw_sdr_scan_has_1080p(bad_varint, sizeof(bad_varint)) == -1);

	pb_buf_free(&full_sdr);
	pb_buf_free(&split_sdr);
	pb_buf_free(&novid_sdr);

	/* 2. Cold-boot Issue #149: PCL split=1, first SDR has 1080p=1 -> bounce once, no loop */
	int last_want = -1, bounced_for = -1;
	assert(aaw_split_mismatch_should_bounce(1, 1, &last_want, &bounced_for) == 1);
	assert(last_want == 1 && bounced_for == 1);
	/* Loop guard: if reconnect somehow still has 1080p=1, do NOT bounce again */
	assert(aaw_split_mismatch_should_bounce(1, 1, &last_want, &bounced_for) == 0);
	/* Reconnect succeeds with split SDR (1080p=0): matches -> clears bounce guard */
	assert(aaw_split_mismatch_should_bounce(0, 1, &last_want, &bounced_for) == 0);
	assert(last_want == 1 && bounced_for == -1);

	/* 3. Live Settings toggle ON -> OFF while driving: want 1 -> 0 with 1080p=0 -> bounce once */
	assert(aaw_split_mismatch_should_bounce(0, 0, &last_want, &bounced_for) == 1);
	assert(last_want == 0 && bounced_for == 0);
	/* Loop guard on OFF */
	assert(aaw_split_mismatch_should_bounce(0, 0, &last_want, &bounced_for) == 0);
	/* Reconnect succeeds with full-screen SDR (1080p=1): matches -> clears guard */
	assert(aaw_split_mismatch_should_bounce(1, 0, &last_want, &bounced_for) == 0);
	assert(last_want == 0 && bounced_for == -1);

	/* 4. Live Settings toggle OFF -> ON while driving: want 0 -> 1 with 1080p=1 -> bounce once */
	assert(aaw_split_mismatch_should_bounce(1, 1, &last_want, &bounced_for) == 1);
	assert(last_want == 1 && bounced_for == 1);

	/* 5. Non-wide 8" screen cold boot safety: split=0, SDR never has 1080p -> NEVER bounce */
	int nw_last = -1, nw_bounced = -1;
	assert(aaw_split_mismatch_should_bounce(0, 0, &nw_last, &nw_bounced) == 0);
	assert(nw_last == 0 && nw_bounced == -1);
	assert(aaw_split_mismatch_should_bounce(0, 0, &nw_last, &nw_bounced) == 0);

	/* 6. Wide screen with split=0 on cold boot: SDR has 1080p=1 -> match, zero bounce */
	int fs_last = -1, fs_bounced = -1;
	assert(aaw_split_mismatch_should_bounce(1, 0, &fs_last, &fs_bounced) == 0);
	assert(fs_last == 0 && fs_bounced == -1);

	/* 7. Unavailable PCL (-1) or unknown SDR (-1) must not mutate state or bounce */
	int u_last = 1, u_bounced = -1;
	assert(aaw_split_mismatch_should_bounce(1, -1, &u_last, &u_bounced) == 0);
	assert(aaw_split_mismatch_should_bounce(-1, 1, &u_last, &u_bounced) == 0);
	assert(u_last == 1 && u_bounced == -1);

	/* 8. PCL user_no=0 primary lookup (matches AppProjection 0x609d6) + per-driver fallback */
	assert(pcl_aa_split_read_with(NULL) == -1);
	test_pcl_user0 = "1"; test_pcl_drv = "1"; test_pcl_user_drv = NULL;
	assert(pcl_aa_split_read_with(mock_pcl_read) == 1);
	test_pcl_user0 = "0"; test_pcl_drv = "2"; test_pcl_user_drv = "1";
	assert(pcl_aa_split_read_with(mock_pcl_read) == 0);
	test_pcl_user0 = NULL; test_pcl_drv = "2"; test_pcl_user_drv = "1";
	assert(pcl_aa_split_read_with(mock_pcl_read) == 1);
	test_pcl_user0 = NULL; test_pcl_drv = "2"; test_pcl_user_drv = NULL;
	assert(pcl_aa_split_read_with(mock_pcl_read) == -1);

	printf("aa-split: all tests passed\n");
	return 0;
}
E2

"$CC" -Wall -Wextra -Werror -O2 -I"$TMP" "$TMP/t.c" -o "$TMP/t"
"$TMP/t"
