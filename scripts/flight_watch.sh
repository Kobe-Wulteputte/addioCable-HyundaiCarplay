#!/bin/sh
# flight_watch.sh - Low-wear in-drive blackbox recorder for Wireless CarPlay on Gen5W_L.
#
# Polls in RAM (/tmp/flight_watch) every 3 s and writes ZERO bytes to /rw_data while healthy.
# Whenever a mid-drive disconnect or anomaly occurs (tunnel drop, Wi-Fi station disassoc,
# autonomous Broadcom channel jump, AP drop, IPv6 link-local loss, AppProjection/iap2bt/vbtd
# crash or restart, or kernel Wi-Fi/OOM/crash event), records a timestamped forensic snapshot to:
#   1. /rw_data/om/flight-recorder.log (persistent across reboots, ring-capped at 1 MB)
#   2. /rw_data/om/flight-last-session/ (preserves tmpfs cpaac.log + state + iap2bt.log across power-off)
#   3. <usb>/FLIGHT-LIVE.log (live-mirrored if a USB stick with flight-box is plugged in while driving)
set -u
PATH=/usr/sbin:/sbin:/usr/bin:/bin:$PATH; export PATH

OM=/rw_data/om
R=/run/iap2bt
W=/tmp/flight_watch
FLOG=$OM/flight-recorder.log
LASTD=$OM/flight-last-session
PIDF=$R/flightwatch.pid
WPA_CTRL=/var/run/wpa_supplicant

mkdir -p "$OM" "$R" "$W" 2>/dev/null
if [ -f "$PIDF" ]; then
	oldp=$(cat "$PIDF" 2>/dev/null)
	if [ -n "$oldp" ] && [ "$oldp" != "$$" ] && kill -0 "$oldp" 2>/dev/null; then
		kill "$oldp" 2>/dev/null || true
		sleep 1
	fi
fi
echo $$ > "$PIDF"
chmod 644 "$PIDF" 2>/dev/null
chsmack -a '*' "$PIDF" 2>/dev/null || true

usb_mounts() {
	awk '$2 ~ "^/media/usb" || $2 ~ "^/run/media" || $2 ~ "^/mnt/usb" { print $2 }' /proc/mounts 2>/dev/null
}

wl_bin() {
	for b in "$OM/b/iap2bt" "$OM/iap2/b/iap2bt" "$OM/iap2/iap2bt"; do
		[ -x "$b" ] && { echo "$b"; return 0; }
	done
	return 1
}

wl_q() {
	wb=$(wl_bin) || return 0
	"$wb" wlcmd wlan0 "$@" 2>&1 | sed -n "s/.*reply='\([^']*\)'.*/\1/p" | tr '\n' ' '
}

trim_flog() {
	[ -f "$FLOG" ] || return 0
	sz=$(wc -c < "$FLOG" 2>/dev/null || echo 0)
	case "$sz" in ''|*[!0-9]*) sz=0 ;; esac
	if [ "$sz" -gt 1048576 ]; then
		tail -c 786432 "$FLOG" > "$FLOG.tmp" 2>/dev/null && mv -f "$FLOG.tmp" "$FLOG" 2>/dev/null
		chsmack -a '*' "$FLOG" 2>/dev/null || true
	fi
}

