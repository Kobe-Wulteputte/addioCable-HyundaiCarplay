#!/bin/sh
# tests/max20037-sdp.sh - verifies opt-in MAX20037 SDP (0x0c) + VBUS cold-cycle for direct-plugged
# USB Wi-Fi (ioniqApp#136) extracted directly from templates/iap2_bridge.sh.in.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=${1:-$ROOT/templates/iap2_bridge.sh.in}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/max20037-sdp.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

awk '/^(usb_mounts|max20037_log|max20037_replay_log|max20037_sdp_apply)\(\)\{/,/^}/' "$SRC" > "$TMP/fns.sh"
[ -s "$TMP/fns.sh" ] || { echo "FAIL: failed to extract max20037 helpers from $SRC" >&2; exit 1; }

# Fake i2cget / i2cset + fake usb-wifi.sh in isolated PATH
mkdir -p "$TMP/bin" "$TMP/state"
cat > "$TMP/bin/i2cget" <<'EOF'
#!/bin/sh
# i2cget -f -y 7 <addr> <reg>
addr=$4; reg=$5
printf 'get %s %s\n' "$addr" "$reg" >> "$FAKE_STATE/i2c.log"
[ ! -e "$FAKE_STATE/nack_${addr}" ] || exit 1
f="$FAKE_STATE/reg_${addr}_${reg}"
if [ -f "$f" ]; then cat "$f"; else echo "0x00"; fi
EOF
cat > "$TMP/bin/i2cset" <<'EOF'
#!/bin/sh
# i2cset -f -y 7 <addr> <reg> <val>
addr=$4; reg=$5; val=$6
printf 'set %s %s %s\n' "$addr" "$reg" "$val" >> "$FAKE_STATE/i2c.log"
[ ! -e "$FAKE_STATE/nack_${addr}" ] || exit 1
printf '%s\n' "$val" > "$FAKE_STATE/reg_${addr}_${reg}"
EOF
chmod +x "$TMP/bin/i2cget" "$TMP/bin/i2cset"

export FAKE_STATE="$TMP/state"
export PATH="$TMP/bin:$PATH"

setup_case() {
  rm -rf "$TMP/om" "$TMP/run" "$TMP/sys" "$TMP/state"
  mkdir -p "$TMP/om/iap2/usb-wifi" "$TMP/run" "$TMP/sys/bus/i2c/devices/7-0030" "$TMP/sys/block" "$TMP/state"
  : > "$TMP/mounts"
  : > "$TMP/boot.log"
  printf '12.34 56.78\n' > "$TMP/uptime"
  printf '0x27\n' > "$TMP/state/reg_0x30_0x00"
  printf '0x4c\n' > "$TMP/state/reg_0x30_0x02"
  : > "$TMP/sys/bus/i2c/devices/7-0030/vbus"
  OM="$TMP/om"
  R="$TMP/run"
  USB_WIFI="$TMP/om/iap2/usb-wifi"
  MOUNTS="$TMP/mounts"
  LOG="$TMP/boot.log"
  UPTIME_FILE="$TMP/uptime"
  MAX20037_SYSFS="$TMP/sys"
  MAX20037_VBUS_SLEEP=0
  MAX20037_POLL_MAX=6
  MAX20037_POLL_STEP=0
  export FAKE_STATE="$TMP/state"
  cat > "$USB_WIFI/usb-wifi.sh" <<'EOF'
#!/bin/sh
[ "$1" = present ] || exit 1
n=$(cat "$FAKE_STATE/polls" 2>/dev/null || echo 0)
n=$((n + 1))
echo "$n" > "$FAKE_STATE/polls"
need=$(cat "$FAKE_STATE/present_at" 2>/dev/null || echo 999)
[ "$n" -ge "$need" ]
EOF
  chmod +x "$USB_WIFI/usb-wifi.sh"
}

L() { echo "$*" >> "$LOG"; }
. "$TMP/fns.sh"

# 1. Off by default: no max20037_sdp flag -> zero I2C or VBUS activity
setup_case
max20037_sdp_apply
[ ! -e "$TMP/state/i2c.log" ] || { echo "FAIL: touched I2C when disabled" >&2; exit 1; }
[ ! -e "$R/max20037.done" ] || { echo "FAIL: created done file when disabled" >&2; exit 1; }

