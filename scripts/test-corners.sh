#!/bin/sh
# Host test of the CarPlay corner fix in vendor/cpaac.c (docs/CORNERS.md). Linux, gcc, python3.
#
# Builds the shim natively, puts Apple's own CF-lite (from a checkout of the public CarPlay
# Communication Plug-in source, never vendored here) behind it as a stand-in for the unit's
# framework, calls the two hooks the way libAirPlay does and decodes the plists the phone would get.
#   git clone --depth 1 https://github.com/45clouds/WirelessCarPlay /tmp/WirelessCarPlay
#   SDK=/tmp/WirelessCarPlay/source/AccessorySDK scripts/test-corners.sh
set -eu
D=$(cd "$(dirname "$0")/.." && pwd)
SDK=${SDK:-/tmp/WirelessCarPlay/source/AccessorySDK}
OPUS=${OPUS:-$D/third_party/ioniq5-mods/iap2-bridge/third_party/opus-1.6.1}
T=$D/vendor/test/corners
W=${W:-$(mktemp -d)}
[ -s "$SDK/Support/CFLite.c" ] || { echo "missing $SDK/Support/CFLite.c (see the header of this script)" >&2; exit 2; }
mkdir -p "$W/inc" "$W/opus" "$W/run"
ln -sfn "$SDK/Support" "$W/inc/CoreUtils"
RUN=$W/run

SRCS=$(python3 - "$OPUS" <<'PYEOF'
import os, re, sys
root = sys.argv[1]
want = ["CELT_SOURCES", "SILK_SOURCES", "SILK_SOURCES_FLOAT", "OPUS_SOURCES", "OPUS_SOURCES_FLOAT"]
found = {}
for mk in ("celt_sources.mk", "silk_sources.mk", "opus_sources.mk"):
    text = re.sub(r"\\\n", " ", open(os.path.join(root, mk), encoding="utf-8").read())
    for line in text.splitlines():
        m = re.match(r"^\s*([A-Z0-9_]+)\s*=\s*(.*)$", line)
        if m and m.group(1) in want:
            found[m.group(1)] = m.group(2).split()
print(" ".join(x for k in want for x in found.get(k, [])))
PYEOF
)
export OPUS W
printf '%s\n' $SRCS | xargs -P "$(nproc 2>/dev/null || echo 4)" -I{} sh -c 'gcc -std=gnu99 -O1 -fPIC -fvisibility=hidden -w -DOPUS_BUILD -DUSE_ALLOCA -DHAVE_LRINTF -DHAVE_LRINT -DPACKAGE_VERSION=\"test\" -DOPUS_EXPORT= -I"$OPUS/include" -I"$OPUS/celt" -I"$OPUS/silk" -I"$OPUS/silk/float" -c "$OPUS/{}" -o "$W/opus/$(echo {} | tr / _).o"'
for f in cpaac aawireless; do
	gcc -c -fPIC -O2 -Wall -Wextra -Werror -Wno-unused-parameter -fno-stack-protector -U_FORTIFY_SOURCE -fvisibility=hidden \
		-DCPAAC_ALSA_WRITE_HOOKS=0 -DCPAAC_IAP2_LOG_MAX=2000 "-DCPAAC_RUNDIR=\"$RUN\"" -I"$OPUS/include" -o "$W/$f.o" "$D/vendor/$f.c"
