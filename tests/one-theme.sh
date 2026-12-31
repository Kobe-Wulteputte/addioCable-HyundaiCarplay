#!/bin/sh
# The launcher waits for the screens that are laid over at boot: only the theme of the car, all three until it is
# known, the right one again after it changed; off always takes all three away.
set -eu
cd "$(dirname "$0")/.."
SRC=templates/iap2_bridge.sh.in; TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { echo "one-theme: FAIL: $*" >&2; exit 1; }
for f in bind_themes gui_code theme_learn popup_bind popup_unbind bt_ui_bind bt_ui_unbind; do
	N="$f" awk 'index($0, ENVIRON["N"] "(){") == 1 { on = 1 } on { print } on && /^}/ { exit }' "$SRC"
done | sed "s#/app/share#$TMP/app#g; s#/proc/mounts#$TMP/mounts#g; s#\"/proc/#\"$TMP/proc/#g" > "$TMP/f.sh"
[ "$(grep -c '(){' "$TMP/f.sh")" = 7 ] || fail "functions not found"
R=$TMP/run; OM=$TMP/om; GUI_CODE=$OM/iap2/vehicle_gui; POPUP_XML=$TMP/app/none.xml; mkdir -p "$R" "$OM/iap2" "$TMP/proc/7"
: "$R" "$GUI_CODE" "$POPUP_XML"
for t in eco3.0 new2.0 genesis; do
	mkdir -p "$TMP/app/SystemPopup/qml_$t" "$TMP/app/BluetoothHMI/qml/$t/Component"
	echo '    id: textNotice' > "$TMP/app/SystemPopup/qml_$t/typeB.qml"
	echo '    //Icon Drag' > "$TMP/app/BluetoothHMI/qml/$t/Component/General_Visual_Item.qml"
done
. "$TMP/f.sh"
L() { echo "$*" >> "$TMP/log"; }; chsmack() { :; }; wireless_mode() { echo both; }
mount() { echo "x $3 x" >> "$TMP/mounts"; }
umount() { grep -v " $1 " "$TMP/mounts" > "$TMP/m" || true; mv "$TMP/m" "$TMP/mounts"; }
pidof() { [ "$1" = "$app" ] && echo 7; }
start() { : > "$TMP/mounts"; : > "$TMP/log"; popup_bind; bt_ui_bind; }
laid() { sed -n 's/.*SystemPopup\/qml_\([a-z0-9.]*\)\/.*/p:\1/p; s/.*BluetoothHMI\/qml\/\([a-z0-9.]*\)\/.*/b:\1/p' "$TMP/mounts" | tr '\n' ' '; }
is() { [ "$(laid)" = "$1" ] || fail "$2: $(laid), not $1"; }
all="p:eco3.0 p:new2.0 p:genesis b:eco3.0 b:new2.0 b:genesis "

app=AppHomeScreen; start; is "$all" "theme not known"
theme_learn; [ ! -e "$GUI_CODE" ] || fail "learned from an app that is not there"
printf '/app/bin/AppHomeScreen\0-cv:5\0-et:0\0-gui:1\0-sc:1\0' > "$TMP/proc/7/cmdline"
theme_learn; [ "$(cat "$GUI_CODE")" = 1 ] || fail "theme not kept"; is "$all" "laid over twice"
start; is "p:new2.0 b:new2.0 " "known theme"
[ "$(grep -c bound "$TMP/log")" = 2 ] || fail "log: $(cat "$TMP/log")"
: > "$TMP/log"; theme_learn; [ ! -s "$TMP/log" ] || fail "same theme: $(cat "$TMP/log")"
# another car, or another variant: right from the end of that boot on
app=ApplicationManager; printf 'x\0-gui:3\0' > "$TMP/proc/7/cmdline"
theme_learn; is "p:new2.0 b:new2.0 p:eco3.0 b:eco3.0 " "changed theme"
start; is "p:eco3.0 b:eco3.0 " "after a change"
echo 2 > "$GUI_CODE"; start; is "p:genesis b:genesis " "genesis"
for bad in "" 9 x; do echo "$bad" > "$GUI_CODE"; start; is "$all" "code '$bad'"; done
echo 1 > "$GUI_CODE"; popup_unbind; bt_ui_unbind; is "" "off with another theme known"
grep -q '^  theme_learn$' "$SRC" || fail "never learned"
echo "one-theme: ok"
