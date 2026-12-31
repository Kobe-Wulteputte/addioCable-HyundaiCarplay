#!/bin/sh
# tests/vs-unpause.sh - the radio is paused with media volume 0 and CarPlay Ultra is switched off: iap2vs does not run
# any more, so start_vs has to give the volume back once. Runs start_vs from the template with stand-ins.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=${1:-$ROOT/templates/iap2_bridge.sh.in}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
awk 'index($0, "start_vs(){") == 1 { on = 1 } on { print } on && /^}/ { exit }' "$SRC" > "$TMP/fn.sh"
[ -s "$TMP/fn.sh" ] || fail "start_vs not found"
R=$TMP/run; OM=$TMP/om; B=$TMP/bin
mkdir -p "$R" "$OM/iap2" "$B"
printf '#!/bin/sh\necho "$*" >> "%s/calls"\n' "$TMP" > "$OM/iap2/iap2vs"; chmod 755 "$OM/iap2/iap2vs"
L() { :; }; chsmack() { :; }; vs_info() { return 1; }; stop_vs() { echo stop >> "$TMP/calls"; }
put_program() { cp "$1" "$2"; chmod 755 "$2"; }; setsid() { "$@"; }
. "$TMP/fn.sh"
set +e
run() { : > "$TMP/calls"; start_vs; wait; tr '\n' ' ' < "$TMP/calls"; }

[ "$(run)" = "stop " ] || fail "no pause: nothing to give back"
echo 12 > "$OM/iap2/vs_radio_paused"
[ "$(run)" = "stop unpause " ] || fail "Ultra off during a pause: $(run)"
echo "vs-unpause.sh: OK"
