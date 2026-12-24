#!/bin/sh
# usb_wifi_failed: when a connected adapter did not start, log it and show one pop-up per boot
# (IONIQ Tools' pop-up when installed); stay silent when no adapter is connected.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/usb-wifi" "$tmp/run" "$tmp/om" "$tmp/ioniqapp/bin"
awk '/^usb_wifi_failed\(\)\{/ {f=1} f {print} f && /^\}/ {f=0}' templates/iap2_bridge.sh.in |
    sed "s|/rw_data/ioniqapp/bin/ioniq-popup.sh|$tmp/ioniqapp/bin/ioniq-popup.sh|g" > "$tmp/fn.sh"
grep -q '^usb_wifi_failed' "$tmp/fn.sh"
cat > "$tmp/usb-wifi/usb-wifi.sh" <<EOF
case "\$1" in present) test -f "$tmp/adapter" ;; *) exit 2 ;; esac
EOF
cat > "$tmp/ioniqapp/bin/ioniq-popup.sh" <<EOF
echo "popup: \$1 | \$2" >> "$tmp/popups"
EOF
chmod +x "$tmp/ioniqapp/bin/ioniq-popup.sh"
run(){
    USB_WIFI="$tmp/usb-wifi" R="$tmp/run" OM="$tmp/om" sh -c "L(){ echo \"\$*\" >> '$tmp/log'; }; . '$tmp/fn.sh'; usb_wifi_failed"
    sleep 1
}
# No adapter: nothing logged, no pop-up.
run
[ ! -e "$tmp/log" ] && [ ! -e "$tmp/popups" ]
# Adapter connected but not started: one log line and one pop-up.
touch "$tmp/adapter"
run
grep -q 'did not start' "$tmp/log"
[ "$(grep -c 'Wi-Fi adapter did not start' "$tmp/popups")" -eq 1 ]
grep -q 'USB hub' "$tmp/popups"
# Again in the same boot: logged, but no second pop-up.
run
[ "$(grep -c 'did not start' "$tmp/log")" -eq 2 ]
[ "$(grep -c 'Wi-Fi adapter did not start' "$tmp/popups")" -eq 1 ]
# ap_on_air rejects a wedged USB chip whose iw channel (2412 MHz) disagrees with wpa_cli freq=5180.
awk '/^ap_on_air\(\)\{/ {f=1} f {print} f && /^\}/ {f=0}' templates/iap2_bridge.sh.in > "$tmp/ap_fn.sh"
grep -q '^ap_on_air' "$tmp/ap_fn.sh"
USB_WIFI="$tmp/usb-wifi" sh -c '
  wpa_st(){ printf "mode=AP\nwpa_state=COMPLETED\nfreq=5180\n"; }
  iw(){ printf "Interface wlan0\n\ttype AP\n\tchannel 36 (5180 MHz), width: 20 MHz\n"; }
  . "'"$tmp/ap_fn.sh"'"
  ap_on_air
'
if USB_WIFI="$tmp/usb-wifi" sh -c '
  wpa_st(){ printf "mode=AP\nwpa_state=COMPLETED\nfreq=5180\n"; }
  iw(){ printf "Interface wlan0\n\ttype AP\n\tchannel 1 (2412 MHz), width: 20 MHz\n"; }
  . "'"$tmp/ap_fn.sh"'"
  ap_on_air
'; then
    echo "ap_on_air accepted mismatched USB Wi-Fi frequency" >&2
    exit 1
fi
echo "USB adapter failure message checks passed"
