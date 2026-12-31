#!/bin/sh
# flight_watch.sh - Low-wear omni-telemetry blackbox recorder for Wireless CarPlay on Gen5W_L.
#
# Runs entirely in RAM (/tmp/flight_watch) with ZERO /rw_data writes while idle/healthy:
#   1. Continuous 9 s time-series telemetry (/tmp/flight_watch/telemetry.tsv, 4000-line RAM ring,
#      live-streamed to <usb>/FLIGHT-TELEMETRY.tsv when a flight-box stick is plugged in):
#      CPU load/MHz/temp, MemAvailable, AppProjection/iap2bt/vbtd/micom/dashcam PID/RSS/FDs,
#      Wi-Fi freq/RSSI/TX-RX bitrates/retries/fails/inactive_ms/wlan0 drops, TCP:7000 & UDP RTP
#      socket counts, cpaac exact-frame reads & audio glitches, NowPlaying updates, and TBT
#      om_hud_own + libhudshim dropped/passed frame counters.
#   2. Passive filtered D-Bus tap in RAM (/tmp/flight_watch/dbus-events.log, 512 KB cap):
#      com.lge.car.micom, ApplicationManager/AppCamera (reverse camera preemption), and vbtd/BlueZ.
#      One line a minute with the busiest processes goes to /tmp/flight_watch/cpu-top.log.
#   3. Real-time forensic snapshots on every anomaly or transition -> /rw_data/om/flight-recorder.log
#      (1 MB ring), /rw_data/om/flight-last-session/ (survives power-off), and <usb>/FLIGHT-LIVE.log.
set -u
PATH=/usr/sbin:/sbin:/usr/bin:/bin:$PATH; export PATH

OM=/rw_data/om
R=/run/iap2bt
W=/tmp/flight_watch
FLOG=$OM/flight-recorder.log
LASTD=$OM/flight-last-session
PIDF=$R/flightwatch.pid
DBUS_PIDF=$R/flightwatch-dbus.pid
DBUS_LOG=$W/dbus-events.log
TELEM=$W/telemetry.tsv
CPU_LOG=$W/cpu-top.log
PROC=/proc
wpa_ctrl_dir() {
	if [ -e /var/run/wpa_supplicant/wlan0 ]; then
		echo /var/run/wpa_supplicant
	elif [ -d "$R/usb-wpa" ]; then
		echo "$R/usb-wpa"
	else
		echo /var/run/wpa_supplicant
	fi
}

mkdir -p "$OM" "$R" "$W" 2>/dev/null

# Stop any previous watcher (and its dbus-monitor child) cleanly
if [ -f "$PIDF" ]; then
	oldp=$(cat "$PIDF" 2>/dev/null)
	if [ -n "$oldp" ] && [ "$oldp" != "$$" ] && kill -0 "$oldp" 2>/dev/null; then
		kill "$oldp" 2>/dev/null || true
		sleep 1
	fi
fi
if [ -f "$DBUS_PIDF" ]; then
	olddb=$(cat "$DBUS_PIDF" 2>/dev/null)
	[ -n "$olddb" ] && kill "$olddb" 2>/dev/null || true
	rm -f "$DBUS_PIDF"
fi

cleanup() {
	trap - INT TERM EXIT
	if [ -f "$DBUS_PIDF" ]; then
		dbp=$(cat "$DBUS_PIDF" 2>/dev/null)
		[ -n "$dbp" ] && kill "$dbp" 2>/dev/null || true
		rm -f "$DBUS_PIDF"
	fi
	exit 0
}
trap cleanup INT TERM EXIT

echo $$ > "$PIDF"
chmod 644 "$PIDF" 2>/dev/null
chsmack -a '*' "$PIDF" 2>/dev/null || true

# Everything the loop does every few seconds avoids starting processes: on this unit each one costs
# milliseconds of a slow core, and the loop runs all through a drive.

# rd <variable> <file>: the first line of a file, empty when it cannot be read
rd() {
	eval "$1="
	[ -r "$2" ] && read -r "$1" < "$2"
} 2>/dev/null

# same_proc <pid> <name>...: does that process still run under one of the names? Saves a pidof, which
# reads all of /proc.
same_proc() {
	[ -n "$1" ] || return 1
	rd _sc "$PROC/$1/comm"; shift
	for _sn in "$@"; do [ "$_sc" = "$_sn" ] && return 0; done
	return 1
}

usb_mounts() {
	while read -r _ _um _; do
		case "$_um" in /media/usb*|/run/media*|/mnt/usb*) printf '%s\n' "$_um" ;; esac
	done < "$PROC/mounts"
} 2>/dev/null

# Broadcom bcmdhd SoftAP returns -23 (BCME_UNSUPPORTED) on `iw dev wlan0 station dump` (#61).
is_bcmdhd_ap() {
	[ ! -d "$R/usb-wpa" ] && [ ! -f "$R/usb.active" ] && [ -d /sys/module/bcmdhd ]
}

