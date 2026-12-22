#!/bin/sh
# Offline interface check. Do not start a Bluetooth service or claim a profile.
set -u
root=${1:-}
[ -f "$root/ev6-profile/SHA256SUMS" ] || root=$(dirname "$0")
cd "$root/ev6-profile" || exit 1
log=../EV6-PROFILE.log
if [ -f "$log" ]; then mv -f "$log" ../EV6-PROFILE.previous.log || exit 1; fi
exec > "$log" 2>&1
scratch=
finish(){
    [ -z "$scratch" ] || { rm -f "$scratch/profile-check"; rmdir "$scratch"; }
    echo "probe_complete=1"
    sync
}
trap finish EXIT
trap 'exit 1' HUP INT TERM
stop(){ echo "STOP: $*"; exit 1; }
echo "EV6 Bluetooth profile API check v1"
[ "$(uname -m)" = x86_64 ] && [ "$(uname -r)" = 4.1.27-abl ] || stop "unexpected kernel"
sha256sum -c SHA256SUMS || stop "package integrity"
. ./ndg63.sh
identity=$(ndg63_verify) || stop "unexpected Bluetooth daemon"
echo "vbtd63_fingerprint=verified"
scratch=$(mktemp -d /tmp/ev6-profile.XXXXXX) || stop "temporary directory"
cp profile-check "$scratch/profile-check" && chmod 700 "$scratch/profile-check" || stop "temporary copy"
unset DBUS_SYSTEM_BUS_ADDRESS
for pass in 1 2; do
    echo "sample=$pass"
    [ "$(ndg63_identity)" = "$identity" ] || stop "Bluetooth changed before sample"
    "$scratch/profile-check" "${identity%:*}" || stop "diagnostic execution failed"
    [ "$(ndg63_identity)" = "$identity" ] || stop "Bluetooth changed during sample"
    [ "$pass" = 2 ] || sleep 5
done
echo "vbtd63_unchanged=1"
