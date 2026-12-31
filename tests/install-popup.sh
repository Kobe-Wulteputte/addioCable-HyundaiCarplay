#!/bin/sh
# The messages on the screen during a USB install: when payload.sh sends which one, and what is in them.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
mkdir -p "$tmp/bin" "$tmp/t"
# dbus-send stand-in: decodes the message to "<ms> <title> | <body>"
cat > "$tmp/bin/dbus-send" <<EOF
#!/bin/sh
for a in "\$@"; do case "\$a" in array:byte:*) l=\${a#array:byte:} ;; esac; done
f=\$(echo "\$l" | awk -F, '{ t = \$21 + 256 * \$22; b = \$25 + 256 * \$26; if (NF != 40 + t + b) printf "BAD LENGTH "
	printf "%d ", \$17 + 256 * \$18; for (i = 41; i <= NF; i++) { if (i == 41 + t) printf " | "; printf "\\\\%03o", \$i } }')
printf "\$f\n" >> "$tmp/popups"
EOF
for c in mount systemctl chsmack; do printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/$c"; done
command -v sha256sum > /dev/null || printf '#!/bin/sh\nexec shasum -a 256 "$@"\n' > "$tmp/bin/sha256sum"
chmod +x "$tmp"/bin/*
PATH=$tmp/bin:$PATH; export PATH
DBUS_SESSION_BUS_ADDRESS=test; export DBUS_SESSION_BUS_ADDRESS

# --- the texts, in each language ---
for l in en de fr it sv tr pl sk es; do
	mkdir -p "$tmp/om/iap2"; echo "LANG=$l" > "$tmp/om/iap2/lang.conf"; : > "$tmp/popups"
	for st in start "done" failed; do COLLECT_RW_OM="$tmp/om" sh scripts/collect_logs.sh --install-popup "$st" v1.2.65 "$tmp"; done
	[ "$(wc -l < "$tmp/popups")" -eq 3 ] || fail "$l: $(cat "$tmp/popups")"
	[ "$(grep -c 'addioCable v1.2.65' "$tmp/popups")" -eq 3 ] || fail "$l: no version: $(cat "$tmp/popups")"
	! grep -q 'BAD LENGTH' "$tmp/popups" || fail "$l: wrong lengths"
	head -n 1 "$tmp/popups" | grep -q '^60000 ' || fail "$l: how long: $(head -n 1 "$tmp/popups")"
	[ "$l" = en ] || ! grep -q 'screen' "$tmp/popups" || fail "$l: English text"
done
grep -q '^60000 Instalando addioCable v1.2.65 | No toque nada' "$tmp/popups" || fail "text: $(cat "$tmp/popups")"

# --- when payload.sh sends them (its restart of the unit is replaced: this must never restart a computer) ---
sed -e "s|/tmp/|$tmp/t/|g; s|/rw_data|$tmp/rw|g; s|/etc/systemd|$tmp/etc|g; s|/run/|$tmp/t/|g" \
	-e 's|^reboot_hu() {$|reboot_hu() { echo reboot >> "'"$tmp"'/popups"; return 0|' usb-control/payload.sh > "$tmp/payload.sh"
grep -q '^reboot_hu() { echo reboot' "$tmp/payload.sh" || fail "reboot_hu not replaced"
stick() {	# <preflight status>
	rm -rf "${tmp:?}/usb" "${tmp:?}/rw"; mkdir -p "$tmp/usb/iap2" "$tmp/usb/scripts" "$tmp/rw"; : > "$tmp/popups"
	cp "$tmp/payload.sh" "$tmp/usb/payload.sh"; echo "exit $1" > "$tmp/usb/scripts/preflight.sh"
	echo 'ADDIO_VERSION=v1.2.65   # x' > "$tmp/usb/iap2/iap2_bridge.sh"
	: > "$tmp/usb/iap2/iap2bt"; : > "$tmp/usb/iap2/libcpaac.so"; : > "$tmp/usb/deploy"
	cp scripts/collect_logs.sh "$tmp/usb/iap2/"
	( cd "$tmp/usb/iap2" && sha256sum iap2_bridge.sh iap2bt libcpaac.so > "$tmp/sums" && mv "$tmp/sums" SHA256SUMS )
}
seen() { sleep 1; sed 's/ |.*//; s/^[0-9]* //' "$tmp/popups" | LC_ALL=C sort | tr '\n' ';'; }
run() { st=0; env "$@" sh "$tmp/usb/payload.sh" "$tmp/usb" > "$tmp/out" 2>&1 || st=$?; }

stick 0; run A=1
[ $st -eq 0 ] || fail "install: $(cat "$tmp/out" "$tmp/usb/CONTROL.log")"
got=$(seen)
[ "$got" = "Installing addioCable v1.2.65;Installing addioCable v1.2.65;addioCable v1.2.65 installed;reboot;" ] || fail "install: $got"

stick 1; run A=1; got=$(seen)
[ $st -eq 1 ] && [ "$got" = "Installing addioCable v1.2.65;addioCable v1.2.65 was not installed;" ] || fail "refused: $st $got"

# a damaged file on the stick
stick 0; echo x >> "$tmp/usb/iap2/iap2bt"; run A=1; got=$(seen)
case "$st $got" in "1 "*"was not installed;") ;; *) fail "bad file: $st $got" ;; esac

