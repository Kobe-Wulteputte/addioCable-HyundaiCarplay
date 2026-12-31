#!/bin/sh
# tests/diag-load.sh - what the heavy diagnostics cost: they go off after some starts, and the collector does not convert
# the car's finished logs again and again. No line may be missing or twice. Runs the shipped functions.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=${1:-$ROOT/templates/iap2_bridge.sh.in}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
for f in diag_count flight_count starts_count start_flight_watch dlt_keeper proj_streaming; do
	F=$f awk 'index($0, ENVIRON["F"] "(){") == 1 { on = 1 } on { print } on && /^}/ { exit }' "$SRC" > "$TMP/$f"
	[ -s "$TMP/$f" ] || fail "$f not found"
done
OM=$TMP/om; R=$TMP/run; mkdir -p "$OM/iap2" "$R" "$TMP/dlt" "$TMP/bin"
L() { echo "$*" >> "$TMP/log"; }
eval "$(grep '^DIAG_STARTS=' "$SRC")"
for f in diag_count flight_count starts_count; do . "$TMP/$f"; done

# --- off by itself ---
diag_count; [ ! -e "$OM/iap2/diag" ] || fail "turned on by the count"
: > "$OM/iap2/diag"; i=0
while [ $i -lt "$DIAG_STARTS" ]; do i=$((i + 1)); diag_count; [ -f "$OM/iap2/diag" ] || fail "off at start $i"; done
diag_count; [ ! -e "$OM/iap2/diag" ] && grep -q 'OFF by itself' "$TMP/log" || fail "still on after $DIAG_STARTS starts"
: > "$OM/iap2/diag"; diag_count; [ "$(cat "$OM/iap2/diag")" = 1 ] || fail "diag-on again must count anew"
echo garbage > "$OM/iap2/diag"; diag_count; [ "$(cat "$OM/iap2/diag")" = 1 ] || fail "unreadable count"

# --- the flight recorder: off by itself too, each with its own count, and not before 90 s unless diag is on ---
rm "$OM/iap2/diag"; : > "$OM/iap2/flight_on"; i=0
while [ $i -lt "$DIAG_STARTS" ]; do i=$((i + 1)); flight_count; [ -f "$OM/iap2/flight_on" ] || fail "recorder off at start $i"; done
[ ! -e "$OM/iap2/diag" ] || fail "the recorder's count turned diag on"
flight_count; [ ! -e "$OM/iap2/flight_on" ] && grep -q 'flight recorder: OFF by itself.*flight-box' "$TMP/log" || fail "recorder still on"
. "$TMP/start_flight_watch"; set +e	# the shipped script runs without -e
diag_wanted() { [ -f "$OM/iap2/diag" ]; }; setsid() { echo "$5 $4" > "$TMP/fw"; }
starts() { rm -f "$TMP/fw" "$R/flightwatch.pid"; echo "$1 9.9" > "$TMP/uptime"; UPTIME_FILE=$TMP/uptime start_flight_watch; wait; cat "$TMP/fw" 2>/dev/null || echo no; }
echo 'echo "$$" > "'"$TMP"'/ran"' > "$OM/iap2/flight_watch.sh"; FW=$OM/iap2/flight_watch.sh
[ "$(starts 40.13)" = no ] || fail "recorder started without its file"
: > "$OM/iap2/flight_on"
[ "$(starts 40.13)" = "50 $FW" ] || fail "at 40 s: $(cat "$TMP/fw")"
[ "$(starts 90.00)" = "0 $FW" ] && [ "$(starts 1234.5)" = "0 $FW" ] || fail "later: $(cat "$TMP/fw")"
: > "$OM/iap2/diag"; [ "$(starts 40.13)" = "0 $FW" ] || fail "with diag: $(cat "$TMP/fw")"; rm "$OM/iap2/diag"
unset -f setsid; setsid() { exec "$@"; }	# the real thing: the same pid from the wait to the watcher
echo "89.5 1" > "$TMP/uptime"; rm -f "$R/flightwatch.pid"; UPTIME_FILE=$TMP/uptime start_flight_watch; p=$(cat "$R/flightwatch.pid"); wait
[ "$(cat "$TMP/ran")" = "$p" ] || fail "the pid file names $p, the watcher is $(cat "$TMP/ran" 2>/dev/null)"
rm -f "$OM/iap2/flight_on"; set -e

