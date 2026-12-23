#!/bin/sh
# preflight.sh - refuse unsupported units before the deploy touches anything.
#
# Runs as root on the head unit (the USB payload's deploy branch), or on a Mac with
#   ROOT_PREFIX=<fake root> SKIP_WIFI=1 sh scripts/preflight.sh
# for tests. Exit 0 = supported; 1 = refused (nothing changed).
# stdout goes to INSTALL.log on the stick; the caller logs a one-line summary.
set -u
ROOT=${ROOT_PREFIX:-}
SKIP_WIFI=${SKIP_WIFI:-0}
VBTD_SHA_260128=55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0
VBTD_SHA_260820=36276845dce4d3ff0e7236d30b6e011762f57a3333e22708b37ada248b630b16
VBTD63_SHA_260128=c56b68fdd35b16b95688ab54a48ffb9f18034d925c057e86f8b9fe304f8b26b9
FW_SHA_260128=e3603e6b0744cf07724cc5cc79ea01ea3d9207d7eaf37c544c7ce26536ecd7a2
FW_SHA_260820=ac95ce65edf575d278f8d89ba4b7d054da28b623d83ccc6c745d489288fd1793
say() { printf '%s\n' "$*"; }
fail() { say "FAIL: $*"; exit 1; }
hash() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

say "== addioCable-HyundaiCarplay preflight =="
say "date: $(date 2>/dev/null)"
say "kernel: $(uname -r 2>/dev/null)"

[ -n "$ROOT" ] || [ "$(id -u 2>/dev/null)" = "0" ] || fail "not root (the payload must run as root)"

VBTD="$ROOT/app/bin/vbtd-51"
FW="$ROOT/app/lib/libCarPlayAppFramework.so"
[ -f "$VBTD" ] || fail "missing $VBTD"
[ -f "$FW" ] || fail "missing $FW"
vh=$(hash "$VBTD"); fh=$(hash "$FW")
say "vbtd-51 sha256: $vh"
say "framework sha256: $fh"
case "$vh" in
	"$VBTD_SHA_260128") FW_BUILD=260128; FW_SHA=$FW_SHA_260128 ;;
	"$VBTD_SHA_260820") FW_BUILD=260820; FW_SHA=$FW_SHA_260820 ;;
	*) fail "stock vbtd-51 is not a supported Gen5W_L build (expected 260128 $VBTD_SHA_260128 or 260820 $VBTD_SHA_260820)" ;;
esac
say "firmware build: Gen5W_L $FW_BUILD"
# The bridge binds its audio shim over the framework at boot, so on a running unit this path is the
# shim, not the firmware (2026-12-05: 96e999ab… = the socket-only shim, preflight refused a good
# unit). Accept it only when the genuine copy kept by the bridge is the supported build AND the file
# on the path is byte-identical to the shim the bridge staged: that proves a bind, not a mismatch.
REAL="$ROOT/rw_data/om/a/libCarPlayAppFramework.real.so"
SHIM="$ROOT/rw_data/om/a/libcpaac.so"
if [ "$fh" != "$FW_SHA" ]; then
	say "framework: $fh is not the stock $FW_BUILD build - checking for the bridge's shim"
	[ -f "$REAL" ] || fail "libCarPlayAppFramework.so is not the supported $FW_BUILD build and no genuine copy exists at $REAL"
	rh=$(hash "$REAL")
	[ "$rh" = "$FW_SHA" ] || fail "the genuine copy at $REAL is not the supported $FW_BUILD build (expected $FW_SHA, got $rh)"
	[ -f "$SHIM" ] && [ "$fh" = "$(hash "$SHIM")" ] || fail "libCarPlayAppFramework.so is not the supported $FW_BUILD build and is not the bridge's staged shim"
	say "framework: audio shim bound over it (genuine copy verified at $REAL)"
	fh=$rh
fi