# Established AirPlay (:7000) and Android Auto (:5288) connections from outside -> cur_tcp, cur_aa_tcp.
# The last line of the bridge's state file and the open projection connections, all in one awk. `while read`
# in the shell reads byte by byte, some 150 system calls for each line of the tables, also for the closed
# connections that stay there for a minute.
read_links() {
	cur_tcp=0; cur_aa_tcp=0; cur_state=""
	set --                               # awk gives up at a file that is not there
	for _tf in "$PROC/net/tcp" "$PROC/net/tcp6" "$R/state"; do [ -r "$_tf" ] && set -- "$@" "$_tf"; done
	[ $# -gt 0 ] || return 0
	_ct=$(STATE="$R/state" awk '
		FILENAME == ENVIRON["STATE"] { if ($0 !~ /^tap_event/) l = $0; next }
		$4 == "01" && toupper($2) ~ /:(1B58|14A8)$/ {
			r = toupper($3)
			if (index(r, "0100007F:") == 1 || index(r, "00000000000000000000000001000000:") == 1) next
			if (toupper($2) ~ /:1B58$/) c++; else a++
		} END { print c + 0, a + 0, l }' "$@" 2>/dev/null)
	[ -n "$_ct" ] || return 0
	cur_tcp=${_ct%% *}; _ct=${_ct#* }
	cur_aa_tcp=${_ct%% *}; cur_state=${_ct#* }
}

is_proj_streaming() {
	[ -f "$R/aa.active" ] && return 0
	[ "${cur_tcp:-0}" -gt 0 ] && return 0
	[ "${cur_aa_tcp:-0}" -gt 0 ] && return 0
	return 1
}

wl_bin() {
	for b in "$OM/b/iap2bt" "$OM/iap2/b/iap2bt" "$OM/iap2/iap2bt"; do
		[ -x "$b" ] && { echo "$b"; return 0; }
	done
	return 1
}

wl_q() {
	if [ -x /usr/sbin/wl ]; then
		/usr/sbin/wl -i wlan0 "$@" 2>&1 | tr '\n' ' ' | sed 's/[[:space:]]*$//'
		return 0
	fi
	wb=$(wl_bin) || return 0
	"$wb" wlcmd wlan0 "$@" 2>&1 | sed -n "s/.*reply='\([^']*\)'.*/\1/p" | tr '\n' ' '
}

proc_rss_kb() {
	[ -n "${1:-}" ] && [ -r "/proc/$1/status" ] || { echo 0; return; }
	awk '/^VmRSS:/ { print $2; found=1 } END { if (!found) print 0 }' "/proc/$1/status" 2>/dev/null
}

proc_fds() {
	[ -n "${1:-}" ] && [ -d "/proc/$1/fd" ] || { echo 0; return; }
	ls -1 "/proc/$1/fd" 2>/dev/null | wc -l | tr -d ' '
}

cpu_temp_c() {
	for tf in /sys/class/thermal/thermal_zone*/temp /sys/class/hwmon/hwmon*/temp1_input; do
		[ -r "$tf" ] || continue
		v=$(cat "$tf" 2>/dev/null)
		case "$v" in
			''|*[!0-9-]*) continue ;;
			*) echo $((v / 1000)); return ;;
		esac
	done
	echo "-"
}

cpu_mhz() {
	if [ -r /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq ]; then
		f=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 2>/dev/null)
		case "$f" in ''|*[!0-9]*) ;; *) echo $((f / 1000)); return ;; esac
	fi
	awk '/^cpu MHz/ { printf "%.0f\n", $4; exit }' /proc/cpuinfo 2>/dev/null || echo "-"
}

start_dbus_tap() {
	command -v dbus-monitor >/dev/null 2>&1 || return 0
	if [ -f "$DBUS_PIDF" ]; then
		dbp=$(cat "$DBUS_PIDF" 2>/dev/null)
		[ -n "$dbp" ] && kill -0 "$dbp" 2>/dev/null && return 0
	fi
	(
		sh -c 'echo $$ > "$1"; exec dbus-monitor --system \
			"interface='\''com.lge.car.micom.ihu'\''" \
			"interface='\''com.lge.car.micom.sys'\''" \
			"interface='\''com.lge.car.appmgr'\''" \
			"interface='\''com.lge.avn.appmanager.info'\''" \
			"sender='\''com.lge.car.appmgr'\''" \
			"path_namespace='\''/org/bluez'\''" \
			"interface='\''com.lge.bluetooth.service'\''"' _ "$DBUS_PIDF" 2>/dev/null | \
		while IFS= read -r line; do
			case "$line" in
				*"member=NotifySpeedValueEvent"*|*"member=NotifyETCPeriodicAVNStatusEvent"*) continue ;;
				"method "*|"signal "*|"error "*|*SerialPort*|*ConnectSPP*|*DisconnectSPP*|*AppCamera*|*AppProjection*|*Gear*|*RVC*|*Camera*)
					read -r up _ < /proc/uptime
					printf '[up %s] %s\n' "$up" "$line" >> "$DBUS_LOG"
					;;
			esac
		done
	) < /dev/null > /dev/null 2>&1 &
}

trim_ram_logs() {
	if [ -f "$DBUS_LOG" ]; then
		dsz=$(wc -c < "$DBUS_LOG" 2>/dev/null || echo 0)
		case "$dsz" in ''|*[!0-9]*) dsz=0 ;; esac
		if [ "$dsz" -gt 524288 ]; then
			tail -c 393216 "$DBUS_LOG" > "$DBUS_LOG.tmp" 2>/dev/null && mv -f "$DBUS_LOG.tmp" "$DBUS_LOG" 2>/dev/null
		fi
	fi
	if [ -f "$CPU_LOG" ] && [ "$(wc -c < "$CPU_LOG" 2>/dev/null || echo 0)" -gt 131072 ]; then
		tail -c 98304 "$CPU_LOG" > "$CPU_LOG.tmp" 2>/dev/null && mv -f "$CPU_LOG.tmp" "$CPU_LOG" 2>/dev/null
	fi
	if [ -f "$TELEM" ]; then
		tsz=$(wc -l < "$TELEM" 2>/dev/null || echo 0)
		case "$tsz" in ''|*[!0-9]*) tsz=0 ;; esac
		if [ "$tsz" -gt 4000 ]; then
			{ head -n 1 "$TELEM"; tail -n 3000 "$TELEM"; } > "$TELEM.tmp" 2>/dev/null && mv -f "$TELEM.tmp" "$TELEM" 2>/dev/null
		fi
	fi
}

