#!/usr/bin/env bash
# Extract only the published driver package, never a developer's working tree.
set -euo pipefail
rev=479a5733e4376e5e0c899fab3dcdc16702d8a739
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
repo=${NDG_REPO:-}
if [[ -z "$repo" ]]; then
    repo=$tmp/repo
    git init -q "$repo"
    git -C "$repo" fetch -q --depth=1 https://github.com/arvkmr/ndg.git "$rev"
fi
src=tooling/modules/usb-wifi
git -C "$repo" archive "$rev" "$src"/{drivers,etc,firmware,radio.sh,_car_load.sh} \
    third_party/usb-wifi tooling/licenses/{GPL-2.0,LICENCE.ralink-firmware}.txt LICENSE.md |
    tar -xf - -C "$tmp"
dest=${1:?output directory}
mkdir -p "$dest"
cp -R "$tmp/$src/." "$dest/"
cp "$here/usb-wifi.sh" "$here/usb-projection.sh" "$here/ndg63.sh" "$dest/"
cp "$tmp"/tooling/licenses/* "$tmp"/third_party/usb-wifi/LICENSE* "$tmp/LICENSE.md" "$dest/"
( cd "$dest"
  if command -v sha256sum >/dev/null; then sha256sum -c etc/SHA256SUMS
  else shasum -a 256 -c etc/SHA256SUMS; fi
)
# Include corresponding sources alongside public release downloads.
if [[ -n ${2:-} ]]; then
    mv "$tmp/third_party/usb-wifi" "$tmp/usb-wifi-source"
    cp "$dest/GPL-2.0.txt" "$tmp/usb-wifi-source/"
    sh "$tmp/usb-wifi-source/fetch.sh" "$tmp/usb-wifi-source/input"
    tar -czf "$2" -C "$tmp" usb-wifi-source
fi
