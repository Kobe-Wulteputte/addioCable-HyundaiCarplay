#!/bin/sh
# Exercise real PID and argv checks against a disposable proc tree.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed 's|/proc/|proc/|g' scripts/usb-projection.sh > "$tmp/coordinator"
cd "$tmp"
OM=om USB_WIFI=radio R=run B=/rw_data/om/b
. ./coordinator
mkdir -p run proc/123
refuse(){ if "$@"; then echo "unexpected success: $*"; exit 1; fi; }
refuse usb_worker_alive pid run
echo 123 > run/pid
refuse usb_worker_alive pid run
ln -s "$B/iap2bt" proc/123/exe
printf '%s\000' "$B/iap2bt" dhcpd test.conf > proc/123/cmdline
refuse usb_worker_alive pid run
usb_worker_alive pid dhcpd
printf '%s\000' "$B/iap2bt" run test.conf > proc/123/cmdline
usb_worker_alive pid run
refuse usb_worker_alive pid dhcpd
rm proc/123/exe
ln -s /unrelated/iap2bt proc/123/exe
refuse usb_worker_alive pid run
echo '123/../123' > run/pid
refuse usb_worker_alive pid run
echo 'USB worker identity checks passed'
