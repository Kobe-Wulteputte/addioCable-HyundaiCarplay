#!/bin/sh
# The whole collector on a made-up unit: background filtering gives complete, filtered files, the DLT
# trace is decoded once for both extracts, and a collector that is stopped ends without a report.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail(){ echo "FAIL: $*"; exit 1; }
mkdir -p "$tmp/bin" "$tmp/om/iap2" "$tmp/run" "$tmp/ld/dltlog" "$tmp/usb"
PSK=MadeUp-Pass42
echo "$PSK" > "$tmp/om/iap2/ap.psk"
i=0; while [ $i -lt 400 ]; do echo "[ $i.000] tunnel iAP2 <- 0x5001 (18 bytes)"; i=$((i+1)); done > "$tmp/om/iap2bt.log"
for h in 1 2 3; do
    mkdir -p "$tmp/om/history/prev-$h"
    { cat "$tmp/om/iap2bt.log"; echo "boot $h psk=$PSK"; } > "$tmp/om/history/prev-$h/iap2bt.log"
done
mkdir -p "$tmp/om/history/prev-1/last-session"
echo "glitch line $PSK" > "$tmp/om/history/prev-1/last-session/cpaac.log"
echo "twice" > "$tmp/om/history/prev-1/last-session/iap2bt.log"
echo "[ 401.000] tunnel iAP2 <- 0x5001 (18 bytes) $PSK" >> "$tmp/om/iap2bt.log"
echo "shim $PSK" > "$tmp/run/cpaac.log"
printf '1 PRJA CarPlay up %s\n2 MMUS WRITE Data 01 15 %s\n3 other\n' "$PSK" "$PSK" > "$tmp/ld/dltlog/a.dlt"
cat > "$tmp/bin/dlt-convert" <<SH
#!/bin/sh
echo run >> "$tmp/dlt.calls"
[ ! -e "$tmp/slow" ] || exec sleep 5
cat "\$2"
SH
chmod +x "$tmp/bin/dlt-convert"
export PATH="$tmp/bin:$PATH" COLLECT_RW_OM="$tmp/om" COLLECT_RUN_DIR="$tmp/run" COLLECT_LOG_DATA="$tmp/ld" \
    COLLECT_NO_POPUP=1 COLLECT_JOBS=3
mkdir -p "$tmp/om/iap2"; echo 'ADDIO_VERSION=v1.2.3-4-gabc1234   # x' > "$tmp/om/iap2/iap2_bridge.sh"
sh scripts/collect_logs.sh "$tmp/usb" > /dev/null 2>&1
c="$tmp/usb/collected"
for h in 1 2 3; do
    [ "$(wc -l < "$c/prev-$h-iap2bt.log")" -eq 401 ] && grep -q "^boot $h psk=<PSK-REDACTED>" "$c/prev-$h-iap2bt.log" || fail "prev-$h"