# run by IONIQ Tools, which says itself that it starts and what was left out
stick 1; run IONIQAIO_FROM_IQ=1; got=$(seen)
[ $st -eq 1 ] && [ -z "$got" ] || fail "from IONIQ Tools, refused: $st $got"
stick 0; run IONIQAIO_FROM_IQ=1; got=$(seen)
[ "$got" = "Installing addioCable v1.2.65;addioCable v1.2.65 installed;reboot;" ] || fail "from IONIQ Tools: $got"

# no marker: nothing on the screen
stick 0; mv "$tmp/usb/deploy" "$tmp/usb/deploy.done"; run A=1; got=$(seen)
[ -z "$got" ] || fail "without a marker: $got"

# post-install stick left plugged in across reboot (<75 s uptime): skips cold-boot dump, keeps collect-keep armed,
# and collects logs + shows popup on every subsequent insert during the drive
stick 0; cp scripts/collect_logs.sh "$tmp/usb/scripts/collect_logs.sh"; run A=1
[ -f "$tmp/usb/collect-keep" ] && [ "$(cat "$tmp/usb/collect-keep")" = "auto-post-deploy" ] || fail "deploy did not arm collect-keep"
: > "$tmp/popups"; echo "25.40 10.00" > "$tmp/uptime"
run UPTIME_FILE="$tmp/uptime"; got=$(seen)
[ -z "$got" ] && [ "$(cat "$tmp/usb/collect-keep")" = "auto" ] || fail "cold-boot stick left inserted should skip dump: $got"
echo "180.00 90.00" > "$tmp/uptime"
: > "$tmp/popups"; run UPTIME_FILE="$tmp/uptime"; got1=$(seen)
: > "$tmp/popups"; run UPTIME_FILE="$tmp/uptime"; got2=$(seen)
case "$got1" in *Logs*|*logs*|*report*) ;; *) fail "first re-insert did not show collect popup: $got1" ;; esac
[ "$got1" = "$got2" ] && [ -f "$tmp/usb/collect-keep" ] || fail "second re-insert did not keep collecting: $got1 vs $got2"
: > "$tmp/popups"; : > "$tmp/usb/margin-on"; run UPTIME_FILE="$tmp/uptime"; got3=$(seen)
[ -z "$got3" ] && [ -f "$tmp/usb/margin-on.done" ] && [ -f "$tmp/usb/collect-keep" ] || fail "toggle marker on auto-armed stick ran unrequested collect: $got3"

# the stick stays in the car: no collection at the next start either, only when it is put in later
echo "14.00 5.00" > "$tmp/uptime"; : > "$tmp/popups"; run UPTIME_FILE="$tmp/uptime"; got=$(seen)
[ -z "$got" ] && [ "$(cat "$tmp/usb/collect-keep")" = auto ] || fail "a stick that stays in collects at every start: $got"
echo 1 > "$tmp/usb/collect-keep"; run UPTIME_FILE="$tmp/uptime"; got=$(seen)
[ -n "$got" ] || fail "collect-keep of a person must count at a start too"

# looking for markers starts no programs for every file: it was some 3000 for a stick with nothing to do, 2 minutes in the car
stick 0; rm "$tmp/usb/deploy"; mkdir -p "$tmp/cnt" "$tmp/rw/om/iap2"; : > "$tmp/rw/om/iap2/autostart"; : > "$tmp/calls"
for c in basename tr; do printf '#!/bin/sh\necho x >> "%s/calls"\nexec %s "$@"\n' "$tmp" "$(command -v $c)" > "$tmp/cnt/$c"; chmod +x "$tmp/cnt/$c"; done
for f in INSTALL.log LICENSE NOTICE.md README-FIRST.txt SHA256SUMS SINON.log LOGS-READY.txt addioCable-bugreport.txt addioCable-logs.tar.gz deploy-all.done; do : > "$tmp/usb/$f"; done
run PATH="$tmp/cnt:$PATH"; n=$(wc -l < "$tmp/calls")
grep -q 'no marker - nothing to do' "$tmp/usb/CONTROL.log" && [ "$n" -lt 300 ] || fail "$n programs only to look for markers"

