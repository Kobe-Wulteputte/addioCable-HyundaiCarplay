#!/usr/bin/env bash
# install.sh - arm the addioCable wireless CarPlay / Android Auto release on a USB stick.
# usage: ./install.sh [--carplay | --aa | --both | --mode <carplay|aa|both> | --uninstall] /Volumes/<stick>
# From the release directory (has usb/) or from the repo (runs scripts/make-release.sh).
set -euo pipefail

D=$(cd "$(dirname "$0")" && pwd)
MODE=install
WMODE=""
V=""

usage() {
	echo "usage: ./install.sh [--carplay | --aa | --both | --mode <carplay|aa|both> | --uninstall] /Volumes/<stick>"
}

norm_mode() {
	case "${1:-}" in
		carplay|cp|CARPLAY|CP) echo "carplay" ;;
		aa|android-auto|android_auto|androidauto|AA|ANDROID-AUTO|ANDROID_AUTO|ANDROIDAUTO) echo "aa" ;;
		both|all|BOTH|ALL) echo "both" ;;
		*) return 1 ;;
	esac
}

while [ $# -gt 0 ]; do
	case "$1" in
		-h|--help)
			usage; exit 0 ;;
		--uninstall)
			MODE=uninstall; shift ;;
		--carplay)
			WMODE=carplay; shift ;;
		--aa|--android-auto)
			WMODE=aa; shift ;;
		--both)
			WMODE=both; shift ;;
		--mode)
			[ $# -ge 2 ] || { echo "error: --mode requires an argument" >&2; usage >&2; exit 2; }
			WMODE=$(norm_mode "$2") || { echo "error: unknown mode '$2' (expected carplay, aa, or both)" >&2; usage >&2; exit 2; }
			shift 2 ;;
		--mode=*)
			_mv=${1#--mode=}
			WMODE=$(norm_mode "$_mv") || { echo "error: unknown mode '$_mv' (expected carplay, aa, or both)" >&2; usage >&2; exit 2; }
			shift ;;
		-*)
			echo "error: unknown option '$1'" >&2; usage >&2; exit 2 ;;
		*)
			if [ -n "$V" ]; then
				echo "error: unexpected argument '$1'" >&2; usage >&2; exit 2
			fi
			V="$1"; shift ;;
	esac
done

[ -n "$V" ] || { usage >&2; exit 2; }
[ -d "$V" ] || { echo "not a mounted directory: $V"; exit 1; }
[ -w "$V" ] || { echo "not writable: $V"; exit 1; }
{ [ -f "$V/sinon-busybox" ] || [ -f "$V/busybox" ]; } || echo "warning: no static busybox on the stick; the payload falls back to the unit's /bin/busybox (some applets may be missing)"

ALL_MARKERS=(
	deploy uninstall
	mode-carplay mode-aa mode-both
	enable-ap disable-ap wiredboot wireless
	collect collect-keep
	diag-on diag-off sniff-on sniff-off chanim-on chanim-off
	frames-on frames-off delay-on delay-off
	smooth-off smooth-max3 smooth-max6 smooth-max15 clear-smooth
	margin-on margin-off rt-on rt-off
	set-display clear-display display-stock finalize reboot reboot-hu
	hud-demo capture-cluster pull-libs probe-wifi
	hudshim-on hudshim-off flight-box flight-off
)