# 2. Built-in Wi-Fi guard: USB_WIFI dir absent -> zero I2C activity even if flag exists
setup_case
: > "$OM/iap2/max20037_sdp"
rm -rf "$USB_WIFI"
max20037_sdp_apply
[ ! -e "$TMP/state/i2c.log" ] || { echo "FAIL: touched I2C without USB_WIFI dir" >&2; exit 1; }

# 3. Safety guard 1a: mounted USB stick -> skipped, zero I2C/VBUS activity
setup_case
: > "$OM/iap2/max20037_sdp"
printf '/dev/sda1 /media/usb/stick exfat rw 0 0\n' > "$MOUNTS"
max20037_sdp_apply
[ ! -e "$TMP/state/i2c.log" ] || { echo "FAIL: touched I2C while USB stick mounted" >&2; exit 1; }
grep -Fq 'skipped (USB storage mounted)' "$LOG" || { echo "FAIL: missing mount-skip log" >&2; exit 1; }

# 4. Safety guard 1b: removable /sys/block/sda present -> skipped, zero I2C/VBUS activity
setup_case
: > "$OM/iap2/max20037_sdp"
mkdir -p "$TMP/sys/block/sda"
printf '1\n' > "$TMP/sys/block/sda/removable"
max20037_sdp_apply
[ ! -e "$TMP/state/i2c.log" ] || { echo "FAIL: touched I2C while removable sda present" >&2; exit 1; }
grep -Fq 'skipped (removable USB storage sda present)' "$LOG" || { echo "FAIL: missing sda-skip log" >&2; exit 1; }

# 5. Happy path: 0x30 + sysfs vbus 0->1 + dongle enumerates on poll #2 + once-per-boot guard
setup_case
: > "$OM/iap2/max20037_sdp"
printf '2\n' > "$TMP/state/present_at"
max20037_sdp_apply
grep -Fq 'set 0x30 0x02 0x0c' "$TMP/state/i2c.log" || { echo "FAIL: did not write reg02=0x0c" >&2; exit 1; }
! grep -Fq 'set 0x30 0x02 0x4c' "$TMP/state/i2c.log" || { echo "FAIL: unexpectedly restored 0x4c after dongle enumerated" >&2; exit 1; }
[ "$(cat "$TMP/sys/bus/i2c/devices/7-0030/vbus")" = "1" ] || { echo "FAIL: vbus not restored to 1" >&2; exit 1; }
grep -Fq 'SDP 0x0c + VBUS cycle (sysfs vbus) OK: reg00=0x27 reg02=0x0c, USB Wi-Fi enumerated after 1s' "$LOG" || {
  echo "FAIL: unexpected happy-path log:" >&2; cat "$LOG" >&2; exit 1
}
[ -e "$R/max20037.done" ] || { echo "FAIL: missing max20037.done" >&2; exit 1; }
# Second call in same boot must be a no-op
lines_before=$(wc -l < "$TMP/state/i2c.log")
max20037_sdp_apply
lines_after=$(wc -l < "$TMP/state/i2c.log")
[ "$lines_before" = "$lines_after" ] || { echo "FAIL: ran twice in same boot" >&2; exit 1; }

# 6. Fallback path: 7-0033 without vbus sysfs -> cycles reg 0x00 EN_DCDC bit 5 (0x27 -> 0x07 -> 0x27)
setup_case
: > "$OM/iap2/max20037_sdp"
rm -rf "$TMP/sys/bus/i2c/devices/7-0030"
mkdir -p "$TMP/sys/bus/i2c/devices/7-0033"
printf '0x27\n' > "$TMP/state/reg_0x33_0x00"
printf '0x4c\n' > "$TMP/state/reg_0x33_0x02"
printf '1\n' > "$TMP/state/present_at"
max20037_sdp_apply
grep -Fq 'set 0x33 0x02 0x0c' "$TMP/state/i2c.log" || { echo "FAIL: did not target 0x33" >&2; exit 1; }
grep -Fq 'set 0x33 0x00 0x07' "$TMP/state/i2c.log" || { echo "FAIL: did not clear reg00 bit 5" >&2; exit 1; }
grep -Fq 'set 0x33 0x00 0x27' "$TMP/state/i2c.log" || { echo "FAIL: did not restore reg00 bit 5" >&2; exit 1; }
grep -Fq 'reg00 EN_DCDC (0x07->0x27)' "$LOG" || { echo "FAIL: missing EN_DCDC fallback log" >&2; cat "$LOG" >&2; exit 1; }