# Which processes used the CPU since the last call: one line in $CPU_LOG, percent of ONE core each.
# Two small reads of /proc and one awk; nothing goes to flash from here. `cat` and not awk opens the
# stat files, because BusyBox awk stops at a process that has just ended.
cpu_sample() {
	{
		echo "T $(cut -d' ' -f1 "$PROC/uptime" 2>/dev/null)"
		grep -E '^(cpu|processes )' "$PROC/stat" 2>/dev/null
		cat "$PROC"/[0-9]*/stat 2>/dev/null
	} | awk '
		$1 == "T" { print; next }
		/^cpu[0-9]/ { cores++; next }
		$1 == "cpu" { for (i = 2; i <= 9; i++) all += $i; print "C", $5 + $6, all, $2 + $3, $4, $7 + $8; next }
		$1 == "processes" { print "F", $2; next }
		{ # pid (name, may hold spaces) state ppid ... utime stime ... starttime
			name = $0; sub(/^[0-9]+ \(/, "", name); sub(/\) [A-Za-z] .*$/, "", name); gsub(/[ \t]/, "_", name)
			rest = $0; sub(/^.*\) /, "", rest); split(rest, f, " ")
			print "P", $1 "/" f[20], f[12] + f[13], name
		}
		END { print "N", cores + 0 }' > "$W/cpu.new" 2>/dev/null
	if [ -s "$W/cpu.old" ]; then
		cat "$W/cpu.old" "$W/cpu.new" | awk '
			$1 == "T" { half++; t[half] = $2 }
			$1 == "C" { idle[half] = $2; all[half] = $3; us[half] = $4; sy[half] = $5; irq[half] = $6 }
			$1 == "F" { forks[half] = $2 }
			$1 == "N" { cores = $2 }
			$1 == "P" && half == 1 { was[$2] = $3 }
			$1 == "P" && half == 2 && $3 - was[$2] > 0 { use[$4] += $3 - was[$2]; seen += $3 - was[$2] }
			END {
				dt = t[2] - t[1]; da = all[2] - all[1]
				if (dt < 2 || da <= 0) exit
				line = sprintf("[up %.0f] %.0f s: CPU %.0f%% of %d cores busy, percent of one core:", t[2], dt, 100 - 100 * (idle[2] - idle[1]) / da, cores)
				for (k = 0; k < 8; k++) {
					top = ""
					for (n in use) if (top == "" || use[n] > use[top]) top = n
					if (top == "" || use[top] / dt < 1) break
					line = line sprintf(" %s %.0f", top, use[top] / dt)
					delete use[top]
				}
				# "other" is what no process alive at the end used: short-lived ones and the kernel itself
				k = 100 * cores / da; busy = k * (da - idle[2] + idle[1]); other = busy - seen / dt
				line = line sprintf(" | all %.0f = user %.0f + system %.0f + irq %.0f; other %.0f", busy, k * (us[2] - us[1]), k * (sy[2] - sy[1]), k * (irq[2] - irq[1]), other > 0 ? other : 0)
				if (forks[1] != "") line = line sprintf("; %.1f new processes/s", (forks[2] - forks[1]) / dt)
				print line
			}' >> "$CPU_LOG" 2>/dev/null
	fi
	mv -f "$W/cpu.new" "$W/cpu.old" 2>/dev/null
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
	for src in "$R/cpaac.log" "$R/hud-shim.log" "$R/state" "$R/cpaac.display" "$R/cpaac.ids" \
	           "$OM/iap2bt.log" "$OM/iap2-ap.log" "$OM/iap2-bridge-boot.log" "$OM/iap2-hudshim.log" \
	           "$TELEM" "$DBUS_LOG" "$CPU_LOG"; do
		[ -f "$src" ] && cp -f "$src" "$LASTD/$(basename "$src")" 2>/dev/null
	done
	date '+%Y-%m-%d %H:%M:%S' > "$LASTD/saved_at.txt" 2>/dev/null
	cut -d' ' -f1 /proc/uptime >> "$LASTD/saved_at.txt" 2>/dev/null
	chsmack -a '*' "$LASTD" "$LASTD"/* 2>/dev/null || true
}

TELEM_HDR="ts	up_s	load1	cpu_mhz	temp_c	mem_avail_kb	ap_pid	ap_rss_kb	ap_fds	iap2bt_pid	iap2bt_rss_kb	dash_pid	dash_rss_kb	freq	rssi_dbm	tx_mbps	rx_mbps	tx_retries	tx_fail	inact_ms	wlan_rx_drop	wlan_tx_drop	tcp7000	udp_rtp	glitches	hud_own	hud_drops	state"
if [ ! -s "$TELEM" ]; then
	printf '%s\n' "$TELEM_HDR" > "$TELEM" 2>/dev/null
fi

# fds_of <pid> -> _n
fds_of() {
	_n=0
	[ -n "$1" ] || return 0
	set -- "$PROC/$1/fd"/*
	[ "$1" = "${1%\*}" ] && _n=$#
}

# gl_tot and cur_glitch (the newest playout line with a real glitch) from the shim's log
read_glitches() {
	gl_tot=0; cur_glitch=""
	[ -r "$R/cpaac.log" ] || return 0
	grep 'glitches +' "$R/cpaac.log" 2>/dev/null | awk '
		{ l = $0 }
		!/glitches \+0 / && !/, 0 below zero,/ { bad = $0 }
		END { sub(/ session\).*/, "", l); sub(/.*\(/, "", l); print l + 0; print bad }' > "$W/gl" 2>/dev/null
	{ read -r gl_tot; read -r cur_glitch; } < "$W/gl"
}

# kline and smline: the newest kernel alert and Smack denial
read_kernel() {
	dmesg 2>/dev/null | grep -iE 'WLC_E_|ch_switch|segfault|oom-killer|Out of memory|Killed process|gpuHang|lsm=SMACK.*action=denied' |
		awk '/lsm=SMACK.*action=denied/ { s = $0; next } { k = $0 } END { print k; print s }' > "$W/kern" 2>/dev/null
	{ read -r kline; read -r smline; } < "$W/kern"
}

