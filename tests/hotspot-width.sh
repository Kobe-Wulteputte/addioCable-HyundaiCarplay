#!/bin/sh
# ht40-on, vht80-on and no-vht on the stick: each must leave only its own width behind,
# and iap2_bridge.sh must check vht80/ht40 before no_vht so explicit upgrades are never shadowed.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
D="$TMP/om/iap2"
has_marker() { [ "$MARK" = "$1" ]; }
consume_marker() { :; }
open_smack() { :; }
log() { :; }
reboot_hu() { :; }
n=0
for pair in ht40-on:ht40 vht80-on:vht80 no-vht:no_vht; do
	MARK=${pair%%:*}; want=${pair#*:}
	# the marker on its own (block at the start of a line), and together with an install (one indented line)
	sed -n "/^if has_marker $MARK; then\$/,/^fi\$/p" "$ROOT/usb-control/payload.sh" | sed "s#/rw_data/om#$TMP/om#g" > "$TMP/alone.sh"
	sed -n "/^	if has_marker $MARK; then .*fi\$/p" "$ROOT/usb-control/payload.sh" | sed "s#/rw_data/om#$TMP/om#g" > "$TMP/install.sh"
	for how in alone install; do
		[ -s "$TMP/$how.sh" ] || fail "$MARK ($how) not found in payload.sh"
		rm -rf "$D"; mkdir -p "$D"; : > "$D/ht40"; : > "$D/vht80"; : > "$D/no_vht"
		( . "$TMP/$how.sh" )
		[ "$(ls "$D")" = "$want" ] || fail "$MARK ($how) left: $(ls "$D" | tr '\n' ' ')"
		n=$((n + 1))
	done
done
echo "hotspot-width: ok ($n cases)"