save_session_logs() {
	mkdir -p "$LASTD" 2>/dev/null
	for src in "$R/cpaac.log" "$R/state" "$OM/iap2bt.log" "$OM/iap2-ap.log" "$OM/iap2-bridge-boot.log"; do
		[ -f "$src" ] && cp -f "$src" "$LASTD/$(basename "$src")" 2>/dev/null
	done
	date '+%Y-%m-%d %H:%M:%S' > "$LASTD/saved_at.txt" 2>/dev/null
	cut -d' ' -f1 /proc/uptime >> "$LASTD/saved_at.txt" 2>/dev/null
	chsmack -a '*' "$LASTD" "$LASTD"/* 2>/dev/null || true
}

record_event() {
	tag=$1
	msg=$2
	now=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
	up=$(cut -d' ' -f1 /proc/uptime 2>/dev/null)
	tmp="$W/event.$$"
	{
		echo ""
		echo "================================================================================"
		echo "[$now | up ${up}s] EVENT=$tag | $msg"
		echo "================================================================================"
		echo "-- processes & load --"
		echo "  loadavg: $(cat /proc/loadavg 2>/dev/null)"
		echo "  AppProjection: $(pidof AppProjection 2>/dev/null || echo NONE)  iap2bt: $(cat "$R/pid" 2>/dev/null || echo none) (alive=$(kill -0 "$(cat "$R/pid" 2>/dev/null)" 2>/dev/null && echo yes || echo NO))  vbtd: $(pidof vbtd vbtd-51 2>/dev/null || echo NONE)  dashcam: $(pidof dashcam 2>/dev/null || echo none)"
		free 2>/dev/null | sed 's/^/  /'
		echo "-- Wi-Fi (wlan0) --"
		wpa_cli -p "$WPA_CTRL" -i wlan0 status 2>/dev/null | grep -E '^(wpa_state|freq|ssid|bssid|ip_address)=' | tr '\n' ' '; echo ""
		echo "  chanspec=$(wl_q chanspec) chanim_mode=$(wl_q chanim_mode) interference=$(wl_q interference)"
		ip addr show dev wlan0 2>/dev/null | sed 's/^/  /'
		iw dev wlan0 station dump 2>/dev/null | grep -E 'Station|signal:|tx bitrate:|rx bitrate:|connected time:|inactive time:' | sed 's/^/  /'
		echo "-- AirPlay sockets (:7000 TCP) --"
		for tf in /proc/net/tcp /proc/net/tcp6; do
			awk 'NR>1 && ($2 ~ ":1B58$" || $3 ~ ":1B58$") { print "  " $2 " <-> " $3 " st=" $4 }' "$tf" 2>/dev/null
		done
		echo "-- iap2bt state tail --"
		grep -v '^tap_event' "$R/state" 2>/dev/null | tail -n 15 | sed 's/^/  /'
		echo "-- iap2bt.log tail --"
		tail -n 25 "$OM/iap2bt.log" 2>/dev/null | sed 's/^/  /'
		echo "-- cpaac.log tail --"
		grep '^\[' "$R/cpaac.log" 2>/dev/null | tail -n 25 | sed 's/^/  /'
		echo "-- dmesg Wi-Fi/USB/crash tail --"
		dmesg 2>/dev/null | grep -iE 'WLC_E_|ch_switch|deauth|disassoc|softap|start_ap|bcmdhd|segfault|oom|killed process|backtrace|gpuHang|xhci' | tail -n 20 | sed 's/^/  /'
		if [ -d /log_data/backtrace ]; then
			echo "-- /log_data/backtrace newest --"
			ls -lt /log_data/backtrace 2>/dev/null | head -n 6 | sed 's/^/  /'
		fi
	} > "$tmp" 2>/dev/null

	cat "$tmp" >> "$FLOG" 2>/dev/null
	chmod 666 "$FLOG" 2>/dev/null
	chsmack -a '*' "$FLOG" 2>/dev/null || true
	trim_flog

	for m in $(usb_mounts); do
		if [ -f "$m/flight-box" ] || [ -f "$m/FLIGHT-LIVE.log" ]; then
			mount -o remount,rw "$m" 2>/dev/null || true
			cat "$tmp" >> "$m/FLIGHT-LIVE.log" 2>/dev/null
			sync 2>/dev/null || true
		fi
	done
	rm -f "$tmp" 2>/dev/null
}

# Seed initial baseline state in RAM without writing noise unless asked
prev_ap_pid=$(pidof AppProjection 2>/dev/null | awk '{print $1}')
prev_bt_pid=$(cat "$R/pid" 2>/dev/null); [ -n "$prev_bt_pid" ] && ! kill -0 "$prev_bt_pid" 2>/dev/null && prev_bt_pid=""
prev_vbtd_pid=$(pidof vbtd vbtd-51 2>/dev/null | awk '{print $1}')
prev_state=$(grep -v '^tap_event' "$R/state" 2>/dev/null | tail -n 1)
prev_wpa=$(wpa_cli -p "$WPA_CTRL" -i wlan0 status 2>/dev/null)
prev_wpa_state=$(printf '%s\n' "$prev_wpa" | sed -n 's/^wpa_state=//p' | head -n 1)
prev_freq=$(printf '%s\n' "$prev_wpa" | sed -n 's/^freq=//p' | head -n 1)
prev_ll6=$(ip -6 addr show dev wlan0 2>/dev/null | grep -c 'scope link' || true)
prev_sta=$(iw dev wlan0 station dump 2>/dev/null | awk '/^Station /{print $2}' | tr '\n' ' ')
prev_sig=""
prev_rate=""
prev_tcp=$(for tf in /proc/net/tcp /proc/net/tcp6; do awk 'NR>1 && $2 ~ ":1B58$" && $4 == "01" { print $3 }' "$tf" 2>/dev/null; done | wc -l | tr -d ' ')
prev_bt_cnt=$(ls -1 /log_data/backtrace 2>/dev/null | wc -l | tr -d ' ')
prev_kline=$(dmesg 2>/dev/null | grep -iE 'WLC_E_|ch_switch|segfault|oom-killer|Out of memory|Killed process|gpuHang' | tail -n 1)

record_event "WATCH_START" "flight_watch active (pid $$, ap=${prev_ap_pid:-none}, iap2bt=${prev_bt_pid:-none}, freq=${prev_freq:-none}, state=${prev_state:-none})"

ticks=0
while :; do
	sleep 3
	ticks=$((ticks + 1))

	# 1. AppProjection crash / restart
	ap_pid=$(pidof AppProjection 2>/dev/null | awk '{print $1}')
	if [ "$ap_pid" != "$prev_ap_pid" ]; then
		if [ -n "$prev_ap_pid" ] && [ -z "$ap_pid" ]; then
			save_session_logs
			record_event "APP_PROJECTION_DOWN" "AppProjection exited (was pid $prev_ap_pid)"
		elif [ -n "$prev_ap_pid" ] && [ -n "$ap_pid" ]; then
			save_session_logs
			record_event "APP_PROJECTION_RESTART" "AppProjection PID changed $prev_ap_pid -> $ap_pid"
		elif [ -z "$prev_ap_pid" ] && [ -n "$ap_pid" ]; then
			record_event "APP_PROJECTION_UP" "AppProjection started (pid $ap_pid)"
		fi
		prev_ap_pid=$ap_pid
	fi

	# 2. iap2bt daemon health
	bt_pid=$(cat "$R/pid" 2>/dev/null)
	[ -n "$bt_pid" ] && ! kill -0 "$bt_pid" 2>/dev/null && bt_pid=""
	if [ "$bt_pid" != "$prev_bt_pid" ]; then
		if [ -n "$prev_bt_pid" ] && [ -z "$bt_pid" ]; then
			save_session_logs
			record_event "IAP2BT_DOWN" "iap2bt exited (was pid $prev_bt_pid)"
		elif [ -n "$bt_pid" ] && [ -n "$prev_bt_pid" ]; then
			record_event "IAP2BT_RESTART" "iap2bt PID changed $prev_bt_pid -> $bt_pid"
		fi
		prev_bt_pid=$bt_pid
	fi

	# 3. vbtd health
	vbtd_p=$(pidof vbtd vbtd-51 2>/dev/null | awk '{print $1}')
	if [ "$vbtd_p" != "$prev_vbtd_pid" ]; then
		if [ -n "$prev_vbtd_pid" ]; then
			record_event "VBTD_CHANGE" "vbtd PID changed ${prev_vbtd_pid:-none} -> ${vbtd_p:-NONE}"
		fi
		prev_vbtd_pid=$vbtd_p
	fi

	# 4. Tunnel & session milestones (/run/iap2bt/state)
	cur_state=$(grep -v '^tap_event' "$R/state" 2>/dev/null | tail -n 1)
	if [ "$cur_state" != "$prev_state" ] && [ -n "$cur_state" ]; then
		case "$cur_state" in
			*tunnel_start*)
				save_session_logs
				record_event "SESSION_UP" "CarPlay tunnel started ($cur_state)"
				;;
			*tunnel_end*)
				save_session_logs
				record_event "TUNNEL_DROP" "CarPlay tunnel ended ($prev_state -> $cur_state)"
				;;
			*ui_switch*|*connect_after_bt*|*connect_early*)
				record_event "RECONNECT_TRY" "Bridge trigger: $cur_state (was ${prev_state:-none})"
				;;
		esac
		prev_state=$cur_state
	fi

	# 5. Wi-Fi AP, autonomous channel switch, IPv6 link-local, and iPhone station link
	wpa=$(wpa_cli -p "$WPA_CTRL" -i wlan0 status 2>/dev/null)
	wpa_state=$(printf '%s\n' "$wpa" | sed -n 's/^wpa_state=//p' | head -n 1)
	freq=$(printf '%s\n' "$wpa" | sed -n 's/^freq=//p' | head -n 1)
	if [ "$wpa_state" != "$prev_wpa_state" ]; then
		if [ "$prev_wpa_state" = "ENABLED" ] && [ "$wpa_state" != "ENABLED" ]; then
			save_session_logs
			record_event "WIFI_AP_DOWN" "wlan0 AP left ENABLED -> ${wpa_state:-DOWN} (was freq=${prev_freq:-?})"
		elif [ "$wpa_state" = "ENABLED" ] && [ -n "$prev_wpa_state" ]; then
			record_event "WIFI_AP_UP" "wlan0 AP back ENABLED on freq=${freq:-?}"
		fi
		prev_wpa_state=$wpa_state
	fi
	if [ -n "$prev_freq" ] && [ -n "$freq" ] && [ "$freq" != "$prev_freq" ]; then
		save_session_logs
		record_event "WIFI_FREQ_CHANGED" "AP frequency shifted $prev_freq -> $freq MHz (Broadcom channel switch)"
	fi
	[ -n "$freq" ] && prev_freq=$freq

	ll6=$(ip -6 addr show dev wlan0 2>/dev/null | grep -c 'scope link' || true)
	if [ "${prev_ll6:-0}" -gt 0 ] && [ "${ll6:-0}" -eq 0 ]; then
		record_event "WLAN0_LL6_LOST" "wlan0 lost IPv6 link-local fe80:: address"
	fi
	prev_ll6=$ll6

	sdump=$(iw dev wlan0 station dump 2>/dev/null)
	cur_sta=$(printf '%s\n' "$sdump" | awk '/^Station /{print $2}' | tr '\n' ' ')
	if [ -n "$cur_sta" ]; then
		sig=$(printf '%s\n' "$sdump" | sed -n 's/^[[:space:]]*signal:[[:space:]]*\(.*\)/\1/p' | head -n 1)
		rate=$(printf '%s\n' "$sdump" | sed -n 's/^[[:space:]]*tx bitrate:[[:space:]]*\(.*\)/\1/p' | head -n 1)
		[ -n "$sig" ] && prev_sig=$sig
		[ -n "$rate" ] && prev_rate=$rate
	fi
	if [ "$cur_sta" != "$prev_sta" ]; then
		if [ -n "$prev_sta" ] && [ -z "$cur_sta" ]; then
			save_session_logs
			record_event "WIFI_STA_DISASSOC" "iPhone Wi-Fi disassociated (${prev_sta% }) last_signal='${prev_sig:-?}' last_tx='${prev_rate:-?}'"
		elif [ -z "$prev_sta" ] && [ -n "$cur_sta" ]; then
			record_event "WIFI_STA_ASSOC" "iPhone Wi-Fi associated (${cur_sta% }) signal='${prev_sig:-?}'"
		fi
		prev_sta=$cur_sta
	fi

	# 6. AirPlay TCP :7000 established sessions
	cur_tcp=$(for tf in /proc/net/tcp /proc/net/tcp6; do awk 'NR>1 && $2 ~ ":1B58$" && $4 == "01" { print $3 }' "$tf" 2>/dev/null; done | wc -l | tr -d ' ')
	if [ "${prev_tcp:-0}" -gt 0 ] && [ "${cur_tcp:-0}" -eq 0 ]; then
		save_session_logs
		record_event "AIRPLAY_TCP_CLOSED" "All established TCP :7000 AirPlay connections closed (was $prev_tcp)"
	elif [ "${prev_tcp:-0}" -eq 0 ] && [ "${cur_tcp:-0}" -gt 0 ]; then
		record_event "AIRPLAY_TCP_OPEN" "AirPlay TCP :7000 connection established ($cur_tcp active)"
	fi
	prev_tcp=$cur_tcp

	# 7. Crash backtraces & kernel alerts (every 9 s to keep CPU negligible)
	if [ $((ticks % 3)) -eq 0 ]; then
		bt_cnt=$(ls -1 /log_data/backtrace 2>/dev/null | wc -l | tr -d ' ')
		if [ "$bt_cnt" != "$prev_bt_cnt" ] && [ "${bt_cnt:-0}" -gt "${prev_bt_cnt:-0}" ]; then
			save_session_logs
			record_event "NEW_CRASH_BACKTRACE" "New crash dump appeared in /log_data/backtrace ($prev_bt_cnt -> $bt_cnt)"
		fi
		prev_bt_cnt=$bt_cnt

		kline=$(dmesg 2>/dev/null | grep -iE 'WLC_E_|ch_switch|segfault|oom-killer|Out of memory|Killed process|gpuHang' | tail -n 1)
		if [ -n "$kline" ] && [ "$kline" != "$prev_kline" ]; then
			record_event "KERNEL_ALERT" "$kline"
			prev_kline=$kline
		fi
	fi
done