count_backtraces() {	# -> bt_cnt
	set -- /log_data/backtrace/*
	bt_cnt=$#; [ -e "$1" ] || bt_cnt=0
}

# How the radio receives the phone, -> radio (text) and radio_rssi. Asking the driver can hold up the
# stream (#61), so it is done only with diagnostics on, only when something has just gone wrong, and at
# most once a minute. bcmdhd has no station dump.
WL=/usr/sbin/wl
note_radio() {
	radio=""
	[ -f "$OM/iap2/diag" ] && [ -x "$WL" ] && is_bcmdhd_ap || return 0
	[ $((${ticks:-0} - ${radio_at:--20})) -ge 20 ] || return 0
	radio_at=${ticks:-0}
	_sta=$("$WL" -i wlan0 assoclist 2>/dev/null | sed -n 's/^assoclist  *//p' | head -n 1)
	if [ -z "$_sta" ]; then radio="radio: no phone on the hotspot"; return 0; fi
	radio_rssi=$("$WL" -i wlan0 rssi "$_sta" 2>/dev/null | sed -n 's/^\(-[0-9][0-9]*\).*/\1/p' | head -n 1)
	radio="radio: phone at ${radio_rssi:-?} dBm; $("$WL" -i wlan0 sta_info "$_sta" 2>/dev/null |
		grep -iE '^[[:space:]]*(idle|in network|tx (total|ucast|failures|pkts)|rate of last|rx (total|ucast|decrypt)|per antenna rssi)' |
		sed 's/^[[:space:]]*//; s/[[:space:]][[:space:]]*/ /g' | head -n 14 | tr '\n' ';')"
}

