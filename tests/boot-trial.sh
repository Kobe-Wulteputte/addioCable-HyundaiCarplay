#!/bin/sh
# tests/boot-trial.sh - (1) boot.trial: two boots that did not come up still end in a stock boot, boots that
# were only cut short (ignition off before bootrun was done) get four; (2) the AP keeper's watchdogs do
# not stay off behind the pid file of a bootrun that is gone.
# Runs the shipped code from the template.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=${1:-$ROOT/templates/iap2_bridge.sh.in}
TMP=$(mktemp -d)
trap 'kill "${live:-}" 2>/dev/null || true; rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
for f in trial_read trial_write trial_limit trial_settle put_program bootrun_running; do
	awk -v n="$f" 'index($0, n "(){") == 1 { on = 1 } on { print } on && /^}/ { exit }' "$SRC"
done > "$TMP/fns.sh"
# the check in `boot`, and what bootrun does with the verdict
awk '/nothing to do"; exit 0; }/ { on = 1; next } on { print } on && /trial_write "\$TRIAL"/ { exit }' "$SRC" > "$TMP/early.sh"
awk '/^  if boot_check; then/ { on = 1 } on { print } on && /^  fi/ { exit }' "$SRC" > "$TMP/late.sh"
for f in fns early late; do [ -s "$TMP/$f.sh" ] || fail "could not take $f out of $SRC"; done

# the stopped boot starts trial_settle in the background; here it runs in its place
sed 's/setsid sh "\$0" trialsettle "\$n".*/trial_settle "$n"/' "$TMP/early.sh" > "$TMP/early.new"; mv "$TMP/early.new" "$TMP/early.sh"
grep -q 'trial_settle "\$n"' "$TMP/early.sh" || fail "a boot that the limit stops does not look after itself"
UP_OK=""; TRIAL_WAIT=0
pidof() { [ -n "$UP_OK" ]; }
chsmack() { :; }

OM=$TMP/om; R=$TMP/run; CONF=$TMP/conf; TRIAL=$OM/iap2/boot.trial; USB_EARLY=0
mkdir -p "$OM/iap2" "$R"
L() { echo "$*" >> "$TMP/log"; }
sync() { :; }
audio_down() { :; }; vbtd_patched() { :; }; hudshim_up() { :; }; lane_send() { :; }; ap_on_air() { return 1; }
. "$TMP/fns.sh"
boot() { # boot ok|bad|cut -> prints run or stock
	verdict=$1
	(	. "$TMP/early.sh"
		echo run
		[ "$verdict" != cut ] || exit 0
		boot_check() { [ "$verdict" = ok ]; }
		. "$TMP/late.sh" || :
	) > "$TMP/out"
	grep -q run "$TMP/out" && echo run || echo stock
}
seq_of() { r=""; for v in "$@"; do r="$r $(boot "$v")"; done; echo "${r# }"; }
reset() { echo 0 > "$TRIAL"; rm -f "$TRIAL.retries"; }

reset; [ "$(seq_of bad bad ok)" = "run run stock" ] || fail "a build that does not come up must give stock after 2 boots"
reset; [ "$(seq_of cut cut cut ok cut)" = "run run run run run" ] || fail "short drives switched the start at boot off"
[ "$(cat "$TRIAL")" = 1 ] || fail "a good boot does not reset the count"
reset; [ "$(seq_of cut cut cut cut ok)" = "run run run run stock" ] || fail "cut-short boots must have a limit too"
reset; [ "$(seq_of cut bad ok)" = "run run stock" ] || fail "one failed and one cut-short boot"
reset; [ "$(seq_of cut cut cut)" = "run run run" ] || fail "an old failed boot counts after a reset"
reset; [ "$(seq_of bad ok cut cut cut)" = "run run run run run" ] || fail "a good boot does not forget the failed one"
# a stock boot that stays up lets the next one try again, 3 times until one is good
UP_OK=1
reset; [ "$(seq_of cut cut cut cut ok ok cut)" = "run run run run stock run run" ] || fail "short drives switch the start at boot off for good"
[ ! -e "$TRIAL.retries" ] || fail "a good boot leaves the tries used"
reset; [ "$(seq_of bad bad x bad x bad x bad x x)" = "run run stock run stock run stock run stock stock" ] || fail "a build that never comes up must end in stock boots"
UP_OK=""; reset; [ "$(seq_of bad bad x x)" = "run run stock stock" ] || fail "a stock boot that did not stay up is no reason to try again"
rm -f "$TRIAL.failed"
echo junk > "$TRIAL"; : > "$TRIAL.failed"; [ "$(seq_of ok)" = stock ] || fail "unreadable count with a failed boot"
: > "$TMP/log"
if trial_write "$TMP/none/boot.trial" 1 2> /dev/null; then fail "trial_write says ok without writing"; fi
grep -q 'could not write' "$TMP/log" || fail "a failed trial_write is not logged"

echo new > "$TMP/prog"; echo old > "$TMP/run.prog"
cp() { command cp "$@"; [ -z "${FULL:-}" ] || : > "$2"; }	# a full disk: an empty file and, with BusyBox, not always an error
FULL=1; if put_program "$TMP/prog" "$TMP/run.prog"; then fail "a cut-off copy counts as good"; fi
[ "$(cat "$TMP/run.prog")" = old ] && [ ! -e "$TMP/run.prog.new" ] || fail "a full disk has destroyed the program"
FULL=""; put_program "$TMP/prog" "$TMP/run.prog" || fail "put_program"
[ "$(cat "$TMP/run.prog")" = new ] && [ -x "$TMP/run.prog" ] || fail "the new program is not in place"
unset -f cp

if bootrun_running; then fail "bootrun without a pid file"; fi
sleep 60 & live=$!
echo "$live" > "$R/bootrun.pid"; bootrun_running || fail "a running bootrun is not seen"
kill "$live"; wait "$live" 2>/dev/null || true
if bootrun_running; then fail "a dead bootrun counts as running"; fi
[ ! -e "$R/bootrun.pid" ] || fail "stale pid file left"
: > "$R/bootrun.pid"; if bootrun_running; then fail "empty pid file"; fi
if grep -n '! -f "\$R/bootrun.pid"' "$SRC"; then fail "a watchdog still looks at the pid file only"; fi
echo "boot-trial: ok"
