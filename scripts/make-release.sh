#!/usr/bin/env bash
# make-release.sh - assemble the USB-stick release (install.sh + usb/ + docs).
# usage: make-release.sh [--out DIR] [--no-archive]
set -euo pipefail
D=$(cd "$(dirname "$0")/.." && pwd)
OUT=""; ARCHIVE=1
while [ $# -gt 0 ]; do
	case "$1" in
		--out) OUT=${2:?}; shift 2 ;;
		--no-archive) ARCHIVE=0; shift ;;
		*) echo "usage: $0 [--out DIR] [--no-archive]"; exit 2 ;;
	esac
done
V=$(cd "$D" && git describe --tags --always --dirty 2>/dev/null || date +%Y-%m-%d)
[ -n "$OUT" ] || OUT="$D/dist/addioCable-HyundaiCarplay-$V"
B="$D/build/iap2-bridge/bundle"
SVC="$D/build/iap2-bridge/out/om-iap2-boot.service"
for f in iap2bt iap2_bridge.sh; do
	[ -s "$B/$f" ] || { echo "missing $B/$f - build the bundle first (docs/REPRODUCE.md)" >&2; exit 1; }
done
[ -s "$SVC" ] || { echo "missing $SVC" >&2; exit 1; }

stale_reasons=()
IAP_SHARE="$D/third_party/ioniq5-mods/iap2-bridge"
if [ -n "$(find "$IAP_SHARE/src" "$IAP_SHARE/Cargo.toml" -newer "$B/iap2bt" 2>/dev/null | head -1)" ]; then
	stale_reasons+=("iap2bt is older than Rust sources")
fi
if [ -s "$B/libcpaac.so" ]; then
	for s in "$D/vendor/cpaac.c" "$D/vendor/aawireless.c" "$D/vendor/aawireless.h" "$D/build/iap2-bridge/build_cpaac_zig.sh" "$D/scripts/build-socketonly-shim.sh"; do
		if [ -s "$s" ] && [ "$s" -nt "$B/libcpaac.so" ]; then
			stale_reasons+=("libcpaac.so is older than $(basename "$s")")
			break
		fi
	done
elif [ "${ALLOW_VIDEO_ONLY:-0}" != "1" ] && [ -s "$D/build/iap2-bridge/unit/libCarPlayAppFramework.so" ]; then
	stale_reasons+=("libcpaac.so is missing from bundle (set ALLOW_VIDEO_ONLY=1 if intentional)")
fi
if [ -s "$D/build/iap2-bridge/unitlibs/libc.so.6" ] && [ -s "$D/build/iap2-bridge/unitlibs/libdl.so.2" ]; then
	if [ ! -s "$B/libhudshim.so" ]; then
		stale_reasons+=("libhudshim.so is missing from bundle")
	else
		for s in "$IAP_SHARE/hudshim/hudshim.c" "$D/build/iap2-bridge/build_hudshim_zig.sh"; do
			if [ -s "$s" ] && [ "$s" -nt "$B/libhudshim.so" ]; then
				stale_reasons+=("libhudshim.so is older than $(basename "$s")")
				break
			fi
		done
	fi
elif [ -s "$B/libhudshim.so" ]; then
	for s in "$IAP_SHARE/hudshim/hudshim.c" "$D/build/iap2-bridge/build_hudshim_zig.sh"; do
		if [ -s "$s" ] && [ "$s" -nt "$B/libhudshim.so" ]; then
			stale_reasons+=("libhudshim.so is older than $(basename "$s")")
			break
		fi
	done
fi
for s in "$D/templates/iap2_bridge.sh.in" "$D/build/iap2-bridge/gen_iap2_bridge.py" \
         "$D/build/iap2-bridge/make_bundle.sh" "$D/build/iap2-bridge/cave.s" \
         "$D/build/iap2-bridge/mkpatch_mac.py" "$B/iap2bt" "$B/libcpaac.so" "$B/libhudshim.so"; do
	if [ -s "$s" ] && [ "$s" -nt "$B/iap2_bridge.sh" ]; then
		stale_reasons+=("iap2_bridge.sh is older than $(basename "$s")")
		break
	fi