done
gcc -shared -fPIC -Wl,-soname,libcpaac.so -Wl,-z,now -Wl,--no-undefined -o "$W/libcpaac.so" "$W/cpaac.o" "$W/aawireless.o" "$W"/opus/*.o -lc -ldl -lpthread -lm
CFL="-fPIC -O1 -w -D_GNU_SOURCE -DCFLITE_ENABLED=1 -DCFL_BINARY_PLISTS=1 -DDEBUG=0 -DNDEBUG -I$W/inc -I$SDK/Support"
for f in CFLite CFCompat CFLiteBinaryPlist; do gcc -c $CFL -o "$W/$f.o" "$SDK/Support/$f.c"; done
gcc -c $CFL -o "$W/fake_fw.o" "$T/fake_fw.c"
gcc -c -fPIC -w -o "$W/stubs.o" "$T/stubs.c"
gcc -shared -Wl,--no-undefined -o "$W/libfakefw.so" "$W/fake_fw.o" "$W/stubs.o" "$W/CFLite.o" "$W/CFCompat.o" "$W/CFLiteBinaryPlist.o" -lpthread
# the shim first, so the calls land in its hooks and RTLD_NEXT finds the stand-in
gcc -O1 -Wall -o "$W/drive" "$T/drive.c" -L"$W" -lcpaac -lfakefw -Wl,-rpath,"$W"

fail=0
O=$W/o.plist
dec() { python3 -I -c 'import plistlib,sys,json; print(json.dumps(plistlib.load(open(sys.argv[1],"rb")),sort_keys=True))' "$O"; }
conf() { rm -f "$RUN/cpaac.corners" "$RUN/cpaac.off" "$RUN/cpaac.ids"; [ -z "$1" ] || printf "$1" > "$RUN/cpaac.corners"; : > "$RUN/cpaac.log"; }
check() { # name, python expression over x (the decoded plist)
	if python3 -I -c 'import json,sys; x=json.loads(sys.argv[1]); sys.exit(0 if eval(sys.argv[2]) else 1)' "$(dec)" "$2"; then echo "ok   $1"
	else echo "FAIL $1: $(dec)"; fail=1; fi
}
info() { "$W/drive" info "$O" "$@" || fail=1; }
setup() { "$W/drive" setup "$O" "$@" || fail=1; }
E='x[0]'
conf "";                            info 1920; check "no config: entry untouched" "'cornerMasks' not in $E and 'viewAreas' not in $E and len($E)==8"
conf "masks=1\n";                   info 1920; check "masks=1: cornerMasks is boolean true" "$E['cornerMasks'] is True and 'viewAreas' not in $E and $E['widthPixels']==1920 and len($E)==9"
conf "masks = 1\r\nviewarea=1\r\n"; info 1920; check "masks+viewarea (CRLF, spaces): one full view area" "$E['cornerMasks'] is True and $E['viewAreas']==[{'widthPixels':1920,'heightPixels':720,'originXPixels':0,'originYPixels':0}] and $E['initialViewArea']==0"
conf "masks=1\nviewarea=1\n";       info 1280; check "split screen 1280: the view area follows the entry" "$E['viewAreas'][0]['widthPixels']==1280 and $E['widthPixels']==1280"
conf "viewarea=1\nfeature=1\n";     info 1920; check "viewarea/feature without masks: nothing" "'cornerMasks' not in $E and 'viewAreas' not in $E"
conf "masks=0\n";                   info 1920; check "masks=0: nothing" "'cornerMasks' not in $E"
conf "masks=1\n"; : > "$RUN/cpaac.off"; info 1920; check "kill switch cpaac.off: nothing" "'cornerMasks' not in $E"
conf "masks=1\n";                   info 1920 again; check "repeated /info: still set" "$E['cornerMasks'] is True"
n=$(grep -c 'corners: cornerMasks=true' "$RUN/cpaac.log" || true)
[ "$n" = 1 ] && echo "ok   logged once for two /info builds" || { echo "FAIL log lines: $n"; fail=1; }
OFFER="viewAreas iAPChannel cornerMasks hevc"
conf "";                            setup $OFFER; check "SETUP, no config: iAPChannel only (as before)" "x['enabledFeatures']==['iAPChannel']"
conf "masks=1\n";                   setup $OFFER; check "SETUP, masks=1: iAPChannel only" "x['enabledFeatures']==['iAPChannel']"
conf "masks=1\nviewarea=1\n";       setup $OFFER; check "SETUP, viewarea=1: + viewAreas" "x['enabledFeatures']==['iAPChannel','viewAreas']"
conf "masks=1\nviewarea=1\nfeature=1\n"; setup $OFFER; check "SETUP, feature=1: + cornerMasks" "x['enabledFeatures']==['iAPChannel','viewAreas','cornerMasks']"
conf "masks=1\nviewarea=1\nfeature=1\n"; setup iAPChannel hevc; check "SETUP, not offered by the phone: not added" "x['enabledFeatures']==['iAPChannel']"
conf "masks=1\nviewarea=1\nfeature=1\n"; printf 'enabledFeatures=\n' > "$RUN/cpaac.ids"; setup $OFFER; check "SETUP, iap2_noenabled opt-out still wins" "'enabledFeatures' not in x"
conf "masks=1\nviewarea=1\n"; printf 'deviceID=AA:BB:CC:DD:EE:FF\nenabledFeatures=iAPChannel\nextendedFeatures=vocoderInfo,enhancedRequestCarUI\n' > "$RUN/cpaac.ids"; setup $OFFER; check "SETUP, with the bridge's cpaac.ids" "x['enabledFeatures']==['iAPChannel','viewAreas']"
[ "$fail" = 0 ] && echo "ALL PASS ($W)" || echo "FAILURES ($W)"
exit "$fail"