if [ "$SKIP_WIFI" = "0" ]; then
	wifi=0
	wifi_src=""
	if [ -e "$ROOT/sys/class/net/wlan0" ] && [ ! -e "$ROOT/sys/class/net/wlan0/device/../idVendor" ]; then
		wifi=1; wifi_src="wlan0"
	fi
	if [ "$wifi" = "0" ] && [ -d "$ROOT/sys/bus/pci/devices" ]; then
		for d in "$ROOT"/sys/bus/pci/devices/*; do
			[ -r "$d/vendor" ] && [ -r "$d/class" ] || continue
			v=$(cat "$d/vendor" 2>/dev/null)
			c=$(cat "$d/class" 2>/dev/null)
			case "$v:$c" in
				0x14e4:0x0280*) wifi=1; wifi_src="PCIe Broadcom $(cat "$d/device" 2>/dev/null) (driver not yet loaded)" ;;
			esac
		done
	fi
	if [ "$wifi" = "0" ] && [ -d "$ROOT/sys/bus/sdio/devices" ]; then
		for d in "$ROOT"/sys/bus/sdio/devices/*; do
			[ -r "$d/vendor" ] || continue
			[ "$(cat "$d/vendor" 2>/dev/null)" = "0x02d0" ] && { wifi=1; wifi_src="SDIO Broadcom"; }
		done
	fi
	if [ "$wifi" = 1 ]; then
		[ ! -e "$ROOT/sys/class/net/wlan0/device/../idVendor" ] || fail "USB occupies wlan0 alongside built-in Wi-Fi"
		say "wifi: Broadcom radio present ($wifi_src)"
	else
		usb="$(dirname "$0")/../iap2/usb-wifi/usb-wifi.sh"
		[ -f "$usb" ] || fail "no native radio or USB Wi-Fi package"
		# The adapter does not need to be connected during the install: every supported driver
		# family is staged, and the boot worker starts wireless only when exactly one supported
		# adapter is present. Without one the unit keeps its stock services.
		sh "$usb" verify || fail "USB Wi-Fi driver package failed verification"
		adapter=$(sh "$usb" status 2>/dev/null)
		case "$adapter" in
			none|"")
				say "usb wifi: no supported adapter connected - wireless starts at boot once one is plugged in" ;;
			multiple)
				say "usb wifi: more than one supported adapter connected - wireless starts only with exactly one" ;;
			unsupported-platform)
				fail "USB Wi-Fi drivers need x86_64 4.1.27-abl" ;;
			*)
				sh "$usb" check || fail "the connected USB Wi-Fi adapter failed its check" ;;
		esac
		# Some units ship both binaries but boot the unsupported Bluetooth stack.
		active=$(readlink -f "$ROOT/tmp/vbtd" 2>/dev/null)
		if [ "$active" = "$ROOT/app/bin/vbtd-63" ]; then
			[ "$FW_BUILD" = 260128 ] || fail "unknown vbtd-63 firmware pair"
			v63=$(hash "$ROOT/app/bin/vbtd-63")
			say "vbtd-63 sha256: $v63"
			[ "$v63" = "$VBTD63_SHA_260128" ] || fail "stock vbtd-63 is not the supported 260128 daemon"
			# Prefer an already-running NDG Bluetooth-only provider if one is staged and ready;
			# otherwise fall back to the standalone vbtd-63 receive-tap patch (same shape as vbtd-51).
			ndg="${usb%/*}/ndg63.sh"
			if [ -f "$ndg" ] && . "$ndg" && identity=$(ndg63_verify "$ROOT") && ndg63_ready "$identity" "$ROOT"; then
				say "bluetooth: NDG vbtd-63"
			else
				say "bluetooth: vbtd-63 patch"
			fi
		else
			[ "$active" = "$VBTD" ] || pidof vbtd-51 >/dev/null 2>&1 ||
				fail "USB Wi-Fi requires a supported active Bluetooth daemon"
		fi
		say "wifi: USB fallback"
	fi
else
	say "wifi: skipped (SKIP_WIFI=1)"
fi

[ -d "$ROOT/rw_data" ] || fail "missing /rw_data"
say "rw_data: present"
[ -f "$ROOT/rw_data/om/iap2/iap2_bridge.sh" ] && say "note: updating an existing iap2-bridge install"
say "OK: supported"
exit 0
