#!/bin/sh
# flight_collect.sh - Collects past-drive persistent forensics (/log_data/*, /rw_data/om/history/*,
# flight-recorder.log, flight-last-session/) + live CarPlay/Wi-Fi/BT/Dashcam state onto the USB stick.
# Safe to run at any time (parked or right after an issue); does NOT reboot or interrupt CarPlay.
set -u
PATH=/usr/sbin:/sbin:/usr/bin:/bin:$PATH; export PATH

USB=${1:-}
[ -n "$USB" ] && [ -d "$USB" ] || exit 1

OM=/rw_data/om
R=/run/iap2bt
BASE="$USB/flight-logs"
mkdir -p "$BASE" 2>/dev/null

# If the stick was left plugged in across a cold boot (uptime < 25 s), refresh boot-latest/
# instead of burning numbered snap-NNN history slots on every ignition cycle.
up_int=$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 999)
case "$up_int" in ''|*[!0-9]*) up_int=999 ;; esac
if [ "$up_int" -lt 25 ]; then
	OUT="$BASE/boot-latest"
	rm -rf "$OUT" 2>/dev/null
else
	# Pick next monotonic snapshot slot snap-001..snap-999 so pre-GPS 1970 clocks still sort cleanly
	last_n=$(ls -1 "$BASE" 2>/dev/null | sed -n 's/^snap-\([0-9][0-9][0-9]\).*$/\1/p' | sort | tail -n 1)
	case "$last_n" in
		''|*[!0-9]*) next_n=1 ;;
		*) next_n=$(expr "$last_n" + 1 2>/dev/null || echo 1) ;;
	esac
	slot=$(printf '%03d' "$next_n")
	ts=$(date '+%Y%m%d-%H%M%S' 2>/dev/null || echo "unknown")
	OUT="$BASE/snap-${slot}-${ts}"
fi
mkdir -p "$OUT/om" "$OUT/run" "$OUT/log_data" "$OUT/history" 2>/dev/null

# Prune snapshots older than the newest 20 so the USB stick never fills up
cnt=$(ls -1d "$BASE"/snap-* 2>/dev/null | wc -l | tr -d ' ')
case "$cnt" in ''|*[!0-9]*) cnt=0 ;; esac
if [ "$cnt" -gt 20 ]; then
	drop=$((cnt - 20))
	for old in $(ls -1d "$BASE"/snap-* 2>/dev/null | sort | head -n "$drop"); do
		rm -rf "$old" 2>/dev/null
	done
fi

# 1. Flight recorder, preserved last-session tmpfs logs, and multi-boot CarPlay history
for f in flight-recorder.log iap2bt.log iap2-bridge-boot.log iap2-hudshim.log iap2-bridge-on.log iap2-bridge-status.log \
         iap2-ap.log iap2-dhcp.log iap2-wpa5.log iap2-ap-recipe.log vbt-capture.log cpaac-live.log; do
	[ -f "$OM/$f" ] && cp -f "$OM/$f" "$OUT/om/$f" 2>/dev/null
