#!/usr/bin/env bash
# make-aio.sh - 1-command All-in-One USB Stick Release Packager for addioCable + IONIQ Tools (ioniqApp).
#
# Usage:
#   scripts/make-aio.sh [--ioniqapp-dir DIR] [--out DIR] [--zips-dir DIR]
set -euo pipefail

D=$(cd "$(dirname "$0")/.." && pwd)
CARPLAY_DIR="$D"
IONIQAPP_DIR="${IONIQAPP_DIR:-$D/../ioniqApp}"
OUT=""
ZIPS_DIR=""

while [ $# -gt 0 ]; do
	case "$1" in
		--ioniqapp-dir) IONIQAPP_DIR=${2:?}; shift 2 ;;
		--out) OUT=${2:?}; shift 2 ;;
		--zips-dir) ZIPS_DIR=${2:?}; shift 2 ;;
		-h|--help)
			echo "usage: $0 [--ioniqapp-dir DIR] [--out DIR] [--zips-dir DIR]"
			exit 0 ;;
		*) echo "usage: $0 [--ioniqapp-dir DIR] [--out DIR] [--zips-dir DIR]" >&2; exit 2 ;;
	esac
done

[ -d "$IONIQAPP_DIR" ] || { echo "error: IONIQ Tools directory not found: $IONIQAPP_DIR" >&2; exit 1; }
IONIQAPP_DIR=$(cd "$IONIQAPP_DIR" && pwd)

V_CP=$(cd "$CARPLAY_DIR" && git describe --tags --always --dirty 2>/dev/null || date +%Y-%m-%d)
V_IQ=$(cd "$IONIQAPP_DIR" && git describe --tags --always --dirty 2>/dev/null || date +%Y-%m-%d)
VER="addioCable-${V_CP}_IONIQTools-${V_IQ}"

[ -n "$ZIPS_DIR" ] || ZIPS_DIR="$CARPLAY_DIR/dist/aio"
mkdir -p "$ZIPS_DIR"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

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

echo "=== [1/5] Staging addioCable ($V_CP) ==="
"$CARPLAY_DIR/scripts/make-release.sh" --out "$TMP/cp" --no-archive --no-zips >/dev/null

# Always regenerate iap2_bridge.sh with PSK=__AUTO_PER_CAR_PSK__ so public AIO zips NEVER
# contain a builder's personal AP.txt Wi-Fi password.
BD="$CARPLAY_DIR/build/iap2-bridge"
P260128="$BD/vbtd_patch.inc"; [ -s "$BD/out/vbtd_patch.inc" ] && P260128="$BD/out/vbtd_patch.inc"
P260820="$BD/vbtd_patch_260820.inc"; [ -s "$BD/out/vbtd_patch_260820.inc" ] && P260820="$BD/out/vbtd_patch_260820.inc"
PATCH_260820_INC="$P260820" python3 -I "$BD/gen_iap2_bridge.py" \
	"$CARPLAY_DIR/templates/iap2_bridge.sh.in" "$P260128" "$BD/out/cpaac.inc" \
	"$TMP/cp/usb/iap2/iap2_bridge.sh" "Hyundai-CarPlay" "__AUTO_PER_CAR_PSK__" "$BD/out/hudshim.inc" >/dev/null
chmod 755 "$TMP/cp/usb/iap2/iap2_bridge.sh"
bash -n "$TMP/cp/usb/iap2/iap2_bridge.sh"
grep -q '^SSID=Hyundai-CarPlay; PSK=__AUTO_PER_CAR_PSK__$' "$TMP/cp/usb/iap2/iap2_bridge.sh" || {
	echo "error: AIO iap2_bridge.sh missing __AUTO_PER_CAR_PSK__" >&2; exit 1
}
if [ -s "$BD/AP.txt" ]; then
	_local_psk=$(tr -d '\r\n' < "$BD/AP.txt")
	if [ -n "$_local_psk" ] && grep -qF "$_local_psk" "$TMP/cp/usb/iap2/iap2_bridge.sh"; then
		echo "SECURITY ERROR: local AP.txt PSK leaked into AIO iap2_bridge.sh!" >&2
		exit 1
	fi
fi

echo "=== [2/5] Staging IONIQ Tools ($V_IQ) ==="
if [ ! -d "$IONIQAPP_DIR/build/release/ioniqapp" ]; then
	echo "build/release/ioniqapp missing — running: make -C $IONIQAPP_DIR release"
	make -C "$IONIQAPP_DIR" release
fi
[ -d "$IONIQAPP_DIR/build/release/ioniqapp" ] || { echo "error: $IONIQAPP_DIR/build/release/ioniqapp missing" >&2; exit 1; }
[ ! -d "$IONIQAPP_DIR/build/release/ioniqapp/qml" ] || {
	echo "SECURITY ERROR: proprietary qml/ directory found inside $IONIQAPP_DIR/build/release/ioniqapp!" >&2
	exit 1
}

