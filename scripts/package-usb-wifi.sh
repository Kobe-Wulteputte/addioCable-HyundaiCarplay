#!/usr/bin/env bash
# Assemble the USB Wi-Fi package from this repo's loader and the kernel modules that
# scripts/build-usb-wifi-drivers.sh built from pinned upstream sources. Nothing is
# downloaded here, and every file is checked against the pinned manifest.
# Usage: package-usb-wifi.sh DEST [SOURCE_TARBALL]
#   USB_WIFI_DRIVERS  build output (default: dist/usb-wifi-drivers)
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
recipe=$here/third_party/usb-wifi
built=${USB_WIFI_DRIVERS:-$here/dist/usb-wifi-drivers}
if [[ ! -d $built/drivers || ! -f $built/firmware/rt2870.bin ]]; then
    echo "package-usb-wifi: no built drivers in $built" >&2
    echo "  run: scripts/build-usb-wifi-drivers.sh $built" >&2
    exit 1
fi
dest=${1:?output directory}
mkdir -p "$dest"
cp -R "$recipe/package/." "$dest/"
cp -R "$built/drivers" "$built/firmware" "$dest/"
cp "$here/scripts/usb-wifi.sh" "$here/scripts/usb-projection.sh" "$dest/"
cp "$recipe"/LICENSE "$recipe"/LICENSE.8821au "$recipe"/LICENSE.8851bu "$dest/"
cp "$here/LICENSE" "$dest/LICENSE.md"
( cd "$dest"
  if command -v sha256sum >/dev/null; then sha256sum -c etc/SHA256SUMS
  else shasum -a 256 -c etc/SHA256SUMS; fi
)
# Corresponding source for the published modules: the recipe plus the unmodified
# upstream archives it was built from.
if [[ -n ${2:-} ]]; then
    input=${USB_WIFI_INPUT:-$built/input}
    [[ -d $input ]] || { echo "package-usb-wifi: no source archives in $input" >&2; exit 1; }
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    mkdir -p "$tmp/usb-wifi-source"
    cp "$recipe"/{Dockerfile,build.sh,compat.py,fetch.sh,upstream.config,README.md,LICENSE,LICENSE.8821au,LICENSE.8851bu} \
        "$recipe/package/GPL-2.0.txt" "$recipe/package/LICENCE.ralink-firmware.txt" "$tmp/usb-wifi-source/"
    cp -R "$input" "$tmp/usb-wifi-source/input"
    tar -czf "$2" -C "$tmp" usb-wifi-source
fi
