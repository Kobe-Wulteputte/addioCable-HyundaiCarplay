#!/usr/bin/env bash
# Build the optional bench tools separately from USB releases.
set -euo pipefail
cd "$(dirname "$0")/.."
project=third_party/ioniq5-mods/iap2-bridge
target=x86_64-unknown-linux-musl
export CARGO_ENCODED_RUSTFLAGS="-Clinker=$PWD/build/iap2-bridge/zig-ld.sh"$'\x1f'-Clink-self-contained=yes$'\x1f'-Crelocation-model=static$'\x1f'-Ctarget-feature=+crt-static$'\x1f'-Clink-arg=-static
rustup run "${TOOLCHAIN:-stable}" cargo build --locked --release --features bluez-aa \
    --example bluez_aa --example profile_check --manifest-path "$project/Cargo.toml" --target "$target"
src="$project/target/$target/release/examples"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
scripts/package-usb-wifi.sh "$tmp/pkg"
out=$tmp/bluez-bench
mkdir -p "$out/radio" dist
cp "$src/bluez_aa" "$out/bluez-aa"
cp "$src/profile_check" "$out/profile-check"
cp scripts/{bluez-aa-bench,ndg63}.sh "$out/"
cp -R "$tmp/pkg/"{usb-wifi.sh,usb-projection.sh,_car_load.sh,radio.sh,etc,LICENSE,LICENSE.md,GPL-2.0.txt} "$out/radio/"
for tool in "$out/bluez-aa" "$out/profile-check"; do
    file "$tool" | grep -q 'ELF 64-bit LSB executable.*statically linked'
done
( cd "$out"; find . -type f ! -name SHA256SUMS -print | LC_ALL=C sort | while read -r name; do
    shasum -a 256 "$name"
done > SHA256SUMS
shasum -a 256 -c SHA256SUMS )
tar -czf dist/bluez-bench.tar.gz -C "$tmp" bluez-bench
