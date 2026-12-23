#!/usr/bin/env bash
# Build the USB Wi-Fi kernel modules from pinned upstream sources and check every
# file against the manifest the loader enforces on the car.
# Usage: build-usb-wifi-drivers.sh OUT_DIR [INPUT_DIR]
#   OUT_DIR    receives drivers/*.ko and firmware/rt2870.bin
#   INPUT_DIR  already-fetched source archives (default: fetched into OUT_DIR/input)
# Needs Linux or macOS with Docker, curl, sha256sum (or shasum) and Python 3.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
recipe=$here/third_party/usb-wifi
out=$(mkdir -p "${1:?output directory}" && cd "$1" && pwd)
input=${2:-$out/input}
if [[ -z ${2:-} ]]; then
    mkdir -p "$input"
    if command -v sha256sum >/dev/null; then sh "$recipe/fetch.sh" "$input"
    else PATH="$out/.bin:$PATH"; mkdir -p "$out/.bin"
         printf '#!/bin/sh\nexec shasum -a 256 "$@"\n' > "$out/.bin/sha256sum"; chmod +x "$out/.bin/sha256sum"
         sh "$recipe/fetch.sh" "$input"; fi
fi
input=$(cd "$input" && pwd)
raw=$out/raw
rm -rf "$raw" "$out/drivers" "$out/firmware"
mkdir -p "$raw" "$out/drivers" "$out/firmware"
docker build -t addiocable-usb-wifi - < "$recipe/Dockerfile" >&2
docker run --rm --network none \
    -v "$input:/input:ro" -v "$recipe:/recipe:ro" -v "$raw:/out" \
    addiocable-usb-wifi sh /recipe/build.sh
for f in "$raw"/*.raw.ko; do
    n=$(basename "$f" .raw.ko)
    python3 "$recipe/compat.py" "$f" "$out/drivers/$n.ko"
done
cp "$input/rt2870.bin" "$out/firmware/rt2870.bin"
cp "$recipe/package/etc/usb-wifi" "$out/usb-wifi.table"
# Every built file must match the pinned manifest byte for byte.
( cd "$out"
  mkdir -p etc && cp usb-wifi.table etc/usb-wifi
  if command -v sha256sum >/dev/null; then sha256sum -c "$recipe/package/etc/SHA256SUMS"
  else shasum -a 256 -c "$recipe/package/etc/SHA256SUMS"; fi
  rm -rf etc usb-wifi.table
)
echo "USB Wi-Fi drivers built and verified in $out"
