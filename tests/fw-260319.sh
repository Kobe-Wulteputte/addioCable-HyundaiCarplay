#!/bin/sh
# tests/fw-260319.sh - verifies Gen5W_L 260319 firmware support (#180, Kia Sportage NQ5) across
# scripts/preflight.sh and templates/iap2_bridge.sh.in (select_vbtd_profile, patch_vbtd,
# cpaac_fw_known, hudshim_dlt_ok). Strict POSIX / BusyBox 1.23.2 compatible (no awk -v).
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

VBTD51_260319=e3347501b573d90e533ee915268d9cbe0a00931d8063d082e427c2af3061a387
VBTD51_260319_PATCHED=ce8b9a52654dcf3736c98fcb6a69903e0dfc7545b9210fe6fc5f6c9a2e9afd7c
VBTD63_260319=056b3f1474d528c664dc433934112fd3113526801c1ac9f132ee82ef0565eff9
FW_260319=a19b62aea8cb6ca08a4dfd344856676e04910028713391492e4b5d0c3e4e513f
DLT_260319=c761a3fdfb256554e39ae0e24d3374275d89747f6d17940dc7ad7a62c99d14da
SHIM_HASH=1111111111111111111111111111111111111111111111111111111111111111
BAD_HASH=deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef

# Fake stick + fake unit root + fake sha256sum/shasum so preflight runs without real firmware.
STICK="$TMP/stick"
UNIT="$TMP/unit"
BIN="$TMP/bin"
mkdir -p "$STICK/scripts" "$STICK/iap2/usb-wifi" "$UNIT/app/bin" "$UNIT/app/lib" "$UNIT/rw_data/om/a" "$UNIT/rw_data/om/iap2" "$UNIT/tmp" "$UNIT/sys/class/net/wlan0" "$BIN"
cp "$ROOT/scripts/preflight.sh" "$STICK/scripts/preflight.sh"

: > "$UNIT/app/bin/vbtd-51"
: > "$UNIT/app/bin/vbtd-63"
: > "$UNIT/app/lib/libCarPlayAppFramework.so"
: > "$UNIT/rw_data/om/a/libCarPlayAppFramework.real.so"
: > "$UNIT/rw_data/om/a/libcpaac.so"

cat > "$STICK/iap2/usb-wifi/usb-wifi.sh" <<'EOF'
#!/bin/sh
case "$1" in
	verify) exit 0 ;;
	status) echo none ;;
	check) exit 0 ;;
esac
EOF
chmod 755 "$STICK/iap2/usb-wifi/usb-wifi.sh"

cat > "$STICK/iap2/iap2bt" <<'EOF'
#!/bin/sh
if [ "$1" = "patch-vbtd" ] && [ "$2" = "--verify" ]; then
	[ "${VERIFY_FAIL:-0}" = "0" ] && exit 0
	exit 1
fi
exit 0
EOF
chmod 755 "$STICK/iap2/iap2bt"

cat > "$BIN/sha256sum" <<'EOF'
#!/bin/sh
case "$1" in
	*/app/bin/vbtd-51) echo "${H_VBTD51}  $1" ;;
	*/app/bin/vbtd-63) echo "${H_VBTD63}  $1" ;;
	*/app/lib/libCarPlayAppFramework.so) echo "${H_FW}  $1" ;;
	*/rw_data/om/a/libCarPlayAppFramework.real.so) echo "${H_REAL}  $1" ;;
	*/rw_data/om/a/libcpaac.so) echo "${H_SHIM}  $1" ;;
	*/tmp/vbtd) echo "${H_TMPVBTD}  $1" ;;
	*) echo "0000000000000000000000000000000000000000000000000000000000000000  $1" ;;
esac
EOF
chmod 755 "$BIN/sha256sum"

run_pf() (
	export H_VBTD51 H_VBTD63 H_FW H_REAL H_SHIM H_TMPVBTD VERIFY_FAIL
	PATH="$BIN:$PATH" ROOT_PREFIX="$UNIT" sh "$STICK/scripts/preflight.sh"
)