# --- the collector: stand-ins for dlt-convert (a line per message) and for the pause (writes the next messages, then stops) ---
printf '#!/bin/sh\necho "${2##*/}" >> "%s/calls"\ncat "$2"\n' "$TMP" > "$TMP/bin/dlt-convert"; chmod +x "$TMP/bin/dlt-convert"
PATH=$TMP/bin:$PATH; export PATH
msg() { echo "$1 2026/12/30 10:00:0$1 $2 text"; }
round=0
sleep() {
	round=$((round + 1))
	case $round in
	1) msg 1 new1 >> "$TMP/dlt/b.dlt" ;;
	2) msg 2 new2 >> "$TMP/dlt/b.dlt" ;;
	3) ;;
	*) exit 0 ;;
	esac
}
ev_soc() { :; }; ap_sockets() { :; }; wav_copy() { :; }
DLTDIR=$TMP/dlt; DLTWAIT=0; DLTLIVE=$OM/live.log; CPAACLOG=$TMP/none; LOG=$TMP/log
msg 0 old0 > "$TMP/dlt/a.dlt"; msg 1 old1 >> "$TMP/dlt/a.dlt"; touch -t 202612300900 "$TMP/dlt/a.dlt"; msg 0 new0 > "$TMP/dlt/b.dlt"
. "$TMP/dlt_keeper"
( set +e; dlt_keeper )
[ "$(grep -oE '(old|new)[0-9]' "$DLTLIVE" | tr '\n' ' ')" = "old0 old1 new0 new1 new2 " ] || fail "lines: $(cat "$DLTLIVE")"
[ "$(grep -c '^a.dlt' "$TMP/calls")" = 1 ] || fail "a finished log was converted $(grep -c '^a.dlt' "$TMP/calls") times"
[ "$(grep -c '^b.dlt' "$TMP/calls")" = 3 ] || fail "the running log: $(grep -c '^b.dlt' "$TMP/calls") times"

# --- is CarPlay or Android Auto connected: only a live connection from outside counts, also with one table missing ---
. "$TMP/proj_streaming"
PROC_NET=$TMP/net; mkdir -p "$PROC_NET"
net() { printf '  sl  local_address rem_address   st\n   0: %s %s %s 0:0\n' "$2" "$3" "$4" > "$PROC_NET/$1"; }
LL=000080FE00000000FFEB0F2AEC08FEFE; ONE=00000000000000000000000001000000
proj_streaming && fail "connected without any table"
net tcp 0100007F:B408 0100007F:2253 06; proj_streaming && fail "a closed connection of ours counts"
net tcp6 "$LL:1B58" "$LL:CC86" 01; proj_streaming || fail "CarPlay not seen"
rm "$PROC_NET/tcp"; proj_streaming || fail "CarPlay not seen without the IPv4 table"
net tcp6 "$LL:1B58" "$LL:CC86" 06; proj_streaming && fail "a closed CarPlay connection counts"
net tcp6 "$ONE:1b58" "$ONE:CC86" 01; proj_streaming && fail "our own IPv6 connection counts"
rm "$PROC_NET/tcp6"; net tcp 0100007F:1B58 0100007F:C351 01; proj_streaming && fail "our own connection counts"
net tcp 01002A0A:14a8 02002A0A:C351 01; proj_streaming || fail "Android Auto not seen"
net tcp 00000000:1B58 00000000:0000 0A; proj_streaming && fail "the waiting server counts"
: > "$R/aa.active"; proj_streaming || fail "aa.active not used"
echo "diag-load: ok"
