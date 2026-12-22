#!/usr/bin/env bash
# Build the temporary driver test separately from public installers.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
scripts/package-usb-wifi.sh "$tmp/pkg"
mkdir -p "$tmp/usb/ev6-test/drivers" dist
cp scripts/ev6-bind-test.sh "$tmp/usb/payload.sh"
cp build/iap2-bridge/bundle/iap2bt "$tmp/usb/ev6-test/"
cp -R "$tmp/pkg/"{ndg63.sh,usb-wifi.sh,_car_load.sh,radio.sh,etc,LICENSE,LICENSE.md,GPL-2.0.txt} "$tmp/usb/ev6-test/"
cp "$tmp/pkg/drivers/88x2bu.ko" "$tmp/usb/ev6-test/drivers/"
python3 - "$tmp/usb" <<'PY'
from hashlib import sha256
from pathlib import Path
import sys, zipfile
base = Path(sys.argv[1])
package = base / "ev6-test"
files = sorted(p for p in package.rglob("*") if p.is_file())
(package / "SHA256SUMS").write_text("".join(
    f"{sha256(p.read_bytes()).hexdigest()}  {p.relative_to(package)}\n" for p in files))
with zipfile.ZipFile("dist/EV6-Bind-Test.zip", "w", zipfile.ZIP_DEFLATED) as z:
    for p in sorted(base.rglob("*")):
        if p.is_file():
            z.write(p, p.relative_to(base))
PY