echo "=== [3/5] Assembling unified AIO usb/ tree ==="
USB="$TMP/usb"
mkdir -p "$USB"
cp -R "$TMP/cp/usb/iap2" "$USB/iap2"
cp -R "$TMP/cp/usb/scripts" "$USB/scripts"
cp -R "$IONIQAPP_DIR/build/release/ioniqapp" "$USB/ioniqapp"

# Ensure no AppleDouble or proprietary qml/ slipped in
find "$USB" -name '._*' -delete
[ ! -d "$USB/ioniqapp/qml" ] || { echo "SECURITY ERROR: qml/ present in staged ioniqapp/" >&2; exit 1; }

# Stage per-project payloads
install -m 755 "$CARPLAY_DIR/usb-control/payload.sh" "$USB/iap2/payload.sh"
if [ -f "$IONIQAPP_DIR/deploy/payload.sh" ]; then
	install -m 755 "$IONIQAPP_DIR/deploy/payload.sh" "$USB/ioniqapp/payload.sh"
fi

# Choose top-level payload.sh (prefer ioniqApp/deploy/payload.sh if it chains iap2/payload.sh, else addioCable's)
if [ -f "$IONIQAPP_DIR/deploy/payload.sh" ] && grep -q 'iap2/payload.sh' "$IONIQAPP_DIR/deploy/payload.sh" 2>/dev/null; then
	install -m 755 "$IONIQAPP_DIR/deploy/payload.sh" "$USB/payload.sh"
else
	install -m 755 "$CARPLAY_DIR/usb-control/payload.sh" "$USB/payload.sh"
fi

# Generate & verify per-project and root SHA256SUMS
( cd "$USB/iap2" && find . -type f ! -name SHA256SUMS | sed 's|^\./||' | sort | xargs sh -c 'if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$@"; else sha256sum "$@"; fi' _ > SHA256SUMS )
( cd "$USB/ioniqapp" && find . -type f ! -name SHA256SUMS | sed 's|^\./||' | sort | xargs sh -c 'if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$@"; else sha256sum "$@"; fi' _ > SHA256SUMS )
( cd "$USB" && find . -type f ! -name SHA256SUMS | sed 's|^\./||' | sort | xargs sh -c 'if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$@"; else sha256sum "$@"; fi' _ > SHA256SUMS )

echo "=== [4/5] Verifying AIO tree (zero 0-byte, zero ._*, sh -n, SHA256SUMS) ==="
_zeros=$(find "$USB" -type f -size 0)
if [ -n "$_zeros" ]; then
	echo "error: 0-byte files found in AIO tree:" >&2
	echo "$_zeros" >&2
	exit 1
fi
_ad=$(find "$USB" -name '._*')
if [ -n "$_ad" ]; then
	echo "error: AppleDouble ._* files found in AIO tree:" >&2
	echo "$_ad" >&2
	exit 1
fi
while IFS= read -r _sh; do
	sh -n "$_sh"
done < <(find "$USB" -type f -name '*.sh' | sort)

( cd "$USB/iap2" && sha256_run -c SHA256SUMS >/dev/null )
( cd "$USB/ioniqapp" && sha256_run -c SHA256SUMS >/dev/null )
( cd "$USB" && sha256_run -c SHA256SUMS >/dev/null )

if [ -n "$OUT" ]; then
	rm -rf "$OUT"
	mkdir -p "$OUT"
	cp -R "$USB" "$OUT/usb"
	echo "staged AIO tree: $OUT/usb"
fi

echo "=== [5/5] Building AIO USB zip packages in $ZIPS_DIR ==="
python3 - "$USB" "$ZIPS_DIR" "$CARPLAY_DIR" "$VER" <<'PYEOF'
import os, stat, sys, zipfile

usb_dir, zips_dir, repo_dir, ver = sys.argv[1:5]

INSTALL_README = f"""IONIQ All-in-One ({ver}) — Ready-to-Use USB Stick Package
====================================================================
Installs BOTH:
  1. addioCable — Wireless Apple CarPlay & Wireless Android Auto
  2. IONIQ Tools (ioniqApp) — Custom Head-Unit Utilities & Tools

HOW TO INSTALL OR UPDATE (NO COMPUTER TOOLS NEEDED):
  1. Copy ALL files and folders from this zip directly onto the main (top) folder
     of your FAT32/exFAT jailbreak USB stick.
     - Click Replace if asked whether to replace 'payload.sh'.
     - Make sure 'payload.sh', 'iap2', 'scripts', 'ioniqapp', and 'deploy-all' sit
       directly on the USB drive (for example E:\\payload.sh), NOT in a subfolder!
  2. In your car (parked, car ON in READY mode, screen finished loading):
     Plug the USB stick into the front USB data port.
  3. Wait 15-30 seconds:
     - Both packages verify your car and SHA-256 checksums before installing.
     - Once installed, the screen reboots automatically.
  4. Unplug the USB stick while the screen restarts (Hyundai logo).

UNINSTALLING LATER:
  - Remove BOTH: use 'IONIQ-AIO-USB-Uninstall.zip' (or create 'uninstall-all.txt').
  - Remove ONLY addioCable: create 'uninstall-carplay.txt' on your USB stick.
  - Remove ONLY IONIQ Tools: create 'uninstall-ioniqapp.txt' on your USB stick.
"""

