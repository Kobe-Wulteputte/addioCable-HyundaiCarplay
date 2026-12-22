#!/usr/bin/env bash
# Build the standalone EV6 discovery diagnostic without an installer or driver.
set -euo pipefail
cd "$(dirname "$0")/.."
project=third_party/ioniq5-mods/iap2-bridge
target=x86_64-unknown-linux-musl
export CARGO_ENCODED_RUSTFLAGS="-Clinker=$PWD/build/iap2-bridge/zig-ld.sh"$'\x1f'-Clink-self-contained=yes$'\x1f'-Crelocation-model=static$'\x1f'-Ctarget-feature=+crt-static$'\x1f'-Clink-arg=-static
rustup run "${TOOLCHAIN:-stable}" cargo build --locked --release --example profile_check \
    --manifest-path "$project/Cargo.toml" --target "$target"
binary="$project/target/$target/release/examples/profile_check"
file "$binary" | grep -q 'ELF 64-bit LSB executable.*statically linked'
mkdir -p dist
python3 - "$binary" <<'PY'
from hashlib import sha256
from pathlib import Path
import sys, zipfile

files = {"profile-check": Path(sys.argv[1]), "ndg63.sh": Path("scripts/ndg63.sh")}
with zipfile.ZipFile("dist/EV6-Profile-Check.zip", "w", zipfile.ZIP_DEFLATED) as z:
    z.write("scripts/ev6-profile-check.sh", "payload.sh")
    for name, path in files.items():
        z.write(path, "ev6-profile/" + name)
    z.writestr("ev6-profile/SHA256SUMS", "".join(
        f"{sha256(p.read_bytes()).hexdigest()}  {n}\n" for n,p in files.items()))
PY
