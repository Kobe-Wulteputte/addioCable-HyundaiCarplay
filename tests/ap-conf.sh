#!/bin/sh
# tests/ap-conf.sh - wpa_supplicant 2.5 (the version in the car) refuses the whole file for one option it does
# not know at that place, and then there is no Wi-Fi for the phone at all. Every configuration the bridge
# writes may therefore only have known options, and each on the right side of network={}.
# With WPA_SUPPLICANT=/path/to/wpa_supplicant the files are also read by the real program (Linux).
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=${1:-$ROOT/templates/iap2_bridge.sh.in}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

OM=$TMP/om; R=$TMP/run; B=$TMP/b; USB_WIFI=$TMP/none; LOG=$TMP/log
WPA_CTRL=$R/ctrl; OWNER_AP_CONF=$TMP/owner.conf; BOOTAP=$OM/iap2/boot-ap.conf
DEFAULT_SSID=Hyundai-CarPlay; SSID=Hyundai-CarPlay; PSK=TestPass-12345; AP_COUNTRY=DK
VBT_CONF=$TMP/VBTConfig.json; WLAN_ADDR_FILE=$TMP/wlan0_address
mkdir -p "$OM/iap2" "$R" "$B"
echo '{"Default Device Name": "Elantra", "Device Name": "", "Device Address": "02:00:00:11:22:33"}' > "$VBT_CONF"
echo 02:00:00:44:55:66 > "$WLAN_ADDR_FILE"
for fn in vbt_name vbt_custom_name vbt_model_ssid refresh_vbt_name p2p_disabled_wanted band_24_wanted eu_unit_detected no_vht_wanted \
          ht40_only_wanted ap_idle_opt ap_route_tune ap_conf_plain ap_start cpie_wanted cpie_str_hex carplay_ie_meta carplay_ie_subtlvs \
          carplay_ap_vendor_elems vehicular_ie_wanted mode_of cpie_plain mac_hex conf_24 conf_5 wireless_mode ap_up_saved trial_read trial_write band_note try_5g_again; do
    FN="$fn" awk 'index($0, ENVIRON["FN"] "(){") == 1 { on = 1 } on { print } on && /}[[:space:]]*$/ && (/^}/ || index($0, ENVIRON["FN"] "(){") == 1) { exit }' "$SRC"
done | sed "s|/usr/sbin/wpa_supplicant|$TMP/wpa|" > "$TMP/fns.sh"
L() { :; }; R_() { :; }; usb_mounts() { :; }; ap_pids() { :; }; ip() { :; }; wl() { echo ok; }
wait_ap() { return 0; }; ap_brief() { :; }; apply_wl_ap_pre() { :; }
. "$TMP/fns.sh"
# stands in for wpa_supplicant: like the real one it refuses a file with a line it does not know
cat > "$TMP/wpa" <<'EOS'
#!/bin/sh
for a; do f=$a; done
echo "$f" >> "${0%/*}/started"
! grep -q '^new_option=' "$f" || { echo "Line 1: unknown global field 'new_option=1'."; exit 255; }
EOS
chmod +x "$TMP/wpa"