done
[ "$(wc -l < "$c/iap2bt.log")" -eq 401 ] || fail "iap2bt.log incomplete"
grep -q '^shim <PSK' "$c/cpaac-run.log" || fail "cpaac-run.log"
! grep -rq "$PSK" "$tmp/usb" || fail "secret in the output"
[ "$(wc -l < "$tmp/dlt.calls")" -eq 1 ] || fail "DLT decoded $(wc -l < "$tmp/dlt.calls") times"
grep -q 'CarPlay up' "$c/dlt-projection-bt-wifi.log" && grep -q 'MMUS' "$c/dlt-cluster-tbt-can.log" || fail "DLT extracts"
grep -q '^addioCable: v1.2.3-4-gabc1234$' "$tmp/usb/LOGS-READY.txt" || fail "LOGS-READY.txt"
grep -q '^version: v1.2.3-4-gabc1234$' "$tmp/usb/addioCable-bugreport.txt" || fail "no version in the report"
[ "$(grep -n '^== Start times' "$tmp/usb/addioCable-bugreport.txt" | cut -d: -f1)" -lt 20 ] || fail "no start times near the top of the report"
grep -q '^glitch line <PSK' "$c/prev-1-session-cpaac.log" || fail "shim log of the drive before the last boot"
[ ! -e "$c/prev-1-session-iap2bt.log" ] || fail "iap2bt.log collected twice"
[ "$(tail -n 1 "$tmp/usb/addioCable-bugreport.txt")" = "===== end of report =====" ] || fail "report not complete"
[ -z "$(find "$tmp/usb" -name '.addio*')" ] || fail "temporary files left"
# The archive cannot be written (stick full): the old report stays, no "ready" note, an error code.
echo old > "$tmp/usb/addioCable-bugreport.txt"
printf '#!/bin/sh\nexit 1\n' > "$tmp/bin/tar"; chmod +x "$tmp/bin/tar"
if sh scripts/collect_logs.sh "$tmp/usb" > /dev/null 2>&1; then fail "a failed write is reported as success"; fi
rm "$tmp/bin/tar"
[ ! -e "$tmp/usb/LOGS-READY.txt" ] || fail "ready note without a report"
[ "$(cat "$tmp/usb/addioCable-bugreport.txt")" = old ] || fail "a good report was replaced"
# Stopped while it works: no report, no "ready" note, an exit code that says so.
: > "$tmp/slow"; rm -rf "$tmp/usb"; mkdir "$tmp/usb"
sh scripts/collect_logs.sh "$tmp/usb" > /dev/null 2>&1 & p=$!
sleep 2; kill -TERM $p
rc=0; wait $p || rc=$?
[ "$rc" -eq 143 ] && [ ! -e "$tmp/usb/LOGS-READY.txt" ] && [ ! -e "$tmp/usb/addioCable-bugreport.txt" ] || fail "stopped collector: rc=$rc"
# Shared USB export lock in usb-control/payload.sh: stale PID recovery + live serialization + cleanup
awk '/^USB_EXPORT_LOCK=/{on=1} on{print} on && /^\}$/{if(seen_lock)exit; seen_lock=1}' usb-control/payload.sh > "$tmp/lock.sh"
(
    log() { :; }
    USB_EXPORT_LOCK="$tmp/export.lock"
    USB_EXPORT_LOCK_WAIT=5
    . "$tmp/lock.sh"
    # 1) Stale PID lock is reaped immediately
    mkdir "$USB_EXPORT_LOCK" && echo 999999 > "$USB_EXPORT_LOCK/pid"
    usb_export_lock || exit 20
    [ -d "$USB_EXPORT_LOCK" ] && [ "$(cat "$USB_EXPORT_LOCK/pid")" = "$$" ] || exit 21
    usb_export_unlock
    [ ! -e "$USB_EXPORT_LOCK" ] || exit 22
    # 2) Live holder serializes second exporter cleanly
    USB_EXPORT_LOCK="$USB_EXPORT_LOCK" USB_EXPORT_LOCK_WAIT=5 sh -c '
        log() { :; }
        . "$1"
        usb_export_lock || exit 30
        echo "hold-start" >> "$2"
        sleep 1
        echo "hold-end" >> "$2"
        usb_export_unlock
    ' _ "$tmp/lock.sh" "$tmp/lock.seq" &
    hp=$!
    # Wait until holder has written its own PID
    w=0; while [ "$(cat "$USB_EXPORT_LOCK/pid" 2>/dev/null)" != "$hp" ] && [ $w -lt 20 ]; do sleep 0.1 2>/dev/null || sleep 1; w=$((w+1)); done
    [ "$(cat "$USB_EXPORT_LOCK/pid" 2>/dev/null)" = "$hp" ] || exit 27
    usb_export_lock || exit 23
    echo "waiter-got" >> "$tmp/lock.seq"
    usb_export_unlock
    wait "$hp" || exit 24
    [ ! -e "$USB_EXPORT_LOCK" ] || exit 25
    [ "$(tr '\n' ',' < "$tmp/lock.seq")" = "hold-start,hold-end,waiter-got," ] || exit 26
) || fail "usb_export_lock test failed (rc=$?)"
echo "collect-logs: ok"
