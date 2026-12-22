#!/usr/bin/env bash
# gen_vspi.sh — the vehicle-state (CarPlay climate) parts that come from LIVI:
#   vspi.bplist  LIVI's vehicleStateProtocolInfo, the /info entry that describes the car to iOS
#   iap2vs       the program that answers the phone's requests with the car's climate settings
#                (iap2vs.rs; climate_can.rs listens to CAN; climate_cmd.rs: CarPlay's taps as the
#                stock screen's commands, off unless the owner turns it on)
# Built on the host from LIVI's own source at the revision iap2bt already pins
# (livi-cp/src/{vehicle_state*,bplist,opack,image_archive}.rs from the cargo git checkout), so nothing
# is copied into this repository. Based on LIVI by Lasse Heitgres (https://github.com/f-io/LIVI),
# GPL-3.0-or-later.
#   usage: gen_vspi.sh <out.bplist> [<out iap2vs, static x86_64 for the unit>]
set -euo pipefail
OUT=${1:?usage: gen_vspi.sh <out.bplist> [<out iap2vs>]}
BIN=${2:-}
D=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$D/../.." && pwd)
REV=$(sed -n 's/^livi-helper-stack = .*rev = "\([0-9a-f]*\)".*/\1/p' "$ROOT/third_party/ioniq5-mods/iap2-bridge/Cargo.toml")
[ -n "$REV" ] || { echo "gen_vspi: LIVI rev not found in iap2-bridge/Cargo.toml" >&2; exit 1; }
CH=${CARGO_HOME:-$HOME/.cargo}
SRC=""
for c in "$CH"/git/checkouts/livi-*/"${REV:0:7}"/native/crates/livi-cp/src; do
  [ -f "$c/vehicle_state.rs" ] && SRC=$c && break
done
if [ -z "$SRC" ]; then
  echo "gen_vspi: LIVI $REV not checked out yet - fetching via iap2-bridge" >&2
  ( cd "$ROOT/third_party/ioniq5-mods/iap2-bridge" && cargo fetch -q )
  for c in "$CH"/git/checkouts/livi-*/"${REV:0:7}"/native/crates/livi-cp/src; do
    [ -f "$c/vehicle_state.rs" ] && SRC=$c && break
  done
fi
[ -n "$SRC" ] || { echo "gen_vspi: livi-cp source for $REV not found under $CH/git/checkouts" >&2; exit 1; }