done
if [ -d "$OM/flight-last-session" ]; then
	mkdir -p "$OUT/flight-last-session" 2>/dev/null
	cp -rf "$OM/flight-last-session"/* "$OUT/flight-last-session/" 2>/dev/null || true
fi
if [ -d "$OM/history" ]; then
	cp -rf "$OM/history"/* "$OUT/history/" 2>/dev/null || true
fi
for f in cpaac.log state cpaac.ids cpaac.pk cpaac.display iap2-chanmon.log hud-shim.log pid apkeeper.pid dhcpd.pid flightwatch.pid; do
	[ -f "$R/$f" ] && cp -f "$R/$f" "$OUT/run/$f" 2>/dev/null
done

# 2. Persistent head-unit logs across past reboots (/log_data/* - captures issues from earlier drives!)
copy_capped_dir() {
	src_dir=$1
	dst_name=$2
	max_files=$3
	max_bytes=$4
	[ -d "$src_dir" ] || return 0
	mkdir -p "$OUT/log_data/$dst_name" 2>/dev/null
	ls -la "$src_dir" > "$OUT/log_data/$dst_name/_index.txt" 2>&1
	for f in $(ls -1t "$src_dir" 2>/dev/null | head -n "$max_files"); do
		[ -f "$src_dir/$f" ] || continue
		tail -c "$max_bytes" "$src_dir/$f" > "$OUT/log_data/$dst_name/$f" 2>/dev/null
	done
}

copy_capped_dir /log_data/backtrace    backtrace    15 524288
copy_capped_dir /log_data/ramoops      ramoops      10 524288
copy_capped_dir /log_data/TroubleShoot TroubleShoot 10 524288
copy_capped_dir /log_data/connection   connection   10 524288
copy_capped_dir /log_data/BT           BT            6 1048576
copy_capped_dir /log_data/kernel       kernel        4 524288

# Extract readable CarPlay/Wi-Fi/BT/crash lines from binary DLT logs without copying hundreds of MB
{
	for dd in /log_data/standarddlt /log_data/dltlog; do
		[ -d "$dd" ] || continue
		echo "=== $dd ==="
		ls -lt "$dd" 2>&1 | head -n 15
		for df in $(ls -1t "$dd" 2>/dev/null | head -n 2); do
			[ -f "$dd/$df" ] || continue
			echo "--- extract from $dd/$df ---"
			grep -aE 'AppProjection|CarPlay|AirPlay|iAP2|vbtd|wlan0|bcmdhd|wpa_supplicant|segfault|backtrace|Watchdog|oom|dashcam' "$dd/$df" 2>/dev/null | tail -n 300
		done
	done
} > "$OUT/log_data/dlt-extract.txt" 2>&1

# 3. Live system, Wi-Fi, Bluetooth, AirPlay, systemd, and Dashcam snapshot
{
	echo "=== FLIGHT SNAPSHOT $(date 2>/dev/null) ==="
	echo "uptime: $(cat /proc/uptime 2>/dev/null) ($(uptime 2>/dev/null))"
	echo "uname:  $(uname -a 2>/dev/null)"
	echo "load:   $(cat /proc/loadavg 2>/dev/null)"
	echo ""
	echo "=== MEMORY & STORAGE ==="
	free 2>&1
	df -h / /rw_data /log_data /tmp /run 2>&1
	echo ""
	echo "=== KEY PROCESSES ==="
	for p in AppProjection iap2bt vbtd vbtd-51 wpa_supplicant dhcpd dashcam micommanager_userspace BluetoothHMI; do
		echo "  $p: $(pidof "$p" 2>/dev/null || echo none)"
	done
	echo "  flight_watch pidfile: $(cat "$R/flightwatch.pid" 2>/dev/null || echo none)"
	echo ""
	echo "=== SYSTEMD SERVICES ==="
	systemctl --failed --no-legend 2>&1
	systemctl status om-hudshim-early.service om-iap2-boot.service dashcam.service vbtd.service 2>&1 | head -n 95
	echo ""
	echo "=== WI-FI & AIRPLAY ==="
	wpa_cli -p /var/run/wpa_supplicant -i wlan0 status 2>&1
	wpa_cli -p /var/run/wpa_supplicant -i wlan0 all_sta 2>&1
	iw dev wlan0 info 2>&1
	iw dev wlan0 station dump 2>&1
	for wb in "$OM/b/iap2bt" "$OM/iap2/b/iap2bt" "$OM/iap2/iap2bt"; do
		if [ -x "$wb" ]; then
			"$wb" wlcmd wlan0 chanspec 2>&1
			"$wb" wlcmd wlan0 chanim_mode 2>&1
			"$wb" wlcmd wlan0 interference 2>&1
			break
		fi
	done
	ip addr show dev wlan0 2>&1
	echo "-- TCP :7000 / :7099 --"
	for tf in /proc/net/tcp /proc/net/tcp6; do
		awk 'NR>1 && ($2 ~ ":1B58$" || $2 ~ ":1BBB$" || $3 ~ ":1B58$") { print $2 " <-> " $3 " st=" $4 }' "$tf" 2>/dev/null
	done
	echo ""
	echo "=== DMESG (Wi-Fi / USB / OOM / CRASH) ==="
	dmesg 2>/dev/null | grep -iE 'WLC_E_|ch_switch|deauth|disassoc|softap|start_ap|bcmdhd|segfault|oom|killed|backtrace|gpuHang|xhci|usb' | tail -n 120
	echo ""
	echo "=== TOP ==="
	top -bn1 2>/dev/null | head -n 35
} > "$OUT/live-state.txt" 2>&1
dmesg > "$OUT/dmesg-full.txt" 2>/dev/null || true

# 4. Update top-level FLIGHT-SUMMARY.txt on the USB stick for quick reading on Mac
{
	echo "addioCable Flight Recorder Summary"
	echo "=================================="
	echo "Latest snapshot : flight-logs/$(basename "$OUT")"
	echo "Captured at     : $(date 2>/dev/null) (uptime $(cut -d' ' -f1 /proc/uptime 2>/dev/null)s)"
	fw_pid=$(cat "$R/flightwatch.pid" 2>/dev/null)
	if [ -n "$fw_pid" ] && kill -0 "$fw_pid" 2>/dev/null; then
		echo "Live watcher    : RUNNING (pid $fw_pid)"
	else
		echo "Live watcher    : NOT RUNNING"
	fi
	echo "AppProjection   : $(pidof AppProjection 2>/dev/null || echo NONE)"
	echo "iap2bt          : $(cat "$R/pid" 2>/dev/null || echo NONE)"
	echo "Crash dumps     : $(ls -1 /log_data/backtrace 2>/dev/null | wc -l | tr -d ' ') file(s) in /log_data/backtrace"
	if [ -d /log_data/backtrace ] && [ -n "$(ls -A /log_data/backtrace 2>/dev/null)" ]; then
		ls -lt /log_data/backtrace 2>/dev/null | head -n 6 | sed 's/^/  /'
	fi
	echo ""
	echo "Recent Flight Recorder Events (/rw_data/om/flight-recorder.log):"
	if [ -s "$OM/flight-recorder.log" ]; then
		grep 'EVENT=' "$OM/flight-recorder.log" 2>/dev/null | tail -n 25 | sed 's/^/  /'
	else
		echo "  (none recorded yet - watcher starts recording from this insert onward)"
	fi
	echo ""
	echo "Saved boot history slots (/rw_data/om/history):"
	ls -la "$OM/history" 2>/dev/null | sed 's/^/  /' || echo "  (none yet)"
} > "$USB/FLIGHT-SUMMARY.txt" 2>&1

sync 2>/dev/null || true
echo "$OUT"