done
if [ "${#stale_reasons[@]}" -gt 0 ]; then
	echo "error: stale or incomplete bundle in $B:" >&2
	for r in "${stale_reasons[@]}"; do echo "  - $r" >&2; done
	cat >&2 <<'EOF'
Rebuild the bundle before running make-release.sh:
  ./scripts/build-socketonly-shim.sh
  CPINC=/tmp/cpaac-sock/cpaac.inc ./build/iap2-bridge/make_bundle.sh
EOF
	exit 1
fi
mkdir -p "$OUT/usb/iap2" "$OUT/usb/scripts" "$OUT/docs"
install -m 755 "$D/usb-control/payload.sh" "$OUT/usb/payload.sh"
install -m 755 "$B/iap2bt" "$OUT/usb/iap2/iap2bt"
install -m 755 "$B/iap2_bridge.sh" "$OUT/usb/iap2/iap2_bridge.sh"
if [ -s "$B/libcpaac.so" ]; then install -m 755 "$B/libcpaac.so" "$OUT/usb/iap2/libcpaac.so"; else echo "warn: no libcpaac.so (video-only bundle)"; fi
if [ -s "$B/libhudshim.so" ]; then install -m 755 "$B/libhudshim.so" "$OUT/usb/iap2/libhudshim.so"; fi
install -m 644 "$SVC" "$OUT/usb/iap2/om-iap2-boot.service"
HSVC="$D/build/iap2-bridge/out/om-hudshim-early.service"
if [ -s "$HSVC" ] && [ -s "$B/libhudshim.so" ]; then install -m 644 "$HSVC" "$OUT/usb/iap2/om-hudshim-early.service"; fi
install -m 755 "$D/scripts/capture-cluster.sh" "$OUT/usb/scripts/capture-cluster.sh"
install -m 755 "$D/scripts/flight_watch.sh" "$OUT/usb/scripts/flight_watch.sh"
install -m 755 "$D/scripts/flight_collect.sh" "$OUT/usb/scripts/flight_collect.sh"
install -m 755 "$D/scripts/flight_watch.sh" "$OUT/usb/iap2/flight_watch.sh"
install -m 755 "$D/scripts/preflight.sh" "$OUT/usb/scripts/preflight.sh"
install -m 755 "$D/scripts/probe-wifi.sh" "$OUT/usb/scripts/probe-wifi.sh"
install -m 755 "$D/install.sh" "$OUT/install.sh"
install -m 755 "$D/uninstall.sh" "$OUT/uninstall.sh"
for f in docs/INSTALL.md docs/SUPPORTED.md AGENTS.md README.md LICENSE NOTICE.md; do
	if [ -s "$D/$f" ]; then install -m 644 "$D/$f" "$OUT/$f"; else echo "warn: missing $D/$f"; fi
done
sha256_run() {
	if command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$@"
	elif command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$@"
	else
		echo "error: neither 'shasum' nor 'sha256sum' found" >&2
		return 1
	fi
}
( cd "$OUT/usb" && find . -type f ! -name SHA256SUMS | sed 's|^\./||' | sort | xargs sh -c 'if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$@"; else sha256sum "$@"; fi' _ > SHA256SUMS )
( cd "$OUT" && find usb -type f | sort | xargs sh -c 'if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$@"; else sha256sum "$@"; fi' _ > SHA256SUMS )
echo "release: $OUT"
( cd "$OUT" && sha256_run -c SHA256SUMS >/dev/null && echo "SHA256SUMS OK" )
if [ "$ARCHIVE" = 1 ]; then
	( cd "$(dirname "$OUT")" && tar -czf "$(basename "$OUT").tar.gz" "$(basename "$OUT")" )
	echo "archive: $OUT.tar.gz"
fi
