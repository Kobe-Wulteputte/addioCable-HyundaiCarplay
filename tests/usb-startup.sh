#!/bin/sh
# Exercise the USB coordinator without invoking any system services or kernel APIs.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp scripts/usb-projection.sh "$tmp/"
cd "$tmp"
mkdir -p om/iap2/usb-wifi run b
touch om/iap2/autostart iap2bt
echo ready > session
echo 0 > om/iap2/boot.trial
echo saved > om/iap2/boot.conf
sed 's|/tmp/session_appmgr.env|session|g' usb-projection.sh > coordinator
cat > om/iap2/usb-wifi/usb-wifi.sh <<'SH'
case "$1" in
    present|check|bound) test -f adapter ;;
    load) echo load >> events; test -f adapter ;;
esac
SH
cat > run.sh <<'SH'
set -u
OM=om USB_WIFI=om/iap2/usb-wifi USB_LOCK=lock R=run B=b MODE=usbboot USB_WATCH_MAX=60
AP_COUNTRY=DK LOG=log TRIAL=om/iap2/boot.trial VBTD_STOCK_SHA=stock
. ./coordinator
sleep(){
    case "$scenario" in
        late) touch adapter ;;
        # Plugged in after the 30 s fast phase: 30 one-second polls, then 5 s polls.
        very_late) n=$(($(cat sleeps 2>/dev/null || echo 0) + 1)); echo "$n" > sleeps
                   [ "$n" -lt 33 ] || touch adapter ;;
        waiting_unplug) rm -f adapter; touch app ;;
        cancel) touch lock/cancel ;;
        delayed_dhcp) touch listening ;;
    esac
}
vbtd_pid(){ echo 1; }
ap_pid(){ if [ "$scenario" != waiting_unplug ] || [ -e app ]; then echo 2; fi; }
usb_worker_alive(){
    case "$1" in
        dhcpd.pid) [ "$scenario" != foreign_dhcp ] ;;
        pid) [ "$scenario" != dead_bridge ] && grep -q bridge events ;;
    esac
}
sha(){ echo stock; }
select_vbtd_profile(){ :; }
chsmack(){ :; }
refresh_vbt_name(){ :; }
wireless_mode(){ echo "$mode"; }
ap_up(){ echo ap >> events; echo config > run/aa.env; }
ap_on_air(){ [ "$scenario" != no_ap ]; }
ap_chan(){ echo 36; }
ensure_ll6(){ :; }
write_conf(){ :; }
append_extra_boot(){ :; }
dhcp_up(){ echo dhcp >> events; }
dhcp_listening(){ grep -q dhcp events && [ -f listening ]; }
ip(){
    case "$1" in
        -6) [ "$scenario" = no_ipv6 ] || echo 'inet6 fe80::1 scope link' ;;
        *) echo 'inet 10.42.0.1/24' ;;
    esac
}
L(){ echo "$*" >> log; }
make_fifo(){ echo fifo >> events; }
stage_mode(){ :; }
audio_up(){ echo audio >> events; if [ "$scenario" = unplug ]; then rm adapter; fi; }
popup_bind(){ :; }
bt_ui_bind(){ if [ "$scenario" = late_unplug ]; then rm adapter; fi; }
patch_vbtd(){ echo bluetooth >> events; }
restart_vbtd(){ [ "$USB_NDG63" = 0 ] || exit 9; }
vbtd_patched(){ :; }
start_iap2bt(){ echo bridge >> events; }
boot_check(){ :; }
start_ap_keeper(){ echo keeper >> events; }
start_flight_watch(){ :; }
usb_enter usbboot
usb_start
SH
for scenario in missing cancel duplicate late very_late no_ap no_dhcp delayed_dhcp no_ipv6 unplug waiting_unplug foreign_dhcp dead_bridge late_unplug; do
    for mode in carplay aa both; do
        rm -f adapter listening app sleeps om/iap2-usb-watch.log
        echo 0 > om/iap2/boot.trial
        : > events
        case "$scenario" in missing|cancel|late|very_late) ;; *) touch adapter ;; esac
        case "$scenario" in no_dhcp|delayed_dhcp) ;; *) touch listening ;; esac
        [ "$scenario" != duplicate ] || mkdir lock
        rc=0
        scenario=$scenario mode=$mode sh run.sh || rc=$?
        case "$scenario:$mode" in
            duplicate:*) rmdir lock; [ ! -s events ] ;;
            missing:*|cancel:*) [ ! -s events ] && [ "$rc" = 0 ] || exit 1
                grep -q 'waiting for one supported adapter (sees: unknown) at 0s' om/iap2-usb-watch.log
                grep -q 'stopped watching at' om/iap2-usb-watch.log
                [ "$scenario" != missing ] || grep -q 'stopped watching at 60s' om/iap2-usb-watch.log ;;
            very_late:*) grep -q 'supported adapter present at 45s - starting' om/iap2-usb-watch.log
               [ "$rc" = 0 ]
               [ "$(tr '\n' ' ' < events)" = 'load ap dhcp fifo audio bluetooth bridge keeper ' ] ;;
            waiting_unplug:*) [ "$rc" != 0 ] && [ ! -s events ] || exit 1 ;;
            dead_bridge:*) [ "$rc" != 0 ] && grep -q bridge events && ! grep -q keeper events && [ "$(cat om/iap2/boot.trial)" = 1 ] || exit 1
                continue ;;
            foreign_dhcp:*|no_ap:*|no_dhcp:*|no_ipv6:both|no_ipv6:carplay)
                [ "$rc" != 0 ] && ! grep -Eq 'fifo|audio|bluetooth|bridge|keeper' events || exit 1 ;;
            late_unplug:*|unplug:*) [ "$rc" != 0 ] && ! grep -Eq 'bluetooth|bridge|keeper' events || exit 1
                continue ;;
            *) [ "$rc" = 0 ]
               [ "$(tr '\n' ' ' < events)" = 'load ap dhcp fifo audio bluetooth bridge keeper ' ] ;;
        esac
        [ ! -d lock ]
        [ "$(cat om/iap2/boot.trial)" = 0 ]
    done