# back to the defaults of the Wi-Fi, alone and with an install
for m in alone deploy; do
	stick 0; [ $m = deploy ] || rm "$tmp/usb/deploy"; mkdir -p "$tmp/rw/om/iap2"
	for f in ampdu_lowlat ampdu_stock ampdu_txaggr_on; do : > "$tmp/rw/om/iap2/$f"; done
	: > "$tmp/usb/Ampdu-Default"; run A=1
	[ -z "$(ls "$tmp/rw/om/iap2" | grep ampdu)" ] && [ ! -e "$tmp/usb/Ampdu-Default" ] || fail "ampdu-default $m"
done

# --- a setting on the same stick: both are done, with one insert ---
installed() { [ -f "$tmp/rw/om/iap2/iap2_bridge.sh" ] && [ -f "$tmp/usb/deploy.done" ]; }
for m in lang-pl diag-on frames-on delay-on margin-on smooth-off altopus48-on alertpcm-on aa-precond-on lane-info; do
	stick 0; : > "$tmp/usb/$m"; run A=1
	installed || fail "deploy + $m: not installed: $(cat "$tmp/usb/CONTROL.log")"
	case "$m" in
	lane-info) [ -f "$tmp/usb/$m" ] || fail "deploy + $m: the marker is for the next insert" ;;
	*) [ -f "$tmp/usb/$m.done" ] || fail "deploy + $m: the setting was left out" ;;
	esac
	[ "$m" != alertpcm-on ] || [ -f "$tmp/rw/om/iap2/alertpcm" ] || fail "alertpcm-on is lost in the install"
done
stick 0; mkdir -p "$tmp/rw/om/iap2"; : > "$tmp/rw/om/iap2/alertpcm"; run A=1
installed && [ ! -f "$tmp/rw/om/iap2/alertpcm" ] || fail "an old alertpcm must go with an install"

# a setting alone: no install
stick 0; rm "$tmp/usb/deploy"; : > "$tmp/usb/margin-on"; run A=1
[ -f "$tmp/usb/margin-on.done" ] && [ ! -f "$tmp/rw/om/iap2/iap2_bridge.sh" ] || fail "margin-on alone"
# as Windows names it
stick 0; rm "$tmp/usb/deploy"; : > "$tmp/usb/diag-on.txt"; run A=1
[ -f "$tmp/usb/diag-on.done" ] && [ -f "$tmp/rw/om/iap2/diag" ] || fail "diag-on.txt did nothing"

# flight-box stays on the stick: the other markers still count
for m in lang-pl logs frames-on margin-off aa-dpi-160 aa-precond-soc-17; do
	stick 0; rm "$tmp/usb/deploy"; mkdir -p "$tmp/rw/om/iap2"; : > "$tmp/usb/flight-box"; : > "$tmp/usb/$m"; run A=1
	[ ! -f "$tmp/usb/$m" ] || fail "flight-box + $m: ignored"
done

# off means off for IONIQ Tools too, which restores its own copy at every start
stick 0; rm "$tmp/usb/deploy"; mkdir -p "$tmp/rw/om" "$tmp/rw/ioniqapp"
: > "$tmp/rw/om/aa-precond"; echo 1 > "$tmp/rw/ioniqapp/auto_precond"; : > "$tmp/usb/aa-precond-off"; run A=1
[ ! -f "$tmp/rw/om/aa-precond" ] && [ ! -f "$tmp/rw/ioniqapp/auto_precond" ] || fail "aa-precond-off comes back"

# configurable auto-precond minimum SoC marker (#140)
stick 0; rm "$tmp/usb/deploy"; mkdir -p "$tmp/rw/om" "$tmp/rw/ioniqapp"
: > "$tmp/usb/aa-precond-soc-17"; run A=1
[ "$(cat "$tmp/rw/om/aa-precond-min-soc" 2>/dev/null)" = "17" ] && \
[ "$(cat "$tmp/rw/ioniqapp/auto_precond_min_soc" 2>/dev/null)" = "17" ] && \
[ -f "$tmp/usb/aa-precond-soc-17.done" ] || fail "aa-precond-soc-17 failed"