clear_markers() {
	local m
	for m in "${ALL_MARKERS[@]}"; do rm -f "$V/$m"; done
	rm -f "$V"/[Uu][Nn][Ii][Nn][Ss][Tt][Aa][Ll][Ll] "$V"/[Uu][Nn][Ii][Nn][Ss][Tt][Aa][Ll][Ll].[Tt][Xx][Tt] "$V/UNINSTALLED.txt"
	rm -f "$V"/*.done
}

if [ "$MODE" = "uninstall" ]; then
	if [ ! -f "$V/payload.sh" ]; then
		if [ -f "$D/usb/payload.sh" ]; then
			cp "$D/usb/payload.sh" "$V/payload.sh"
		elif [ -f "$D/usb-control/payload.sh" ]; then
			cp "$D/usb-control/payload.sh" "$V/payload.sh"
		else
			echo "error: no payload.sh on $V and none found in $D"; exit 1
		fi
		echo "installed payload.sh on $V"
	fi
	clear_markers
	: > "$V/uninstall"
	sync
	echo "uninstall armed on $V"
	echo "Insert the stick in the car (engine/accessory on): it removes the boot unit, autostart and"
	echo "bundle, then reboots to stock. The vendor rootfs is untouched."
	exit 0
fi

if [ -z "$WMODE" ]; then
	if [ -t 0 ]; then
		while :; do
			echo "Choose wireless projection mode:"
			echo "  1) Apple CarPlay only"
			echo "  2) Android Auto only"
			echo "  3) Both Apple CarPlay & Android Auto [default]"
			printf "Selection [1-3] (Enter = 3): "
			if ! IFS= read -r _sel; then
				echo ""
				WMODE=both
				break
			fi
			case "$_sel" in
				1) WMODE=carplay; break ;;
				2) WMODE=aa; break ;;
				3|"") WMODE=both; break ;;
				*) echo "Please enter 1, 2, or 3." ;;
			esac
		done
	else
		WMODE=both
		echo "Wireless mode: both (default; pass --carplay, --aa, or --both to choose explicitly)"
	fi
fi

if [ -d "$D/usb" ]; then
	SRC="$D/usb"
elif [ -x "$D/scripts/make-release.sh" ]; then
	T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
	"$D/scripts/make-release.sh" --out "$T/rel" --no-archive >/dev/null
	SRC="$T/rel/usb"
else
	echo "no usb/ here and no scripts/make-release.sh"; exit 1
fi
[ -f "$SRC/payload.sh" ] || { echo "broken release: $SRC/payload.sh missing"; exit 1; }
[ -f "$SRC/scripts/preflight.sh" ] || { echo "broken release: $SRC/scripts/preflight.sh missing"; exit 1; }

if [ -f "$V/payload.sh" ] && ! cmp -s "$V/payload.sh" "$SRC/payload.sh"; then
	cp -p "$V/payload.sh" "$V/payload.sh.before-carplay"
	echo "backed up payload.sh -> payload.sh.before-carplay"
fi
rm -rf "$V/iap2" "$V/scripts"
cp -R "$SRC"/. "$V"/
clear_markers
: > "$V/deploy"
: > "$V/mode-$WMODE"
if [ -f "$V/SHA256SUMS" ]; then
	( cd "$V" && shasum -a 256 -c SHA256SUMS >/dev/null ) || { echo "error: SHA256SUMS verification failed on $V"; exit 1; }
fi
sync
echo "armed deploy (mode: $WMODE) on $V (SHA256SUMS verified)"
echo
echo "Next:"
echo " 1. Engine/accessory on, head unit fully started; insert the stick."
echo " 2. The payload runs scripts/preflight.sh and verifies SHA256SUMS first (INSTALL.log on the stick);"
echo "    if the unit is supported it installs the bundle, the boot unit and autostart, then reboots."
echo "    Remove the stick while it reboots."
case "$WMODE" in
	carplay)
		echo " 3. Pair the iPhone once over Bluetooth; it receives the AP credentials and starts Wireless CarPlay." ;;
	aa)
		echo " 3. Pair your Android phone once over Bluetooth (with Wireless Android Auto enabled in Android Auto settings);"
		echo "    it receives the 5 GHz AP credentials over Bluetooth WPP and starts Wireless Android Auto." ;;
	both)
		echo " 3. Pair your iPhone and/or Android phone once over Bluetooth:"
		echo "    - iPhone receives the AP credentials via iAP2 and starts Wireless CarPlay."
		echo "    - Android phone receives the 5 GHz AP credentials via Bluetooth WPP and starts Wireless Android Auto." ;;
esac
echo
echo " Switch mode later: ./install.sh --carplay|--aa|--both $V"
echo "   (or drop an empty mode-carplay / mode-aa / mode-both file at the stick root and insert in the car)"
echo " Undo: ./install.sh --uninstall $V"