# 1. Stock 260319 with built-in Wi-Fi -> OK
out=$(H_VBTD51=$VBTD51_260319 H_FW=$FW_260319 run_pf) || fail "stock 260319 failed: $out"
echo "$out" | grep -q 'firmware build: Gen5W_L 260319' || fail "missing 260319 build line"
echo "$out" | grep -q '^OK: supported$' || fail "missing OK line on stock 260319"

# 2. 260319 with mismatched framework hash -> must refuse
if H_VBTD51=$VBTD51_260319 H_FW=$BAD_HASH H_REAL=$BAD_HASH H_SHIM=$SHIM_HASH run_pf >/dev/null 2>&1; then
	fail "mismatched framework hash should have been refused"
fi

# 3. 260319 with mismatched vbtd-51 hash -> must refuse
if H_VBTD51=$BAD_HASH H_FW=$FW_260319 run_pf >/dev/null 2>&1; then
	fail "unknown vbtd-51 hash should have been refused"
fi

# 4. 260319 with bound libcpaac.so + patched /tmp/vbtd (update over running install, USB fallback) -> OK
rmdir "$UNIT/sys/class/net/wlan0"
: > "$UNIT/tmp/vbtd"
out=$(H_VBTD51=$VBTD51_260319 H_FW=$SHIM_HASH H_REAL=$FW_260319 H_SHIM=$SHIM_HASH H_TMPVBTD=$VBTD51_260319_PATCHED run_pf) \
	|| fail "260319 bound shim + patched /tmp/vbtd failed: $out"
echo "$out" | grep -q 'audio shim bound over it' || fail "missing bound shim notice"
echo "$out" | grep -q 'patched vbtd-51 is running' || fail "missing patched vbtd-51 notice"
echo "$out" | grep -q '^OK: supported$' || fail "missing OK line on bound 260319"

# 5. 260319 vbtd-63 USB fallback -> runs iap2bt patch-vbtd --verify and succeeds
rm -f "$UNIT/tmp/vbtd"
ln -s "$UNIT/app/bin/vbtd-63" "$UNIT/tmp/vbtd"
out=$(H_VBTD51=$VBTD51_260319 H_VBTD63=$VBTD63_260319 H_FW=$FW_260319 run_pf) \
	|| fail "260319 vbtd-63 failed: $out"
echo "$out" | grep -q 'bluetooth: vbtd-63 patch' || fail "missing vbtd-63 patch line"

# 6. 260319 vbtd-63 fails closed when iap2bt patch-vbtd --verify fails
if H_VBTD51=$VBTD51_260319 H_VBTD63=$VBTD63_260319 H_FW=$FW_260319 VERIFY_FAIL=1 run_pf >/dev/null 2>&1; then
	fail "260319 vbtd-63 should fail closed when ELF anchor verify fails"
fi