# uninstall leaves nothing
stick 0; rm "$tmp/usb/deploy"; mkdir -p "$tmp/rw/om/iap2"; : > "$tmp/rw/om/aa-precond"; : > "$tmp/rw/om/aa-precond-min-soc"; : > "$tmp/rw/om/iap2-udp.pcap"; : > "$tmp/rw/om/ev-soc"
: > "$tmp/usb/uninstall-carplay"; run A=1
[ ! -e "$tmp/rw/om" ] || fail "uninstall leaves $(ls "$tmp/rw/om")"

# --- unused usb-wifi/ checksums skipped only on built-in Broadcom Wi-Fi (#161) ---
stick_uw() {	# <preflight wifi line> [root-fallback]
	stick 0
	printf 'echo "%s"\nexit 0\n' "$1" > "$tmp/usb/scripts/preflight.sh"
	mkdir -p "$tmp/usb/iap2/usb-wifi/drivers"
	printf 'good-driver\n' > "$tmp/usb/iap2/usb-wifi/drivers/88x2bu.ko"
	printf '#!/bin/sh\nexit 0\n' > "$tmp/usb/iap2/usb-wifi/usb-wifi.sh"
	if [ "${2:-}" = root ]; then
		rm -f "$tmp/usb/iap2/SHA256SUMS"
		( cd "$tmp/usb" && sha256sum iap2/iap2_bridge.sh iap2/iap2bt iap2/libcpaac.so iap2/usb-wifi/usb-wifi.sh iap2/usb-wifi/drivers/88x2bu.ko > "$tmp/sums" && mv "$tmp/sums" SHA256SUMS )
	else
		( cd "$tmp/usb/iap2" && sha256sum iap2_bridge.sh iap2bt libcpaac.so usb-wifi/usb-wifi.sh usb-wifi/drivers/88x2bu.ko > "$tmp/sums" && mv "$tmp/sums" SHA256SUMS )
	fi
}

# 1. Built-in Broadcom Wi-Fi + corrupted unused usb-wifi/ file -> succeeds, never copies usb-wifi/
stick_uw "wifi: Broadcom radio present (wlan0)"
echo corrupt >> "$tmp/usb/iap2/usb-wifi/drivers/88x2bu.ko"
run A=1
[ "$st" -eq 0 ] && installed || fail "broadcom + bad usb-wifi: st=$st $(cat "$tmp/usb/CONTROL.log" "$tmp/usb/INSTALL.log")"
[ ! -e "$tmp/rw/om/iap2/usb-wifi" ] || fail "broadcom must not stage usb-wifi"
grep -q 'skipped unused usb-wifi/ on built-in Broadcom Wi-Fi' "$tmp/usb/CONTROL.log" || fail "broadcom skip not logged: $(cat "$tmp/usb/CONTROL.log")"

# 2. Built-in Broadcom Wi-Fi + corrupted deployed file (libcpaac.so) -> still fails closed
stick_uw "wifi: Broadcom radio present (wlan0)"
echo corrupt >> "$tmp/usb/iap2/libcpaac.so"
run A=1
[ "$st" -eq 1 ] && [ ! -f "$tmp/rw/om/iap2/iap2_bridge.sh" ] || fail "broadcom + bad libcpaac: st=$st"

# 3. No built-in Wi-Fi (USB fallback) + corrupted usb-wifi/ file -> still fails closed
stick_uw "wifi: USB fallback"
echo corrupt >> "$tmp/usb/iap2/usb-wifi/drivers/88x2bu.ko"
run A=1
[ "$st" -eq 1 ] && [ ! -f "$tmp/rw/om/iap2/iap2_bridge.sh" ] || fail "usb-fallback + bad usb-wifi: st=$st"

# 4. Built-in Broadcom Wi-Fi + root SHA256SUMS fallback + corrupted unused usb-wifi/ -> succeeds
stick_uw "wifi: Broadcom radio present (PCIe Broadcom 0x43ec)" root
echo corrupt >> "$tmp/usb/iap2/usb-wifi/drivers/88x2bu.ko"
run A=1
[ "$st" -eq 0 ] && installed || fail "broadcom root-fallback + bad usb-wifi: st=$st $(cat "$tmp/usb/CONTROL.log" "$tmp/usb/INSTALL.log")"
grep -q 'root fallback; skipped unused usb-wifi/ on built-in Broadcom Wi-Fi' "$tmp/usb/CONTROL.log" || fail "root fallback skip not logged"

echo "install-popup: ok"