COLLECT_README = f"""IONIQ All-in-One ({ver}) — 1-Step Privacy-Safe Log Collector
====================================================================
Collects redacted diagnostic reports for BOTH addioCable and IONIQ Tools
(no reboot, changes nothing).

  1. Copy ALL files and folders from this zip onto the top folder of your USB stick.
  2. Plug into your parked car (car ON, screen loaded) and wait ~15-20 seconds
     until the screen pops up "addioCable + IONIQ Tools - Logs Ready".
  3. Unplug the USB stick and attach 'addioCable-bugreport.txt' and/or
     'ioniqApp-bugreport.txt' to your GitHub Issue.
"""

UNINSTALL_README = f"""IONIQ All-in-One ({ver}) — 1-Step Full Uninstall Package
====================================================================
Removes BOTH addioCable and IONIQ Tools (100% back to factory stock).

  1. Copy ALL files and folders from this zip onto the top folder of your USB stick.
  2. Plug into your parked car (car ON, screen loaded) and wait 10-20 seconds
     for the screen to reboot automatically.
  3. Unplug the USB stick while the screen restarts.
"""

def add_file(zf, arcname, src_path, exec_bit=False):
    st = os.stat(src_path)
    zi = zipfile.ZipInfo.from_file(src_path, arcname)
    zi.compress_type = zipfile.ZIP_DEFLATED
    mode = 0o755 if (exec_bit or (st.st_mode & stat.S_IXUSR)) else 0o644
    zi.external_attr = (stat.S_IFREG | mode) << 16
    with open(src_path, "rb") as f:
        zf.writestr(zi, f.read(), compress_type=zipfile.ZIP_DEFLATED)

def add_text(zf, arcname, text):
    zi = zipfile.ZipInfo(arcname, (2026, 12, 22, 12, 0, 0))
    zi.compress_type = zipfile.ZIP_DEFLATED
    zi.external_attr = (stat.S_IFREG | 0o644) << 16
    zf.writestr(zi, text.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)

def add_docs(zf):
    for doc in ("LICENSE", "NOTICE.md"):
        p = os.path.join(repo_dir, doc)
        if os.path.isfile(p):
            add_file(zf, doc, p)

def build_install_zip(filename, mode_marker=None):
    out_path = os.path.join(zips_dir, filename)
    with zipfile.ZipFile(out_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        add_text(zf, "README-FIRST.txt", INSTALL_README)
        for root, dirs, files in os.walk(usb_dir):
            dirs.sort()
            for fn in sorted(files):
                full = os.path.join(root, fn)
                rel = os.path.relpath(full, usb_dir).replace(os.sep, "/")
                add_file(zf, rel, full)
        add_text(zf, "deploy-all", "1\n")
        if mode_marker:
            add_text(zf, mode_marker, "1\n")
        add_docs(zf)
    print(f"aio-zip: {out_path} ({os.path.getsize(out_path)} B)")

build_install_zip("IONIQ-AIO-USB-Install.zip", None)
build_install_zip("IONIQ-AIO-USB-Install-CarPlay-Only.zip", "mode-carplay")
build_install_zip("IONIQ-AIO-USB-Install-AndroidAuto-Only.zip", "mode-aa")

collect_path = os.path.join(zips_dir, "IONIQ-AIO-USB-Collect-Logs.zip")
with zipfile.ZipFile(collect_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    add_text(zf, "README-FIRST.txt", COLLECT_README)
    for rel in (
        "payload.sh",
        "iap2/payload.sh",
        "iap2/iap2vs",
        "scripts/collect_logs.sh",
        "ioniqapp/payload.sh",
        "ioniqapp/bin/collect_logs.sh",
        "ioniqapp/bin/ioniq-popup.sh",
        "ioniqapp/bin/ioniq-qmlpatch",
    ):
        p = os.path.join(usb_dir, rel)
        if os.path.isfile(p):
            add_file(zf, rel, p, exec_bit=True)
    add_text(zf, "collect", "1\n")
    add_docs(zf)
print(f"aio-zip: {collect_path} ({os.path.getsize(collect_path)} B)")

uninst_path = os.path.join(zips_dir, "IONIQ-AIO-USB-Uninstall.zip")
with zipfile.ZipFile(uninst_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    add_text(zf, "README-FIRST.txt", UNINSTALL_README)
    for rel in (
        "payload.sh",
        "iap2/payload.sh",
        "ioniqapp/payload.sh",
        "ioniqapp/bin/ioniq-popup.sh",
    ):
        p = os.path.join(usb_dir, rel)
        if os.path.isfile(p):
            add_file(zf, rel, p, exec_bit=True)
    add_text(zf, "uninstall-all", "1\n")
    add_docs(zf)
print(f"aio-zip: {uninst_path} ({os.path.getsize(uninst_path)} B)")
PYEOF

( cd "$ZIPS_DIR" && sha256_run IONIQ-AIO-USB-*.zip > SHA256SUMS.txt && sha256_run -c SHA256SUMS.txt >/dev/null )
echo "aio-sums: $ZIPS_DIR/SHA256SUMS.txt OK"