# 7. Template checks: select_vbtd_profile, patch_vbtd, cpaac_fw_known, hudshim_dlt_ok
TPL="$ROOT/templates/iap2_bridge.sh.in"
# Cleanly extract the exact 4 functions + 260319 vars without awk -v
awk '
	/^VBTD_260319_STOCK_SHA=/ || /^VBTD_260319_PATCHED_SHA=/ || /^VBTD63_260319_STOCK_SHA=/ || /^VBTD63_260820_STOCK_SHA=/ || /^VBTD_FW_BUILD=/ || /^VBTD_EXPECT_PATCHED_SHA=/ { print; next }
	/^select_vbtd_profile\(\)\{/ { on = 1 }
	/^patch_vbtd\(\)\{/ { on = 1 }
	/^cpaac_fw_known\(\)\{/ { on = 1 }
	/^hudshim_dlt_ok\(\)\{/ { on = 1 }
	on { print }
	on && /^\}$/ { on = 0 }
' "$TPL" > "$TMP/tpl_fns.sh"

cat > "$TMP/run_tpl.sh" <<EOF
#!/bin/sh
set -u
R="$TMP/t_run"
B="$TMP/t_bin"
OM="$TMP/t_om"
LOG="$TMP/t.log"
mkdir -p "\$R" "\$B" "\$OM/iap2"
: > "\$LOG"
CPAAC_FW_SHA=e3603e6b0744cf07724cc5cc79ea01ea3d9207d7eaf37c544c7ce26536ecd7a2
VBTD_260128_STOCK_SHA=55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0
VBTD_260128_PATCHED_SHA=7be165556713dcd7529638a597fc735c0e28d00e1d689c388d4b8a397c8a91dc
VBTD_260128_NPATCH=0
L(){ printf '%s\n' "\$*" >> "\$LOG"; }
sha(){
	case "\$1" in
		"$TMP/s_vbtd51") echo "$VBTD51_260319" ;;
		"$TMP/s_vbtd63") echo "$VBTD63_260319" ;;
		*) cat "\$1.sha" 2>/dev/null || echo none ;;
	esac
}
. "$TMP/tpl_fns.sh"
cpaac_fw_known "$FW_260319" || { echo "FAIL: cpaac_fw_known rejected 260319"; exit 1; }
cpaac_fw_known "$BAD_HASH" && { echo "FAIL: cpaac_fw_known accepted bad hash"; exit 1; }
hudshim_dlt_ok "$DLT_260319" || { echo "FAIL: hudshim_dlt_ok rejected 260319"; exit 1; }
hudshim_dlt_ok "$BAD_HASH" && { echo "FAIL: hudshim_dlt_ok accepted bad hash"; exit 1; }

: > "$TMP/s_vbtd51"
: > "$TMP/s_vbtd63"
VBTD_STOCK_PATH="$TMP/s_vbtd51"
select_vbtd_profile
[ "\$VBTD_FW_BUILD" = "260319" ] || { echo "FAIL: expected 260319 got \$VBTD_FW_BUILD"; exit 1; }
[ "\$VBTD_NPATCH" -eq 0 ] || { echo "FAIL: expected NPATCH=0 for 260319"; exit 1; }
[ "\$VBTD_EXPECT_PATCHED_SHA" = "$VBTD51_260319_PATCHED" ] || { echo "FAIL: expected pinned 260319 patched sha"; exit 1; }

# Verify patch_vbtd dynamic path enforces pinned 260319 patched sha and aborts on mismatch
cat > "\$B/iap2bt" <<'IP'
#!/bin/sh
printf '%s\n' "\${MOCK_PATCH_OUT:-}" > "\$3.sha"
printf '%s\n' "\${MOCK_PATCH_OUT:-}"
IP
chmod 755 "\$B/iap2bt"
if ( export MOCK_PATCH_OUT="$BAD_HASH"; patch_vbtd ); then
	echo "FAIL: patch_vbtd accepted wrong 260319 patched sha"
	exit 1
fi
grep -q "vs expected $VBTD51_260319_PATCHED" "\$LOG" || { echo "FAIL: missing expected sha mismatch log"; cat "\$LOG"; exit 1; }
[ ! -e "\$OM/iap2/vbtd63-patched.sha" ] || { echo "FAIL: vbtd-51 patch wrote vbtd63-patched.sha"; exit 1; }

VBTD_STOCK_PATH="$TMP/s_vbtd63"
select_vbtd_profile
[ "\$VBTD_FW_BUILD" = "260319-63" ] || { echo "FAIL: expected 260319-63 got \$VBTD_FW_BUILD"; exit 1; }
[ "\$VBTD_NPATCH" -eq 0 ] || { echo "FAIL: expected NPATCH=0 for 260319-63"; exit 1; }
[ -z "\$VBTD_EXPECT_PATCHED_SHA" ] || { echo "FAIL: 260319-63 must not pin patched sha"; exit 1; }
exit 0
EOF
sh "$TMP/run_tpl.sh" || fail "template 260319 checks failed"

echo "fw-260319: ok"