real_check() {   # real_check <what> <file>
    if [ -n "${WPA_SUPPLICANT:-}" ]; then
        # The interface does not exist: the file is read first, so only its errors count
        timeout 5 "$WPA_SUPPLICANT" -D wired -i nosuchif0 -c "$2" > "$TMP/wpa.out" 2>&1 || :
        ! grep -E '^Line |Failed to read or parse' "$TMP/wpa.out" || fail "$1: refused by wpa_supplicant"
    fi
}
n=0
check() {   # check <what> <file>
    n=$((n + 1))
    bad=$(awk '
        /^[[:space:]]*(#|$)/ { next }
        /^network=\{/ { net = 1; next }
        /^\}/ { net = 0; next }
        { k = $0; sub(/^[[:space:]]*/, "", k); sub(/=.*/, "", k) }
        !net && k !~ /^(country|ctrl_interface|ap_scan|p2p_disabled|ap_vendor_elements|p2p_go_ht40|p2p_go_vht)$/ { print "outside network={}: " k }
        net && k !~ /^(ssid|mode|frequency|scan_freq|key_mgmt|proto|pairwise|group|psk|ap_max_inactivity)$/ { print "in network={}: " k }' "$2")
    [ -z "$bad" ] || fail "$1: $bad"
    [ "$(grep -c '^    ap_max_inactivity=86400$' "$2")" = 1 ] || fail "$1: ap_max_inactivity is not in network={} once"
    real_check "$1" "$2"
}
for mode in both aa; do
    echo "mode=$mode" > "$OM/iap2/mode.conf"
    rm -f "$OWNER_AP_CONF"
    check "2.4 GHz, $mode" "$(conf_24)"
    check "5 GHz, $mode" "$(conf_5 5745 owner)"
    # saved by a version that wrote no such option, by v1.2.60 (wrong place) and by this one
    c=$(conf_5 5745 owner); grep -v ap_max_inactivity "$c" > "$TMP/old"
    cp "$TMP/old" "$BOOTAP"; ap_up_saved; check "saved, old, $mode" "$R/5g-wpa_ap.conf"
    { echo ap_max_inactivity=86400; cat "$TMP/old"; } > "$BOOTAP"; ap_up_saved; check "saved by v1.2.60, $mode" "$R/5g-wpa_ap.conf"
    cp "$R/5g-wpa_ap.conf" "$BOOTAP"; ap_up_saved; check "saved again, $mode" "$R/5g-wpa_ap.conf"
    check "5 GHz alt, $mode" "$(conf_5 5180 alt)"
    printf 'ctrl_interface=/x\nap_scan=2\nnetwork={\n    ssid="Own"\n    mode=2\n    frequency=2437\n    key_mgmt=WPA-PSK\n    proto=RSN\n    pairwise=CCMP\n    psk="TestPass-12345"\n}\n' > "$OWNER_AP_CONF"
    check "owner's file, 2.4 GHz, $mode" "$(conf_24)"
    check "owner's file, 5 GHz, $mode" "$(conf_5 5745 owner)"
done
# A config that is refused: the hotspot starts without the extras, with the same name, password and channel
c=$(conf_5 5745 owner); echo "$c" > "$R/ap_conf"
: > "$TMP/started"; ap_start > /dev/null
[ "$(cat "$TMP/started")" = "$c" ] || fail "a good config is not started exactly once: $(cat "$TMP/started")"
{ echo new_option=1; cat "$c"; } > "$TMP/bad" && mv "$TMP/bad" "$c"
: > "$TMP/started"; ap_start > "$TMP/out"
[ "$(tail -n 1 "$TMP/started")" = "$R/plain-wpa_ap.conf" ] || fail "no second try with a plain config"
grep -q 'unknown global field' "$TMP/out" || fail "the reason is not in the log"
[ "$(cat "$R/ap_conf")" = "$c" ] || fail "the plain config became the chosen one"
for k in ssid psk frequency mode key_mgmt; do
    [ "$(grep "^    $k=" "$c")" = "$(grep "^    $k=" "$R/plain-wpa_ap.conf")" ] || fail "plain config: $k differs"
done
! grep -E 'new_option|vendor|p2p|inactivity' "$R/plain-wpa_ap.conf" || fail "the plain config still has extras"
real_check "plain" "$R/plain-wpa_ap.conf"
# Top-level preamble: usb_mounts must be defined BEFORE refresh_vbt_name runs at startup (zero stderr, honors USB iap2_model_ssid)
awk '/^MOUNTS=/{print; next} index($0, "usb_mounts(){") == 1 {u=1} u{print; if ($0 == "}") u=0; next} /^SSID=/{on=1} on{print} on && $0 == "refresh_vbt_name" {exit}' "$SRC" > "$TMP/preamble.sh"
awk 'index($0, "usb_mounts(){") == 1 {u=NR} $0 == "refresh_vbt_name" {exit !(u && u < NR)}' "$SRC" || fail "usb_mounts must be defined before top-level refresh_vbt_name"
printf '/dev/sda1 /media/usb/test vfat rw 0 0\n' > "$TMP/pre_mounts"
(
    OM=$TMP/om; IAP2_VBT_CONF=$TMP/pre_vbt.json; MOUNTS=$TMP/pre_mounts
    printf '{"Default Device Name": "Elantra", "Device Name": "My Custom"}\n' > "$IAP2_VBT_CONF"
    # Test zero stderr on real preamble without pre-stubbing usb_mounts
    . "$TMP/preamble.sh"
    [ "$SSID" = "My Custom" ] || exit 2
    [ "$(usb_mounts)" = "/media/usb/test" ] || exit 3
    [ "$(vbt_model_ssid "Tucson")" = "Tucson-CarPlay" ] || exit 4
) 2>"$TMP/pre.err" || fail "preamble failed (rc=$?, stderr=$(cat "$TMP/pre.err"))"
[ ! -s "$TMP/pre.err" ] || fail "preamble emitted stderr: $(cat "$TMP/pre.err")"
# ap_brief: captures iw once and logs iw_mhz when iw reports a channel (e.g. wedged 88x2bu), omits when absent (bcmdhd)
awk '/^ap_brief\(\)\{/{on=1} on{print} on && /^\}/{exit}' "$SRC" > "$TMP/ap_brief.sh"
(
    . "$TMP/ap_brief.sh"
    wpa_st() { printf 'mode=AP\nwpa_state=COMPLETED\nssid=EV6-CarPlay\nfreq=5180\n'; }
    ap_ssid() { echo "EV6-CarPlay"; }
    ap_chan() { echo "36"; }
    iw() {
        printf 'x\n' >> "$TMP/iw.calls"
        printf 'Interface wlan0\n\ttype AP\n\tchannel 1 (2412 MHz), width: 20 MHz, center1: 2412 MHz\n'
    }
    : > "$TMP/iw.calls"
    out=$(ap_brief)
    [ "$(wc -l < "$TMP/iw.calls" | tr -d ' ')" = "1" ] || exit 10
    case "$out" in *"ch=36 iw=AP iw_mhz=2412"*) ;; *) echo "got: $out" >&2; exit 11 ;; esac
    iw() { printf 'Interface wlan0\n\ttype AP\n'; }
    out2=$(ap_brief)
    case "$out2" in *"ch=36 iw=AP") ;; *) echo "got2: $out2" >&2; exit 12 ;; esac
    case "$out2" in *iw_mhz=*) echo "unexpected iw_mhz: $out2" >&2; exit 13 ;; esac
) || fail "ap_brief iw_mhz check failed (rc=$?)"
# One start without 5 GHz does not mean 2.4 GHz for good: two more tries, unless 2.4 GHz is what is wanted.
sync() { :; }
rm -f "$OM/iap2/band_24" "$BOOTAP".*
again() { if ap_up_saved; then echo saved; else echo looks; fi; }
two4() { printf 'network={\n    frequency=2437\n}\n' > "$BOOTAP"; }
two4; FELL_24=""; band_note
[ "$(again)" = saved ] || fail "2.4 GHz by choice (band=2.4 on the stick) is looked at again"
FELL_24=1; band_note
[ "$(again) $(again) $(again) $(again)" = "looks looks saved saved" ] || fail "after a fallback"
band_note; [ "$(again)" = saved ] || fail "a new fallback starts the tries again"
printf 'network={\n    frequency=5180\n}\n' > "$BOOTAP"; band_note
[ ! -f "$BOOTAP.fell24" ] || fail "5 GHz works again: the note stays"
two4; band_note; : > "$OM/iap2/band_24"
[ "$(again)" = saved ] || fail "band_24"
rm -f "$OM/iap2/band_24"; FELL_24=""
# EU automatic 5 GHz default is 20 MHz (no_vht, strips p2p_go_ht40 + p2p_go_vht, adds scan_freq);
# explicit ht40 selects 40 MHz VHT, and vht80 selects 80 MHz VHT80 (overriding any stale no_vht flag).
(
    IAP2_EU_RADIO=$TMP/AppEURadio; IAP2_EU_BT=$TMP/no_bt; IAP2_ETC_VER=$TMP/no_ver
    : > "$IAP2_EU_RADIO"
    rm -f "$OM/iap2/no_vht" "$OM/iap2/ht40" "$OM/iap2/vht80" "$OWNER_AP_CONF"
    no_vht_wanted && ! ht40_only_wanted || exit 20
    c=$(conf_5 5745 owner)
    ! grep -qE '^p2p_go_(ht40|vht)=1$' "$c" || exit 21
    grep -qx '    scan_freq=5745' "$c" || exit 22
    # Saved boot-ap.conf with older VHT lines gets stripped to 20 MHz on EU default while keeping scan_freq
    printf 'country=DK\np2p_go_ht40=1\np2p_go_vht=1\nnetwork={\n    ssid="IONIQ6-CarPlay"\n    mode=2\n    frequency=5745\n    key_mgmt=WPA-PSK\n    proto=RSN\n    pairwise=CCMP\n    psk="TestPass-12345"\n}\n' > "$BOOTAP"
    ap_up_saved || exit 23
    ! grep -qE '^p2p_go_(ht40|vht)=1$' "$R/5g-wpa_ap.conf" || exit 24
    grep -qx '    scan_freq=5745' "$R/5g-wpa_ap.conf" || exit 25
    # Explicit no_vht selects 20 MHz and strips p2p_go_ht40/p2p_go_vht
    : > "$OM/iap2/no_vht"
    no_vht_wanted && ! ht40_only_wanted || exit 26
    c20=$(conf_5 5745 owner)
    ! grep -qE '^p2p_go_(ht40|vht)=1$' "$c20" || exit 27
    # Explicit ht40 / vht80 take precedence over EU default and stale no_vht
    : > "$OM/iap2/ht40"
    ! no_vht_wanted && ht40_only_wanted || exit 28
    c40=$(conf_5 5745 owner)
    grep -qx 'p2p_go_ht40=1' "$c40" && grep -qx 'p2p_go_vht=1' "$c40" || exit 29
    rm -f "$OM/iap2/ht40"; : > "$OM/iap2/vht80"
    ! no_vht_wanted && ! ht40_only_wanted || exit 30
    c80=$(conf_5 5745 owner)
    grep -qx 'p2p_go_ht40=1' "$c80" && grep -qx 'p2p_go_vht=1' "$c80" || exit 31
    # Non-EU automatic default stays VHT80
    rm -f "$OM/iap2/vht80" "$OM/iap2/no_vht" "$IAP2_EU_RADIO"
    ! no_vht_wanted && ! ht40_only_wanted || exit 32
    # Route tuning sets rto_min 80ms and ssthresh 64 on 10.42.0.0/24
    ip() { echo "ip $*" >> "$TMP/ip.calls"; }
    : > "$TMP/ip.calls"
    ap_route_tune
    grep -qx 'ip route replace 10.42.0.0/24 dev wlan0 proto kernel scope link src 10.42.0.1 rto_min 80ms ssthresh 64' "$TMP/ip.calls" || exit 33
) || fail "EU 20 MHz default / scan_freq / route tuning failed (rc=$?)"
# ap_up says so in both places where it gives up on 5 GHz
[ "$(grep -c 'FELL_24=1; ' "$SRC")" = 2 ] || fail "FELL_24 is not set twice"
echo "ap-conf: ok ($n configurations)"