# "-" = not measured. The radio columns have a value only right after note_radio asked the driver, and
# with a USB Wi-Fi adapter, where `iw station dump` works.
append_telemetry_row() {
	mhz="-"; rd _v /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq
	case "$_v" in ''|*[!0-9]*) mhz=$(cpu_mhz) ;; *) mhz=$((_v / 1000)) ;; esac
	t_c="-"
	for _tf in /sys/class/thermal/thermal_zone*/temp /sys/class/hwmon/hwmon*/temp1_input; do
		rd _v "$_tf"
		case "$_v" in ''|*[!0-9-]*) ;; *) t_c=$((_v / 1000)); break ;; esac
	done
	fds_of "$ap_pid"; ap_fd=$_n
	read_glitches
	h_own=0; [ -f /run/om_hud_own ] && h_own=1
	_files=""
	for _f in loadavg uptime meminfo net/dev net/udp net/udp6 ${ap_pid:+$ap_pid/status} ${bt_pid:+$bt_pid/status} ${dc_pid:+$dc_pid/status}; do
		[ -r "$PROC/$_f" ] && _files="$_files $PROC/$_f"
	done
	[ -r "$R/hud-shim.log" ] && _files="$_files $R/hud-shim.log"
	[ -n "$sdump" ] && printf '%s\n' "$sdump" > "$W/sdump" && _files="$_files $W/sdump"
	# shellcheck disable=SC2086
	row=$(T_MHZ=$mhz T_C=$t_c T_AP=${ap_pid:-0} T_FD=$ap_fd T_BT=${bt_pid:-0} T_DC=${dc_pid:-0} T_FREQ=${freq:-0} \
		T_TCP=${cur_tcp:-0} T_GL=${gl_tot:-0} T_OWN=$h_own T_ST=${cur_state:-none} T_RSSI=${radio_rssi:--} \
		awk '
		function or_dash(v) { return v == "" ? "-" : v }
		FNR == 1 { n = split(FILENAME, p, "/"); f = p[n]; pid = p[n - 1] }
		f == "loadavg" { load = $1; next }
		f == "uptime" { up = $1; next }
		f == "meminfo" { if ($1 == "MemAvailable:") av = $2; else if ($1 == "MemFree:") fr = $2; else if ($1 == "Cached:") ca = $2; next }
		f == "status" { if ($1 == "VmRSS:") rss[pid] = $2; next }
		f == "udp" || f == "udp6" { if (FNR > 1) udp++; next }
		f == "dev" { if (sub(/^ *wlan0:/, "")) { rxd = $4; txd = $12 } next }
		f == "hud-shim.log" { if (match($0, /\] [0-9]+ nav write\(s\) left out/)) { hud = substr($0, RSTART + 2) + 0; got = 1 } if (index($0, "left out ")) lo++; next }
		f == "sdump" {
			if ($1 == "signal:") sig = $2; else if ($1 == "tx" && $2 == "bitrate:") tx = $3; else if ($1 == "rx" && $2 == "bitrate:") rx = $3
			else if ($1 == "tx" && $2 == "retries:") re = $3; else if ($1 == "tx" && $2 == "failed:") fa = $3; else if ($1 == "inactive") ina = $3
		}
		END {
			E = "T_"; st = ENVIRON[E "ST"]; gsub(/[ \t]/, "_", st)
			ap = ENVIRON[E "AP"]; bt = ENVIRON[E "BT"]; dc = ENVIRON[E "DC"]
			if (sig == "") sig = ENVIRON[E "RSSI"]
			if (!av) av = fr + ca
			if (!got) hud = lo + 0
			printf "%s\t%s\t%s\t%s\t%d\t", or_dash(up), or_dash(load), ENVIRON[E "MHZ"], ENVIRON[E "C"], av
			printf "%s\t%d\t%s\t%s\t%d\t%s\t%d\t", ap, rss[ap], ENVIRON[E "FD"], bt, rss[bt], dc, rss[dc]
			printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t", ENVIRON[E "FREQ"], or_dash(sig), or_dash(tx), or_dash(rx), or_dash(re), or_dash(fa), or_dash(ina)
			printf "%d\t%d\t%s\t%d\t%s\t%s\t%d\t%s\n", rxd, txd, ENVIRON[E "TCP"], udp, ENVIRON[E "GL"], ENVIRON[E "OWN"], hud, st
		}' $_files 2>/dev/null)
	radio_rssi=""
	[ -n "$row" ] || return 0	# a process ended while it was read; the next row is 9 s away
	row="$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null || echo "-")	$row"

	printf '%s\n' "$row" >> "$TELEM" 2>/dev/null

	for m in $(usb_mounts); do
		if [ -f "$m/flight-box" ]; then
			if [ ! -s "$m/FLIGHT-TELEMETRY.tsv" ]; then
				mount -o remount,rw "$m" 2>/dev/null || true
				printf '%s\n' "$TELEM_HDR" > "$m/FLIGHT-TELEMETRY.tsv" 2>/dev/null
			fi
			printf '%s\n' "$row" >> "$m/FLIGHT-TELEMETRY.tsv" 2>/dev/null
		fi
	done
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
		echo "-- processes, CPU, thermal & memory --"
		echo "  loadavg: $(cat /proc/loadavg 2>/dev/null)  cpu_mhz: $(cpu_mhz)  temp_c: $(cpu_temp_c)"
		_app=$(pidof AppProjection 2>/dev/null | awk '{print $1}')
		_btp=$(cat "$R/pid" 2>/dev/null)
		_vbp=$(pidof vbtd vbtd-51 2>/dev/null | awk '{print $1}')
		_mmp=$(pidof micommanager_userspace 2>/dev/null | awk '{print $1}')
		_dcp=$(pidof dashcam 2>/dev/null | awk '{print $1}')
		_cam=$(pidof AppCamera 2>/dev/null | awk '{print $1}')
		echo "  AppProjection: ${_app:-NONE} (rss=$(proc_rss_kb "$_app")KB fds=$(proc_fds "$_app"))  iap2bt: ${_btp:-none} (alive=$(kill -0 "${_btp:-0}" 2>/dev/null && echo yes || echo NO) rss=$(proc_rss_kb "$_btp")KB)"
		echo "  vbtd: ${_vbp:-NONE}  micommanager: ${_mmp:-NONE} (hudshim=$([ -n "$_mmp" ] && grep -q 'libdlt.real.so' "/proc/$_mmp/maps" 2>/dev/null && echo ON || echo off))  dashcam: ${_dcp:-none} (rss=$(proc_rss_kb "$_dcp")KB)  AppCamera: ${_cam:-none}"
		tail -n 3 "$CPU_LOG" 2>/dev/null | sed 's/^/  /'
		free 2>/dev/null | sed 's/^/  /'
		echo "-- Wi-Fi (wlan0) & RF --"
		wpa_cli -p "$(wpa_ctrl_dir)" -i wlan0 status 2>/dev/null | grep -E '^(wpa_state|freq|ssid|bssid|ip_address)=' | tr '\n' ' '; echo ""
		if ! is_proj_streaming; then
			echo "  chanspec=$(wl_q chanspec) chanim_mode=$(wl_q chanim_mode) mpc=$(wl_q mpc) wme_apsd=$(wl_q wme_apsd) scansuppress=$(wl_q scansuppress)"
			command -v wl >/dev/null 2>&1 && wl -i wlan0 chanim_stats 2>/dev/null | head -n 5 | sed 's/^/  /'
		else
			echo "  (live wl RF ioctls skipped while projection stream is active)"
		fi
		ip addr show dev wlan0 2>/dev/null | sed 's/^/  /'
		if ! is_bcmdhd_ap && ! is_proj_streaming; then
			iw dev wlan0 station dump 2>/dev/null | grep -E 'Station|signal:|signal avg:|tx bitrate:|rx bitrate:|tx retries:|tx failed:|rx drop|connected time:|inactive time:' | sed 's/^/  /'
		fi
		echo "-- Projection sockets (:7000 AirPlay + :5288 AA TCP + ALSA PCM state) --"
		for tf in /proc/net/tcp /proc/net/tcp6; do
			awk 'NR>1 && ($2 ~ /:(1B58|14A8)$/ || $3 ~ /:(1B58|14A8)$/) { print "  " $2 " <-> " $3 " st=" $4 " tx_rx_q=" $5 }' "$tf" 2>/dev/null
		done
		for as in /proc/asound/card*/pcm*p/sub0/status; do
			[ -r "$as" ] || continue
			st_line=$(head -n 4 "$as" 2>/dev/null | tr '\n' ' ')
			case "$st_line" in *RUNNING*|*XRUN*|*DRAINING*) echo "  $as: $st_line" ;; esac
		done
		echo "-- Cluster / HUD TBT & libhudshim --"
		echo "  om_hud_own=$([ -f /run/om_hud_own ] && echo ACTIVE || echo idle)  hudshim.off=$([ -f "$R/hudshim.off" ] && echo SET || echo clear)"
		tail -n 6 "$R/hud-shim.log" 2>/dev/null | sed 's/^/  /'
		grep 'hud:' "$OM/iap2bt.log" 2>/dev/null | tail -n 8 | sed 's/^/  /'
		echo "-- iap2bt state & log tail --"
		grep -v '^tap_event' "$R/state" 2>/dev/null | tail -n 15 | sed 's/^/  /'
		tail -n 25 "$OM/iap2bt.log" 2>/dev/null | sed 's/^/  /'
		echo "-- cpaac.log tail --"
		grep '^\[' "$R/cpaac.log" 2>/dev/null | tail -n 20 | sed 's/^/  /'
		echo "-- vbt.log SPP/BT tail --"
		newest_vbt=$(ls -1t /log_data/BT/vbt*.log 2>/dev/null | head -n 1)
		if [ -n "$newest_vbt" ] && [ -r "$newest_vbt" ]; then
			tail -c 32768 "$newest_vbt" 2>/dev/null | grep -aE 'BrcmSpp|ListenSPP|ConnectSPP|DisconnectSPP|BSA_DG_|Tx Flow|Authentication|RejectPairing|ACL' 2>/dev/null | tail -n 12 | sed 's/^/  /'
		fi
		if [ -s "$DBUS_LOG" ]; then
			echo "-- D-Bus tap tail --"
			tail -n 15 "$DBUS_LOG" 2>/dev/null | sed 's/^/  /'
		fi
		echo "-- dmesg Wi-Fi/USB/Smack/crash tail --"
		dmesg 2>/dev/null | grep -iE 'WLC_E_|ch_switch|deauth|disassoc|softap|start_ap|bcmdhd|segfault|oom|killed process|backtrace|gpuHang|xhci|smack' | tail -n 20 | sed 's/^/  /'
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
			# Same privacy filter as the bug report; without it, nothing goes to the stick.
			for _rf in "$m/scripts/collect_logs.sh" "$OM/iap2/collect_logs.sh"; do
				[ -f "$_rf" ] || continue
				sh "$_rf" --redact-stdin < "$tmp" >> "$m/FLIGHT-LIVE.log" 2>/dev/null
				break
			done
			sync 2>/dev/null || true
		fi
	done
	rm -f "$tmp" 2>/dev/null
}

