#!/bin/sh
# tests/ap-late.sh - the hotspot went away and came back only after the keeper had stopped waiting for it: the phone
# still gets the firewall, the address and the credentials, and iap2bt the marker without which it never dials.
# Runs ap_keeper from the template with stand-ins for the car's tools.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=${1:-$ROOT/templates/iap2_bridge.sh.in}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*"; cat "$TMP/log" 2>/dev/null; exit 1; }
for f in ap_back ap_keeper; do
	awk -v n="$f" 'index($0, n "(){") == 1 { on = 1 } on { print } on && /^}/ { exit }' "$SRC"
done > "$TMP/fns.sh"
sed "s|/proc/net/if_inet6|$TMP/if_inet6|" "$TMP/fns.sh" > "$TMP/fns.new"; mv "$TMP/fns.new" "$TMP/fns.sh"; : > "$TMP/if_inet6"

R=$TMP/run; CONF=$TMP/conf; APLOG=$TMP/log; BLOG=$TMP/blog; LOG=$APLOG; USB_WIFI=$TMP/none
mkdir -p "$R"
L() { echo "$*" >> "$TMP/log"; }
for f in cap_log ultra_repair_hint sta_pids evict_oem_wifi ap_brief radio_report chanim_apply; do eval "$f() { :; }"; done
for f in ap_fw_up ensure_ll6 dhcp_up ap_creds write_aa_env ap_start; do eval "$f() { echo $f >> \"\$TMP/calls\"; }"; done
ap_ready_set() { echo ready >> "$TMP/calls"; : > "$R/ap.ready"; }
proj_streaming() { [ -e "$TMP/streaming" ]; }; ap_link_fast_ok() { return 0; }; usb_radio_changed() { return 1; }; dhcp_listening() { return 0; }
bootrun_running() { [ -e "$TMP/booting" ]; }; ll6_ready() { [ ! -e "$TMP/no-ll6" ]; }
ap_on_air() { [ -e "$TMP/air" ]; }; wait_ap() { [ -e "$TMP/air" ]; }
. "$TMP/fns.sh"
set +e	# like the script itself

keeper() { # <rounds> <what happens at the start of round $round>
	: > "$TMP/calls"; : > "$TMP/log"; echo "$R/wpa_ap.conf" > "$R/ap_conf"
	( round=0; sleep() { round=$((round + 1)); [ "$round" -le "$rounds" ] || exit 0; eval "$what"; }; rounds=$1; what=$2; ap_keeper )
}
calls() { tr '\n' ' ' < "$TMP/calls"; }
all="ap_fw_up ensure_ll6 dhcp_up ap_creds write_aa_env ready "

echo ssid=x > "$CONF"; : > "$TMP/air"; : > "$R/ap.ready"
keeper 5 :
[ -z "$(calls)" ] || fail "a hotspot that works is left alone: $(calls)"

# away in round 2, and back in time
keeper 5 'case $round in 2) rm -f "$TMP/air"; ap_start() { echo ap_start >> "$TMP/calls"; : > "$TMP/air"; } ;; esac'
[ "$(calls)" = "ap_start $all" ] && [ -e "$R/ap.ready" ] || fail "back in time: $(calls)"

# away in round 2, not back while the keeper waits, on air in round 3: everything once, not every 5 s
keeper 6 'case $round in 2) rm -f "$TMP/air" ;; 3) : > "$TMP/air" ;; esac'
[ "$(calls)" = "ap_start $all" ] && [ -e "$R/ap.ready" ] || fail "back late: $(calls)"

# while something streams, the radio is left alone; the rest is done afterwards
rm -f "$R/ap.ready"; : > "$TMP/streaming"; keeper 3 :
[ -z "$(calls)" ] || fail "during a session: $(calls)"
rm -f "$TMP/streaming"; keeper 3 :
[ "$(calls)" = "$all" ] || fail "after the session: $(calls)"

# while the start at boot is at work, or without a configuration, the marker is not the keeper's
rm -f "$R/ap.ready"; : > "$TMP/booting"; keeper 3 :
[ -z "$(calls)" ] || fail "the start at boot is still at work: $(calls)"
rm -f "$TMP/booting" "$CONF"; keeper 3 :
[ -z "$(calls)" ] || fail "no configuration yet: $(calls)"

# the hotspot works, but its link-local address is gone: without it iap2bt never dials the phone
echo ssid=x > "$CONF"; : > "$R/ap.ready"; : > "$TMP/no-ll6"
keeper 3 'case $round in 2) rm -f "$TMP/no-ll6" ;; esac'
[ "$(calls)" = "ensure_ll6 " ] || fail "address gone once: $(calls)"
: > "$TMP/no-ll6"; keeper 30 :
[ "$(calls)" = "ensure_ll6 ensure_ll6 ensure_ll6 ensure_ll6 ensure_ll6 " ] || fail "address does not come back: $(calls)"
rm -f "$TMP/no-ll6"
echo "ap-late.sh: OK"
