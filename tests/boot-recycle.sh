#!/bin/sh
# tests/boot-recycle.sh — regression tests for Kia EV6 + FastBoot multi-stage AppProjection
# SIGTERM recycles during startup (#56) and independent hudshim.trial reset.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

OM="$TMP/om"
R="$TMP/run"
mkdir -p "$OM/iap2" "$R"
LOG="$TMP/boot.log"
CPAACLOG="$R/cpaac.log"
: > "$LOG"
: > "$CPAACLOG"

L() { echo "$*" >> "$LOG"; }

# Extract hudshim_wait and boot_check directly from templates/iap2_bridge.sh.in so tests always
# exercise the exact shipped shell logic.
awk '/^hudshim_wait\(\)\{/,/^}/' "$ROOT/templates/iap2_bridge.sh.in" > "$TMP/funcs.sh"
awk '/^boot_check\(\)\{/,/^}/' "$ROOT/templates/iap2_bridge.sh.in" >> "$TMP/funcs.sh"
. "$TMP/funcs.sh"

# --- Test 1: hudshim_wait resets hudshim.trial immediately when micommanager maps libhudshim ---
echo 1 > "$OM/iap2/hudshim.trial"
HUDSHIM_REAL="libdlt.real.so"
sleep() { :; }
mm_pid() { echo "2804"; }
unbind_dlt() { :; }
# Override /proc/$p/maps lookup via a temporary grep wrapper
REAL_GREP=$(command -v grep)
grep() {
	case "$*" in
		*"/proc/2804/maps"*) return 0 ;;
		*) "$REAL_GREP" "$@" ;;
	esac
}
hudshim_wait
unset -f grep
[ "$(cat "$OM/iap2/hudshim.trial")" = "0" ] || { echo "FAIL: hudshim_wait did not reset hudshim.trial"; exit 1; }
"$REAL_GREP" -q "hudshim early: ON - micommanager_userspace pid 2804 mapped the shim (bind removed, trial reset" "$LOG" || {
	echo "FAIL: expected hudshim early reset log line"; cat "$LOG"; exit 1
}

# --- Test 2: boot_check survives 3 consecutive AppProjection SIGTERM recycles (Kia EV6 + FastBoot) ---
: > "$LOG"
STAGE_FILE="$TMP/stage"
echo 0 > "$STAGE_FILE"
echo "6001" > "$TMP/cur_pid"
echo "loaded into pid 6001 " > "$CPAACLOG"

fw_bound() { return 0; }
vbtd_patched() { return 0; }
restart_ap() { return 0; }
pidof() { cat "$TMP/cur_pid"; }
shim_pid() {
	q=$(cat "$TMP/cur_pid")
	[ -n "$q" ] && "$REAL_GREP" -q "loaded into pid $q " "$CPAACLOG" && { echo "$q"; return 0; }
	return 1
}
# Simulate 3 SIGTERM recycles across the first 3 settle checks (6001 -> 6054 -> 6628 -> 6773),
# then pid 6773 stays alive on the 4th settle check.
sleep() {
	if [ "$1" = "5" ]; then
		st=$(cat "$STAGE_FILE")
		st=$((st + 1))
		echo "$st" > "$STAGE_FILE"
		case "$st" in
			1) echo "6054" > "$TMP/cur_pid"; echo "loaded into pid 6054 " >> "$CPAACLOG" ;;
			2) echo "6628" > "$TMP/cur_pid"; echo "loaded into pid 6628 " >> "$CPAACLOG" ;;
			3) echo "6773" > "$TMP/cur_pid"; echo "loaded into pid 6773 " >> "$CPAACLOG" ;;
			*) ;; # 6773 stays alive!
		esac
	fi
}
kill() {
	# `kill -0 <pid>` succeeds only if <pid> is still the active AppProjection PID
	[ "$1" = "-0" ] && [ "$2" = "$(cat "$TMP/cur_pid")" ]
}

if ! boot_check; then
	echo "FAIL: boot_check failed on 3-stage AppProjection recycle sequence"
	cat "$LOG"
	exit 1
fi
"$REAL_GREP" -q "recycled during boot settle (#3)" "$LOG" || { echo "FAIL: missing #3 recycle log"; cat "$LOG"; exit 1; }
"$REAL_GREP" -q "media audio fix: ON - AppProjection pid 6773 runs with libcpaac.so" "$LOG" || {
	echo "FAIL: pid 6773 not confirmed ON"; cat "$LOG"; exit 1
}

# --- Test 3: genuine >=4 crash loop where AppProjection dies and does NOT respawn still fails closed ---
: > "$LOG"
echo 0 > "$STAGE_FILE"
echo "7001" > "$TMP/cur_pid"
echo "loaded into pid 7001 " > "$CPAACLOG"
sleep() {
	if [ "$1" = "5" ]; then
		st=$(cat "$STAGE_FILE")
		st=$((st + 1))
		echo "$st" > "$STAGE_FILE"
		case "$st" in
			1) echo "7002" > "$TMP/cur_pid"; echo "loaded into pid 7002 " >> "$CPAACLOG" ;;
			2) echo "7003" > "$TMP/cur_pid"; echo "loaded into pid 7003 " >> "$CPAACLOG" ;;
			3) echo "7004" > "$TMP/cur_pid"; echo "loaded into pid 7004 " >> "$CPAACLOG" ;;
			4) echo "" > "$TMP/cur_pid" ;; # dies permanently on 4th recycle
		esac
	fi
}
if boot_check; then
	echo "FAIL: boot_check should fail closed when AppProjection dies permanently after 4 recycles"
	cat "$LOG"
	exit 1
fi

echo "boot-recycle: PASS"
