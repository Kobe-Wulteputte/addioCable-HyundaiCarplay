#!/bin/sh
# Standalone USB payload. Only the result on the stick is written.
set -u
root=${1:-}
[ -f "$root/iap2/usb-wifi/usb-wifi.sh" ] || root=$(dirname "$0")
[ -f "$root/iap2/usb-wifi/usb-wifi.sh" ] || exit 1
{
    echo "Kernel: $(uname -mr)"
    echo "Bluetooth target: $(readlink -f /tmp/vbtd 2>/dev/null)"
    sh "$root/iap2/usb-wifi/usb-wifi.sh" check || echo "USB Wi-Fi check failed"
    echo "Installer compatibility (read only)"
    sh "$root/scripts/preflight.sh" || echo "Installation refused"
    echo "probe_complete=1"
} > "$root/USB-WIFI.log" 2>&1
sync 2>/dev/null || true
[ -f "$root/USB-WIFI.log" ] && dd if=/dev/null of="$root/USB-WIFI.log" conv=notrunc,fsync >/dev/null 2>&1 || true
sync 2>/dev/null || true