# Copy the shim's "audio glitch:" lines (one per glitch, with margin / packet age / read gap) that
# came since the last look into $FLOG. Only the lines, not a full snapshot: this runs mid-drive, and
# a glitch with 0 reads below zero gets no AUDIO_GLITCH event. At most 10 lines a time.
note_glitches() {
	_gn=$(grep -c '\] audio glitch: ' "$R/cpaac.log" 2>/dev/null)
	case "$_gn" in ''|*[!0-9]*) _gn=0 ;; esac
	[ "$_gn" -lt "${seen_glitches:-0}" ] && seen_glitches=0	# cpaac.log was started again
	_new=$((_gn - ${seen_glitches:-0}))
	seen_glitches=$_gn
	[ "$_new" -gt 0 ] || return 0
	cpu_sample	# what ran in the seconds around it
	note_radio
	[ "$_new" -gt 10 ] && _more=" (last 10 shown)" && _new=10 || _more=""
	{
		echo ""
		echo "[$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null) | up $(cut -d' ' -f1 /proc/uptime 2>/dev/null)s] NOTE=GLITCH_LINES$_more | load $(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)"
		grep '\] audio glitch: ' "$R/cpaac.log" 2>/dev/null | tail -n "$_new" | sed 's/^/  /'
		tail -n 1 "$CPU_LOG" 2>/dev/null | sed 's/^/  /'
		[ -z "${radio:-}" ] || echo "  $radio"
		grep 'vbtd: AutoConnectable drifted' "$OM/iap2bt.log" 2>/dev/null | tail -n 1 | sed 's/^/  last: /'
	} >> "$FLOG" 2>/dev/null
	chmod 666 "$FLOG" 2>/dev/null
	chsmack -a '*' "$FLOG" 2>/dev/null || true
	trim_flog
}

start_dbus_tap
cpu_sample

# Seed initial baseline state in RAM
prev_ap_pid=$(pidof AppProjection 2>/dev/null | awk '{print $1}')
prev_bt_pid=$(cat "$R/pid" 2>/dev/null); [ -n "$prev_bt_pid" ] && ! kill -0 "$prev_bt_pid" 2>/dev/null && prev_bt_pid=""
prev_vbtd_pid=$(pidof vbtd vbtd-51 vbtd-63 2>/dev/null | awk '{print $1}')
prev_dc_pid=$(pidof dashcam 2>/dev/null | awk '{print $1}')
prev_state=$(grep -v '^tap_event' "$R/state" 2>/dev/null | tail -n 1)
prev_wpa=$(wpa_cli -p "$(wpa_ctrl_dir)" -i wlan0 status 2>/dev/null)
prev_wpa_state=$(printf '%s\n' "$prev_wpa" | sed -n 's/^wpa_state=//p' | head -n 1)
prev_freq=$(printf '%s\n' "$prev_wpa" | sed -n 's/^freq=//p' | head -n 1)
prev_ll6=$(ip -6 addr show dev wlan0 2>/dev/null | grep -c 'scope link' || true)
if is_bcmdhd_ap; then
	prev_sta=""
else
	prev_sta=$(iw dev wlan0 station dump 2>/dev/null | awk '/^Station /{print $2}' | tr '\n' ' ')
fi
prev_sig=""
prev_rate=""
weak_rssi_logged=0
read_links
prev_tcp=$cur_tcp
count_backtraces; prev_bt_cnt=$bt_cnt
read_kernel; prev_kline=$kline; prev_smack=$smline
prev_glitch=$(grep 'glitches +' "$R/cpaac.log" 2>/dev/null | grep -v 'glitches +0 ' | tail -n 1)
prev_hud_own=0; [ -f /run/om_hud_own ] && prev_hud_own=1
newest_vbt=$(ls -1t /log_data/BT/vbt*.log 2>/dev/null | head -n 1)
prev_vbt_alert=""
[ -n "$newest_vbt" ] && prev_vbt_alert=$(tail -c 16384 "$newest_vbt" 2>/dev/null | grep -aE 'UIPC Tx Flow On|Authentication Failure|RejectPairingProjection' 2>/dev/null | tail -n 1)

fw_ver=$(cat /etc/version.txt 2>/dev/null | tr '\n' ' ')
record_event "WATCH_START" "flight_watch omni-logger active (pid $$, fw=${fw_ver:-?}, ap=${prev_ap_pid:-none}, iap2bt=${prev_bt_pid:-none}, freq=${prev_freq:-none}, state=${prev_state:-none})"