done
echo 'USB startup ordering checks passed (42 cases)'
# boot (the unit before vbtd.service and the launcher): with the adapter already plugged in, return
# into the fast start-at-boot path (early binds + bootrun); without it, hand over to the watcher.
cat > boot.sh <<'SH'
set -u
OM=om USB_WIFI=om/iap2/usb-wifi USB_LOCK=lock R=run B=b
. ./coordinator
sleep(){ echo tick >> events; }
setsid(){ echo "spawned $*" >> events; }
usb_enter "$1"
echo "returned early=$USB_EARLY" >> events
SH
for case in present absent bootrun wiredboot; do
    : > events; rm -f adapter om/iap2/wiredboot om/iap2-usb-watch.log
    case "$case" in present|bootrun|wiredboot) touch adapter ;; esac
    [ "$case" != wiredboot ] || touch om/iap2/wiredboot
    mode=boot; [ "$case" != bootrun ] || mode=bootrun
    sh boot.sh "$mode"
    sleep 0.3
    case "$case" in
        present) grep -qx 'returned early=1' events && ! grep -q spawned events
                 grep -q 'fast start' om/iap2-usb-watch.log ;;
        absent)  ! grep -q returned events && grep -q 'spawned sh boot.sh usbboot' events
                 [ "$(grep -c tick events)" = 3 ]
                 grep -q 'background watcher takes over' om/iap2-usb-watch.log ;;
        bootrun) grep -qx 'returned early=1' events ;;
        wiredboot) ! grep -q returned events && ! grep -q spawned events ;;
    esac
done
rm -f om/iap2/wiredboot
echo 'USB boot path checks passed (4 cases)'
: > events
echo 0 > om/iap2/boot.trial
# A 63 deployment must never call the 51 patch or restart path.
cat > om/iap2/usb-wifi/ndg63.sh <<'SH'
ndg63_identity(){
    if [ "$scenario" = late_bt ]; then
        echo tick >> ticks
        case "$(wc -l < ticks | tr -d ' ')" in 1|2) return 1 ;; 3|4) echo 122:99; return ;; esac
    fi
    echo 123:100
}
ndg63_verify(){ echo verify >> events; echo 123:100; }
ndg63_ready(){ [ "$scenario" != lost ] && [ "$1" = 123:100 ]; }
ndg63_link(){ echo ndg >> events; }
SH
for mode in aa both carplay; do
    : > events
    rm -f adapter
    scenario=missing mode=$mode sh run.sh
    [ ! -s events ]
    touch adapter listening
    if scenario=lost mode=$mode sh run.sh; then exit 1; fi
    [ ! -s events ]
    : > events
    : > ticks
    scenario=late_bt mode=$mode sh run.sh
    [ "$(wc -l < ticks)" -eq 10 ]
    [ "$(tr '\n' ' ' < events)" = 'verify load ap dhcp fifo audio ndg bridge keeper ' ]
done
echo 'NDG 63 USB startup checks passed (9 cases)'