W=$D/out/vspi-gen
rm -rf "$W/src"; mkdir -p "$W/src"
# (vehicle_state.rs declares its tests module under #[cfg(test)] only: tests.rs is left out)
cp "$SRC/vehicle_state.rs" "$SRC/bplist.rs" "$SRC/opack.rs" "$SRC/image_archive.rs" "$W/src/"
cp -R "$SRC/vehicle_state" "$W/src/vehicle_state"
rm -f "$W/src/vehicle_state/tests.rs"
# the key <-> characteristic table is private in LIVI; iap2vs looks up what the phone wrote in it
sed -i.bak 's/^const CLIMATE_KEYS: /pub const CLIMATE_KEYS: /' "$W/src/vehicle_state.rs" && rm -f "$W/src/vehicle_state.rs.bak"
grep -q '^pub const CLIMATE_KEYS: ' "$W/src/vehicle_state.rs" || { echo "gen_vspi: CLIMATE_KEYS not found" >&2; exit 1; }
# the seat service is iOS's CAFSeatHeatingCooling, one signed level: below 0 is ventilation. LIVI only declares
# heating 0..2; here each seat gets the steps the car says it has (climate_can.rs), and no service if it has none
sed -i.bak '/0x3100_0021/s/\.up_to(2)/.between(crate::climate_can::seat_lowest(iid), crate::climate_can::seat_highest(iid), 1.0)/' "$W/src/vehicle_state/body.rs" && rm -f "$W/src/vehicle_state/body.rs.bak"
grep -q '0x3100_0021.*between(crate::climate_can::seat_lowest(iid)' "$W/src/vehicle_state/body.rs" || { echo "gen_vspi: seat level not found" >&2; exit 1; }
sed -i.bak 's/^    services\.extend(BELTS/    services.retain(|s| crate::climate_can::has_seat(s.iid));\n&/' "$W/src/vehicle_state/body.rs" && rm -f "$W/src/vehicle_state/body.rs.bak"
grep -q 'has_seat(s.iid)' "$W/src/vehicle_state/body.rs" || { echo "gen_vspi: seat services not found" >&2; exit 1; }
sed -i.bak 's/Value::Bool(\*level > 0)/Value::Bool(*level != 0)/' "$W/src/vehicle_state/rules.rs" && rm -f "$W/src/vehicle_state/rules.rs.bak"
grep -q 'Value::Bool(\*level != 0)' "$W/src/vehicle_state/rules.rs" || { echo "gen_vspi: seat on/off rule not found" >&2; exit 1; }
# LIVI's plist writer is unsigned and turns -3 into 0; as a wrapped u64 it writes the 8-byte two's complement plists use
sed -i.bak 's/bplist::Value::Int(u64::try_from(\*n).unwrap_or(0))/bplist::Value::Int(*n as u64)/' "$W/src/vehicle_state/wire.rs" && rm -f "$W/src/vehicle_state/wire.rs.bak"
grep -q 'bplist::Value::Int(\*n as u64)' "$W/src/vehicle_state/wire.rs" || { echo "gen_vspi: plist integers not found" >&2; exit 1; }
# iOS writes -1 (ventilation 1) as the one byte 0x07; LIVI's reader does not know it and drops the whole message
sed -i.bak 's/^\( *\)0x30\.\.=0x33 => {/\10x07 => Value::Int(-1),\n&/' "$W/src/opack.rs"
rm -f "$W/src/opack.rs.bak"
grep -q '0x07 => ' "$W/src/opack.rs" || { echo "gen_vspi: opack integers not found" >&2; exit 1; }
cat > "$W/Cargo.toml" <<'EOF'
[package]
name = "iap2vs"
version = "0.1.0"
edition = "2024"
publish = false
[dependencies]
serde_json = "1"
livi-base = { path = "@LIVI_BASE@" }
[target.'cfg(unix)'.dependencies]
libc = "0.2"
[workspace]
[profile.release]
opt-level = "s"
lto = true
codegen-units = 1
strip = true
panic = "abort"
EOF
sed -i.bak "s|@LIVI_BASE@|$SRC/../../livi-base|" "$W/Cargo.toml" && rm -f "$W/Cargo.toml.bak"
cp "$D/iap2vs.rs" "$W/src/main.rs"
cp "$D/climate_can.rs" "$D/climate_cmd.rs" "$W/src/"
( cd "$W" && cargo run -q --release -- describe 2>"$W/stderr.txt" ) > "$OUT.tmp" || { cat "$W/stderr.txt" >&2; rm -f "$OUT.tmp"; exit 1; }
grep -q '^key vehicleStateProtocolInfo$' "$W/stderr.txt" || { echo "gen_vspi: unexpected key" >&2; cat "$W/stderr.txt" >&2; exit 1; }
head -c 8 "$OUT.tmp" | grep -q '^bplist00' || { echo "gen_vspi: output is not a binary plist" >&2; exit 1; }
mv -f "$OUT.tmp" "$OUT"
echo "vspi.bplist: $(wc -c < "$OUT" | tr -d ' ') bytes (LIVI $REV)"

[ -n "$BIN" ] || exit 0
# static, non-PIE, like build_iap2bt.sh
T=x86_64-unknown-linux-musl
CARGO_ENCODED_RUSTFLAGS="-Clinker=$D/zig-ld.sh"$'\x1f'-Clink-self-contained=yes$'\x1f'-Crelocation-model=static$'\x1f'-Ctarget-feature=+crt-static$'\x1f'-Clink-arg=-static \
  rustup run "${TOOLCHAIN:-stable}" cargo build -q --release --manifest-path "$W/Cargo.toml" --target $T
file "$W/target/$T/release/iap2vs" | grep -q "ELF 64-bit LSB executable" || { echo "gen_vspi: iap2vs is not a static ET_EXEC" >&2; exit 1; }
cp "$W/target/$T/release/iap2vs" "$BIN" && chmod 755 "$BIN"
echo "iap2vs: $(wc -c < "$BIN" | tr -d ' ') bytes"