ticks=0
while :; do
	sleep 3
	ticks=$((ticks + 1))

	# 1. AppProjection crash / restart (note if reverse camera / AppCamera was active)
	ap_pid=$prev_ap_pid
	same_proc "$ap_pid" AppProjection || ap_pid=$(pidof AppProjection 2>/dev/null | awk '{print $1}')
	if [ "$ap_pid" != "$prev_ap_pid" ]; then
		cam_note=""
		[ -s "$DBUS_LOG" ] && cam_note=$(tail -n 8 "$DBUS_LOG" 2>/dev/null | grep -iE 'Camera|RVC|Gear' | tail -n 1)
		if [ -n "$prev_ap_pid" ] && [ -z "$ap_pid" ]; then
			save_session_logs
			record_event "APP_PROJECTION_DOWN" "AppProjection exited (was pid $prev_ap_pid)${cam_note:+ | dbus: $cam_note}"
		elif [ -n "$prev_ap_pid" ] && [ -n "$ap_pid" ]; then
			save_session_logs
			record_event "APP_PROJECTION_RESTART" "AppProjection PID changed $prev_ap_pid -> $ap_pid${cam_note:+ | dbus: $cam_note}"
		elif [ -z "$prev_ap_pid" ] && [ -n "$ap_pid" ]; then
			record_event "APP_PROJECTION_UP" "AppProjection started (pid $ap_pid)"
		fi
		prev_ap_pid=$ap_pid
	fi

	# 2. iap2bt daemon health
	rd bt_pid "$R/pid"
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

	# 3. vbtd & dashcam health (+ one-shot trial self-heal once shim + bridge stabilize after multi-stage EV6 startup)
	vbtd_p=$prev_vbtd_pid
	same_proc "$vbtd_p" vbtd vbtd-51 vbtd-63 || vbtd_p=$(pidof vbtd vbtd-51 vbtd-63 2>/dev/null | awk '{print $1}')
	if [ "${trial_healed:-0}" -eq 0 ] && [ "$ticks" -ge 3 ] && [ -n "$ap_pid" ] && [ -n "$bt_pid" ]; then
		if grep -q "loaded into pid $ap_pid " "$R/cpaac.log" 2>/dev/null || \
		   grep -q 'libCarPlayAppFramework\.real\.so' "/proc/$ap_pid/maps" 2>/dev/null; then
			trial_healed=1
			if [ -f "$OM/iap2/boot.trial" ] && [ "$(tr -d '\r\n ' < "$OM/iap2/boot.trial" 2>/dev/null)" != "0" ]; then
				echo 0 > "$OM/iap2/boot.trial" 2>/dev/null || true
				record_event "BOOT_TRIAL_RESET" "AppProjection pid $ap_pid stabilized with libcpaac.so + iap2bt pid $bt_pid -> reset boot.trial to 0"
			fi
			_mmp=$(pidof micommanager_userspace 2>/dev/null | awk '{print $1}')
			if [ -n "$_mmp" ] && grep -q 'libdlt\.real\.so' "/proc/$_mmp/maps" 2>/dev/null && \
			   [ -f "$OM/iap2/hudshim.trial" ] && [ "$(tr -d '\r\n ' < "$OM/iap2/hudshim.trial" 2>/dev/null)" != "0" ]; then
				echo 0 > "$OM/iap2/hudshim.trial" 2>/dev/null || true
			fi
		fi
	fi
	if [ "$vbtd_p" != "$prev_vbtd_pid" ]; then
		if [ -n "$prev_vbtd_pid" ]; then
			record_event "VBTD_CHANGE" "vbtd PID changed ${prev_vbtd_pid:-none} -> ${vbtd_p:-NONE}"
		fi
		prev_vbtd_pid=$vbtd_p
	fi

	dc_pid=$prev_dc_pid
	if ! same_proc "$dc_pid" dashcam; then
		# most cars have none: look every 15 s
		if [ -n "$dc_pid" ] || [ $((ticks % 5)) -eq 0 ]; then dc_pid=$(pidof dashcam 2>/dev/null | awk '{print $1}'); fi
	fi
	if [ "$dc_pid" != "$prev_dc_pid" ]; then
		if [ -n "$prev_dc_pid" ] || [ -n "$dc_pid" ]; then
			record_event "DASHCAM_CHANGE" "dashcam PID changed ${prev_dc_pid:-none} -> ${dc_pid:-NONE}"
		fi
		prev_dc_pid=$dc_pid
	fi

	# 4. Tunnel & session milestones (/run/iap2bt/state) + TBT guidance transitions (/run/om_hud_own)
	read_links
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
			*ui_switch*|*connect_after_bt*|*connect_early*|*tx_fail*)
				record_event "RECONNECT_TRY" "Bridge milestone: $cur_state (was ${prev_state:-none})"
				;;
		esac
		prev_state=$cur_state
	fi

	cur_hud_own=0; [ -f /run/om_hud_own ] && cur_hud_own=1
	if [ "$cur_hud_own" != "$prev_hud_own" ]; then
		# Do NOT trigger heavy record_event (which runs wl ioctls + disk writes) during active
		# navigation/rerouting transitions (#61); telemetry.tsv already records hud_own every 9 s.
		prev_hud_own=$cur_hud_own
	fi

	# 5. AirPlay (:7000) and Wireless AA (:5288) connections: counted by read_links above (zero radio ioctls)

	# 6. Wi-Fi AP, autonomous channel switch, IPv6 link-local, and station RF link
	# While audio/video projection is actively streaming and wlan0 operstate is UP, skip periodic
	# wpa_cli / iw / ip subprocesses so we never stall bcmdhd's PCIe control ring mid-stream (#61).
	rd wlan_oper /sys/class/net/wlan0/operstate
	sdump=""
	if is_proj_streaming && [ "$wlan_oper" = "up" ] && [ $((ticks % 20)) -ne 0 ]; then
		wpa_state=${prev_wpa_state:-COMPLETED}
		freq=${prev_freq:-0}
	else
		wpa=$(wpa_cli -p "$(wpa_ctrl_dir)" -i wlan0 status 2>/dev/null)
		wpa_state=$(printf '%s\n' "$wpa" | sed -n 's/^wpa_state=//p' | head -n 1)
		freq=$(printf '%s\n' "$wpa" | sed -n 's/^freq=//p' | head -n 1)
		if [ "$wpa_state" != "$prev_wpa_state" ]; then
			if [ "$prev_wpa_state" = "COMPLETED" ] || [ "$prev_wpa_state" = "ENABLED" ]; then
				if [ "$wpa_state" != "COMPLETED" ] && [ "$wpa_state" != "ENABLED" ]; then
					save_session_logs
					record_event "WIFI_AP_DOWN" "wlan0 AP left $prev_wpa_state -> ${wpa_state:-DOWN} (was freq=${prev_freq:-?})"
				fi
			elif [ "$wpa_state" = "COMPLETED" ] || [ "$wpa_state" = "ENABLED" ]; then
				[ -n "$prev_wpa_state" ] && record_event "WIFI_AP_UP" "wlan0 AP back $wpa_state on freq=${freq:-?}"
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
	fi

	if ! is_bcmdhd_ap && ! is_proj_streaming; then
		sdump=$(iw dev wlan0 station dump 2>/dev/null)
		cur_sta=$(printf '%s\n' "$sdump" | awk '/^Station /{print $2}' | tr '\n' ' ')
		if [ -n "$cur_sta" ]; then
			sig=$(printf '%s\n' "$sdump" | sed -n 's/^[[:space:]]*signal:[[:space:]]*\(.*\)/\1/p' | head -n 1)
			rate=$(printf '%s\n' "$sdump" | sed -n 's/^[[:space:]]*tx bitrate:[[:space:]]*\(.*\)/\1/p' | head -n 1)
			[ -n "$sig" ] && prev_sig=$sig
			[ -n "$rate" ] && prev_rate=$rate
			sig_num=$(printf '%s' "${sig:-0}" | awk '{print $1}')
			case "$sig_num" in
				-[0-9]*)
					if [ "$sig_num" -le -78 ] && [ "$weak_rssi_logged" -eq 0 ]; then
						weak_rssi_logged=1
						record_event "WIFI_RSSI_WEAK" "Wi-Fi RSSI dropped to ${sig_num} dBm (tx='${rate:-?}')"
					elif [ "$sig_num" -ge -72 ]; then
						weak_rssi_logged=0
					fi
					;;
			esac
		else
			weak_rssi_logged=0
		fi
		if [ "$cur_sta" != "$prev_sta" ]; then
			if [ -n "$prev_sta" ] && [ -z "$cur_sta" ]; then
				save_session_logs
				record_event "WIFI_STA_DISASSOC" "Wi-Fi disassociated (${prev_sta% }) last_signal='${prev_sig:-?}' last_tx='${prev_rate:-?}'"
			elif [ -z "$prev_sta" ] && [ -n "$cur_sta" ]; then
				record_event "WIFI_STA_ASSOC" "Wi-Fi associated (${cur_sta% }) signal='${prev_sig:-?}'"
			fi
			prev_sta=$cur_sta
		fi
	fi

	if [ "${prev_tcp:-0}" -gt 0 ] && [ "${cur_tcp:-0}" -eq 0 ]; then
		note_radio
		save_session_logs
		record_event "AIRPLAY_TCP_CLOSED" "All established TCP :7000 AirPlay connections closed (was $prev_tcp)${radio:+ | $radio}"
	elif [ "${prev_tcp:-0}" -eq 0 ] && [ "${cur_tcp:-0}" -gt 0 ]; then
		record_event "AIRPLAY_TCP_OPEN" "AirPlay TCP :7000 connection established ($cur_tcp active)"
	fi
	prev_tcp=$cur_tcp

	# 7. Every 9 s: append telemetry row + check audio glitches, BT SPP flow stalls, Smack, crashes & kernel alerts
	if [ $((ticks % 3)) -eq 0 ]; then
		start_dbus_tap
		append_telemetry_row
		[ $((ticks % 21)) -eq 0 ] && { cpu_sample; trim_ram_logs; }

		if [ -n "$cur_glitch" ] && [ "$cur_glitch" != "$prev_glitch" ]; then
			save_session_logs
			record_event "AUDIO_GLITCH" "$cur_glitch"
			prev_glitch=$cur_glitch
		fi
		note_glitches

		newest_vbt=$(ls -1t /log_data/BT/vbt*.log 2>/dev/null | head -n 1)
		if [ -n "$newest_vbt" ] && [ -r "$newest_vbt" ]; then
			vbt_al=$(tail -c 16384 "$newest_vbt" 2>/dev/null | grep -aE 'UIPC Tx Flow On|Authentication Failure|RejectPairingProjection' 2>/dev/null | tail -n 1)
			if [ -n "$vbt_al" ] && [ "$vbt_al" != "$prev_vbt_alert" ]; then
				record_event "BT_SPP_ALERT" "$vbt_al"
				prev_vbt_alert=$vbt_al
			fi
		fi

		count_backtraces
		if [ "$bt_cnt" != "$prev_bt_cnt" ] && [ "${bt_cnt:-0}" -gt "${prev_bt_cnt:-0}" ]; then
			save_session_logs
			record_event "NEW_CRASH_BACKTRACE" "New crash dump appeared in /log_data/backtrace ($prev_bt_cnt -> $bt_cnt)"
		fi
		prev_bt_cnt=$bt_cnt

		read_kernel
		if [ -n "$kline" ] && [ "$kline" != "$prev_kline" ]; then
			record_event "KERNEL_ALERT" "$kline"
			prev_kline=$kline
		fi

		if [ -n "$smline" ] && [ "$smline" != "$prev_smack" ]; then
			record_event "SMACK_DENIAL" "$smline"
			prev_smack=$smline
		fi
	fi

	# 8. Every 10 minutes (200 * 3 s) while CarPlay or Wireless AA TCP is active: persist tmpfs session logs across ignition-off
	if [ $((ticks % 200)) -eq 0 ] && is_proj_streaming; then
		save_session_logs
	fi
done
