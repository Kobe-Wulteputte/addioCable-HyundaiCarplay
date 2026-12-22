#!/bin/sh
# Foreground bench session only. Never start the radio, receiver or Bluetooth stack.
set -u
cd "$(dirname "$0")" || exit 1
sha256sum -c SHA256SUMS || exit 1
unset DBUS_SYSTEM_BUS_ADDRESS
. ./ndg63.sh
id=$(ndg63_verify) || exit 1
R=/run/iap2bt
B=/rw_data/om/b
USB_WIFI=./radio
USB_LOCK=/run/addio-usb-start
MODE=bench
WMODE=aa
. "$USB_WIFI/usb-projection.sh"
ap_status(){ wpa_cli -p "$R/usb-wpa" -i wlan0 status 2>/dev/null; }
ap_on_air(){ ap_status | awk '/^mode=AP$/{m=1} /^wpa_state=COMPLETED$/{c=1} END{exit !(m&&c)}'; }
ap_chan(){ ap_status | sed -n 's/^freq=\([0-9][0-9]*\)$/\1/p'; }
dhcp_listening(){ awk '$2 ~ /:0043$/{f=1} END{exit !f}' /proc/net/udp; }
ready(){
    [ "$USB_NDG63" = 0 ] && [ ! -e /run/ndg_aa/vbtd_cmd ] &&
        [ "$(ndg63_identity)" = "$id" ] && usb_network_ready &&
        [ -f "$R/aa.ready" ] && [ -S "$R/aa_spp.sock" ]
}
ready || { echo "Bench requires stable Bluetooth, USB AP, DHCP and AA receiver"; exit 1; }
./profile-check "${id%:*}" | grep -Eq '^system=ProfileManager1=true adapters=1 powered=1 unknown=0 owner_is_vbtd=(yes|no) aa_local_uuid=0 uuid_unknown=0$' ||
    { echo "No verified free system BlueZ profile"; exit 1; }
ready || exit 1
./bluez-aa &
worker=$!
trap 'kill "$worker" 2>/dev/null || :; wait "$worker" 2>/dev/null || :' EXIT
trap 'exit 1' INT TERM HUP
while kill -0 "$worker" 2>/dev/null; do
    sleep 1
    ready || { echo "Bench prerequisites lost"; exit 1; }
done
exit 1
