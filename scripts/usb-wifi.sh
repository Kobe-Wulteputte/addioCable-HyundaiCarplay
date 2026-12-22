#!/bin/sh
# Run in a separate shell to isolate the NDG loader's globals.
set -u
base=$(dirname "$0")
sys=/sys
fail(){ echo "USB Wi-Fi: $*" >&2; exit 1; }

# Never compete with a built-in radio, even before its driver starts.
for d in "$sys"/bus/pci/devices/*; do
    [ -r "$d/vendor" ] && [ -r "$d/class" ] || continue
    case "$(cat "$d/vendor"):$(cat "$d/class")" in
        0x14e4:0x0280*) fail "native PCIe radio present" ;;
    esac
done
for d in "$sys"/bus/sdio/devices/*; do
    [ -r "$d/vendor" ] || continue
    [ "$(cat "$d/vendor")" != 0x02d0 ] || fail "native SDIO radio present"
done
. "$base/_car_load.sh"
usb_wifi_present "$base" || fail "need x86_64 4.1.27-abl and exactly one supported adapter"
if [ -e "$sys/class/net/wlan0" ]; then
    bound_radio "$sys" "$_uw_id" "$_uw_driver" || fail "wlan0 belongs to another device"
fi
case "$_uw_module" in
    rt2800usb) files="firmware/rt2870.bin drivers/crc-ccitt.ko drivers/mac80211.ko
        drivers/rt2x00lib.ko drivers/rt2x00usb.ko drivers/rt2800lib.ko drivers/rt2800usb.ko" ;;
    8821au|88x2bu|8851bu) files="drivers/$_uw_module.ko" ;;
    *) fail "unsupported module" ;;
esac
case "$1" in
    present) exit 0 ;;
    bound) [ -e "$sys/class/net/wlan0" ] || exit 1 ;;
    check|stage)
        _uw_verify "$base" $files || fail "driver integrity check failed"
        echo "USB Wi-Fi: verified $_uw_id $_uw_module"
        [ "$1" = stage ] || exit 0
        # Copy only fixed filenames. Do not copy arbitrary contents from the stick.
        mkdir -p "$2/drivers" "$2/etc" "$2/firmware" || exit 1
        for f in usb-wifi.sh usb-projection.sh radio.sh _car_load.sh etc/usb-wifi etc/SHA256SUMS $files; do
            cp "$base/$f" "$2/$f" || exit 1
        done
        _uw_verify "$2" $files || fail "staged driver integrity check failed" ;;
    bind-test)
        [ "$_uw_id:$_uw_module" = 2357:012d:88x2bu ] || fail "requires Archer T3U v1"
        _uw_verify "$base" drivers/88x2bu.ko || fail "driver integrity check failed"
        if [ ! -e "$sys/class/net/wlan0" ]; then
            grep -q '^cfg80211 ' /proc/modules || modprobe cfg80211 2>/dev/null || :
            _uw_insert "$base" 88x2bu || fail "88x2bu insertion failed"
        fi
        left=15
        until bound_radio "$sys" "$_uw_id" "$_uw_driver" 2>/dev/null; do
            [ "$left" -gt 0 ] || fail "wlan0 binding timed out"
            sleep 1
            left=$((left - 1))
        done
        echo "USB Wi-Fi: 2357:012d rtl88x2bu bound to wlan0" ;;
    load)
        usb_wifi_load "$base" "$2" || fail "driver load or binding failed"
        if [ "$_uw_module" = rt2800usb ]; then
            usb_wifi_ralink_up "$base" || fail "firmware activation failed"
        fi ;;
    *) exit 2 ;;
esac