# 7. Safety guard 2: no USB Wi-Fi adapter enumerates within 6 polls -> auto-restores CDP 0x4c
setup_case
: > "$OM/iap2/max20037_sdp"
printf '999\n' > "$TMP/state/present_at"
max20037_sdp_apply
grep -Fq 'set 0x30 0x02 0x0c' "$TMP/state/i2c.log" || { echo "FAIL: missing initial 0x0c" >&2; exit 1; }
grep -Fq 'set 0x30 0x02 0x4c' "$TMP/state/i2c.log" || { echo "FAIL: did not restore 0x4c when no dongle enumerated" >&2; exit 1; }
[ "$(cat "$TMP/state/reg_0x30_0x02")" = "0x4c" ] || { echo "FAIL: final reg02 is not 0x4c" >&2; exit 1; }
grep -Fq 'restored CDP 0x4c (reg02=0x4c) for 1.5 A phone charging' "$LOG" || {
  echo "FAIL: missing 0x4c restore log:" >&2; cat "$LOG" >&2; exit 1
}

# 8. Replay helper flushes pre-LOG usbboot messages into $LOG and clears $R/max20037.log
setup_case
: > "$OM/iap2/max20037_sdp"
printf '1\n' > "$TMP/state/present_at"
SAVED_LOG="$LOG"; LOG=""
max20037_sdp_apply
[ -s "$R/max20037.log" ] || { echo "FAIL: pre-LOG run did not buffer to max20037.log" >&2; exit 1; }
LOG="$SAVED_LOG"
max20037_replay_log
[ ! -e "$R/max20037.log" ] || { echo "FAIL: replay did not remove max20037.log" >&2; exit 1; }
grep -Fq 'SDP 0x0c + VBUS cycle' "$LOG" || { echo "FAIL: replayed log missing message" >&2; exit 1; }

# 9. Marker & config persistence checks in usb-control/payload.sh
grep -Fq 'max20037-sdp-on max20037-sdp-off' "$ROOT/usb-control/payload.sh" || {
  echo "FAIL: max20037-sdp-on/off missing from payload.sh MARKERS" >&2; exit 1
}
grep -Fq 'max20037_sdp' "$ROOT/usb-control/payload.sh" || {
  echo "FAIL: max20037_sdp missing from payload.sh" >&2; exit 1
}

# 10. Real pcbver=5 Kia EV6 layout: unbound 7-0030 (NACK) + lge_usb_emulator-bound 7-0033 (reg00=0x23, reg02=0x4c)
setup_case
: > "$OM/iap2/max20037_sdp"
: > "$TMP/state/nack_0x30"
mkdir -p "$TMP/sys/bus/i2c/devices/7-0033" "$TMP/sys/bus/i2c/drivers/lge_usb_emulator"
ln -s "../../drivers/lge_usb_emulator" "$TMP/sys/bus/i2c/devices/7-0033/driver"
: > "$TMP/sys/bus/i2c/devices/7-0033/vbus"
printf '0x23\n' > "$TMP/state/reg_0x33_0x00"
printf '0x4c\n' > "$TMP/state/reg_0x33_0x02"
printf '1\n' > "$TMP/state/present_at"
max20037_sdp_apply
! grep -Fq '0x30' "$TMP/state/i2c.log" || { echo "FAIL: touched unbound 0x30 when 7-0033 has bound driver" >&2; exit 1; }
grep -Fq 'set 0x33 0x02 0x0c' "$TMP/state/i2c.log" || { echo "FAIL: did not write 0x0c to bound 0x33" >&2; exit 1; }
[ "$(cat "$TMP/sys/bus/i2c/devices/7-0033/vbus")" = "1" ] || { echo "FAIL: 7-0033 vbus not restored to 1" >&2; exit 1; }
grep -Fq 'SDP 0x0c + VBUS cycle (sysfs vbus) OK: reg00=0x23 reg02=0x0c' "$LOG" || {
  echo "FAIL: unexpected pcbver=5 7-0033 log:" >&2; cat "$LOG" >&2; exit 1
}

echo "PASS: max20037-sdp (off-by-default, USB-storage guards, 0x0c+VBUS cycle, pcbver=5 7-0033 bound-driver priority, 0x4c phone-charging auto-restore)"
