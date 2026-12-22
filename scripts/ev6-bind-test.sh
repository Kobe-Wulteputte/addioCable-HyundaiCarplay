#!/bin/sh
# One parked EV6 test. No deploy branch, Bluetooth changes or AP configuration.
set -u
root=${1:-}
[ -f "$root/ev6-test/SHA256SUMS" ] || root=$(dirname "$0")
cd "$root/ev6-test" || exit 1
log=../EV6-BIND.log
if [ -f "$log" ]; then mv -f "$log" ../EV6-BIND.previous.log || exit 1; fi
exec > "$log" 2>&1
scratch=
finish(){
    [ -z "$scratch" ] || { rm -f "$scratch/iap2bt"; rmdir "$scratch"; }
    echo "probe_complete=1"
    sync
}
trap finish EXIT
trap 'exit 1' HUP INT TERM
stop(){ echo "STOP: $*"; exit 1; }
echo "EV6 driver binding and Bluetooth discovery"
echo "kernel=$(uname -mr)"
[ "$(id -u)" = 0 ] || stop "root required"
sha256sum -c SHA256SUMS || stop "package integrity"
. ./ndg63.sh
identity=$(ndg63_identity) || stop "no unique active vbtd-63 process"
sum=$(sha256sum "/proc/${identity%:*}/exe") || stop "running Bluetooth image unreadable"
echo "vbtd63_sha256=${sum%% *}"
[ "$(ndg63_verify)" = "$identity" ] || stop "vbtd-63 identity or hash mismatch"
echo "vbtd63_fingerprint=verified"
sum=$(sha256sum /app/lib/libCarPlayAppFramework.so) || stop "framework unreadable"
[ "${sum%% *}" = e3603e6b0744cf07724cc5cc79ea01ea3d9207d7eaf37c544c7ce26536ecd7a2 ] || stop "framework mismatch"
sleep 5
[ "$(ndg63_identity)" = "$identity" ] || stop "Bluetooth restarted"
echo "vbtd63_stable=1"
if ndg63_ready "$identity"; then echo "ndg_provider=ready"; else echo "ndg_provider=absent_or_busy"; fi
scratch=$(mktemp -d /tmp/ev6-check.XXXXXX) || stop "temporary directory"
if cp iap2bt "$scratch/iap2bt" && chmod 700 "$scratch/iap2bt" &&
    "$scratch/iap2bt" adapter-check "${identity%:*}"; then
    echo "adapter_check=passed"
else
    echo "adapter_check=unconfirmed"
fi
[ "$(ndg63_identity)" = "$identity" ] || stop "Bluetooth changed during discovery"
[ ! -e /run/ndg_projection_ap ] && [ ! -e /run/iap2bt/pid ] || stop "projection already active"
sh ./usb-wifi.sh bind-test || stop "driver binding failed or no supported T3U"
echo "wlan0_binding=verified"
[ "$(ndg63_identity)" = "$identity" ] || stop "Bluetooth changed during binding"
echo "vbtd63_unchanged=1"
