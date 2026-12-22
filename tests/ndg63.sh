#!/usr/bin/env bash
# Synthetic process identities and NDG endpoints. No vehicle files needed.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
cp scripts/{ndg63,usb-projection}.sh "$tmp/"
cd "$tmp"
export LC_ALL=C
mkdir -p tmp app/bin proc/123/fd run/ndg_aa
touch app/bin/vbtd-63
ln -s "$PWD/app/bin/vbtd-63" tmp/vbtd
ln -s "$PWD/app/bin/vbtd-63" proc/123/exe
echo '1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 100' > proc/123/stat
pidof(){ echo "$pids"; }
sha256sum(){ echo "$hash  $1"; }
refuse(){ if "$@"; then echo "unexpected success: $*"; exit 1; fi; }
. ./ndg63.sh
pids=123 hash=wrong
refuse ndg63_verify "$PWD"
hash=c56b68fdd35b16b95688ab54a48ffb9f18034d925c057e86f8b9fe304f8b26b9
pids="123 456"
refuse ndg63_verify "$PWD"
pids=123
id=$(ndg63_verify "$PWD")
[ "$id" = 123:100 ]
refuse ndg63_ready "$id" "$PWD"
mkfifo run/ndg_aa/vbtd_cmd
printf 'ndg_vbtd_bridge loaded into pid 123 exe=/app/bin/vbtd-63 base=0\narm: HOOKED\n' > run/ndg_aa/vbtd.log
refuse ndg63_ready "$id" "$PWD"
ln -s "$PWD/run/ndg_aa/vbtd_cmd" proc/123/fd/8
ndg63_ready "$id" "$PWD"
touch tmp/.ndg_carplay.pid
refuse ndg63_ready "$id" "$PWD"
rm tmp/.ndg_carplay.pid
echo 'disarm: RESTORED' >> run/ndg_aa/vbtd.log
refuse ndg63_ready "$id" "$PWD"
echo 'arm: already' >> run/ndg_aa/vbtd.log
ndg63_ready "$id" "$PWD"
sed 's/100$/101/' proc/123/stat > changed
mv changed proc/123/stat
refuse ndg63_ready "$id" "$PWD"
echo "NDG 63 identity and provider checks passed"
