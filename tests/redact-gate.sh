#!/bin/sh
# The privacy filter skips its slow rules for lines that cannot need them (lines marked "gate"). That must never
# change what it hides: made-up private data for every rule, filtered with and without the gates.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SRC="$ROOT/scripts/collect_logs.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
[ "$(grep -c '# gate$' "$SRC")" -eq 6 ] || fail "expected 6 gates"
sed '/# gate$/d' "$SRC" > "$TMP/full.sh"
mkdir -p "$TMP/om/iap2" "$TMP/run"
echo 'Hotspot-Secret-1' > "$TMP/om/iap2/ap.psk"
export COLLECT_RW_OM="$TMP/om" COLLECT_RUN_DIR="$TMP/run" COLLECT_RUN_OM="$TMP/run" COLLECT_RW_IQ="$TMP/iq"

# One rule per line; each must be changed by the filter
cat > "$TMP/private" <<'EOF'
key Hotspot-Secret-1 in the middle
key 486f7473706f742d5365637265742d31 as hex
wpa_passphrase="abcdefgh"
wpa_passphrase=abcdefgh
passphrase="abcdefgh"
passphrase: "abcdefgh"
psk="abcdefgh"
psk=abcdefgh
PSK=abcdefgh
password=abcdefgh
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIabc
ssid=SomeNet
	ssid SomeNet
SSID: "SomeNet"
ap_vendor_elements=dd0a00a040000000
got 12 chars 'Hello from the...' from phone
TX len=40 41424344
RX ch=2 41424344
iap2sock rx len=40 41424344
bplist-hex: 62706c697374
addr fe80::1234:56ff:fe78:9abc
000080FE000000001234567890ABCDEF
station 02:11:22:33:44:55 joined
node dev_02_11_22_33_44_55 up
id 02-11-22-33-44-55 seen
wpa: P2P: hexdump(len=6): 02 11 22 33 44 55
peer 02 11 22 33 44 55
ring ID 40 for peer ffffffde:ffffff9d:3:2f:62:4d prio 7
bt_mac=021122334455
mac=0x021122334455
bssid=021122334455
device_id=021122334455
Device ID is 0x021122334455
ID: 021122334455
BD_ADDR 021122334455
bdaddress: 0x021122334455
mac [2, 17, 34, 51, 68, 85]
mac [2,17,34,51,68,85]
uuid=12345678-1234-1234-1234-123456789abc
usb_transport_identifier: Some("00008120-001122334455")
SerialNumber=ABC123XYZ
SerialNumber = ABC123XYZ
hud: after Some("Main Street")
hud: road Some("Main Street")
hud: destination Some("Home")
hud: lane set #1 Some("keep left")
currentRoadName="Main Street"
after_maneuver_road_name: 'Main Street'
street="Main Street"
toward: "City"
roadName[Main Street]
RoadName=Main Street
destination="Home"
DestName: Home 12
maneuver_description="turn left into Main Street"
ManeuverDescription: turn left into Main Street
instruction="turn left into Main Street"
desc="turn left"
12:00:01 MMUS WRITE Data aa 04 06 e7 48 00 61 00
12:00:01 MMUS WRITE Data aa 04 04 9b 48 00 61 00
12:00:01.123  TX   0x6E7  48 00 61 00 75 00 70 00
VIN KMHLM41ABCU123456 read
VIN=5NMABCDEFGH123456
ATD+48123456789;
+CLIP: "+48123456789",145
+CLCC: 1,0,0,0,0,"+48123456789",145
+CNUM: "Anna","+48123456789",145
+COLP: "+48123456789",145
EOF
# ordinary lines, and the same private data behind a time and in front of more text
{
	cat "$TMP/private"
	sed 's/^/[  123.456] x: /' "$TMP/private"
	sed 's/$/ (end)/' "$TMP/private"
	echo '[12:00:00 up 5] CarPlay up, 44100 Hz, 2 ch'
	echo '1, 2, 3, 4'
	echo ''
	cat "$SRC"
} > "$TMP/in"
filter() { sh "$1" --redact-stdin; }
filter "$SRC" < "$TMP/in" > "$TMP/fast"
filter "$TMP/full.sh" < "$TMP/in" > "$TMP/slow"
cmp "$TMP/slow" "$TMP/fast" >/dev/null || { diff "$TMP/slow" "$TMP/fast" | head -n 10; fail "a gate changes the result"; }
filter "$SRC" < "$TMP/private" > "$TMP/out"
[ "$(wc -l < "$TMP/out")" = "$(wc -l < "$TMP/private")" ] || fail "lines are missing"
n=0
while IFS= read -r l; do
	n=$((n + 1))
	[ "$(sed -n "${n}p" "$TMP/out")" != "$l" ] || fail "not masked: $l"
done < "$TMP/private"
echo "redact-gate: ok ($n rules)"
