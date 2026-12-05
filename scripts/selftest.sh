#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# selftest.sh - exercise install.sh / uninstall.sh / calibrate.py on a COPY
# of the boot partition and of the labwc config. Nothing live is modified.
# Run on the Pi as a normal user:   bash scripts/selftest.sh

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REAL_BOOT=/boot/firmware; [ -d "$REAL_BOOT/overlays" ] || REAL_BOOT=/boot

PASS=0; FAIL=0
pass() { printf '  PASS  %s\n' "$*"; PASS=$((PASS+1)); }
fail() { printf '  FAIL  %s\n' "$*"; FAIL=$((FAIL+1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/boot/overlays"
cp "$REAL_BOOT/config.txt" "$T/boot/config.txt"
cp "$REAL_BOOT"/bcm27*.dtb "$T/boot/" 2>/dev/null
# simulate a system that still has a vendor overlay + a stray manual line
printf '\ndtoverlay=waveshare35a:rotate=90\ndtoverlay=lcd35-touchfix,speed=8000000\n' >> "$T/boot/config.txt"
cp "$T/boot/config.txt" "$T/original.txt"
export LCD35_BOOT_DIR="$T/boot"
CFG="$T/boot/config.txt"

echo "== install"
bash "$SCRIPT_DIR/install.sh" > "$T/install.log" 2>&1; rc=$?
check "install exits 0"                       '[ $rc -eq 0 ] || { cat "$T/install.log"; false; }'
check "overlay validated by dtmerge"          'grep -q "Overlay validated against" "$T/install.log"'
check "dtbo installed"                        '[ -s "$T/boot/overlays/lcd35-touchfix.dtbo" ]'
check "backup created"                        'ls "$T/boot"/config.txt.bak-lcd35-touchfix-* >/dev/null 2>&1'
check "managed block present once"            '[ "$(grep -c "^# >>> lcd35-touchfix >>>" "$CFG")" -eq 1 ]'
check "exactly one active lcd35 line"         '[ "$(grep -cE "^dtoverlay=lcd35-touchfix" "$CFG")" -eq 1 ]'
check "vendor overlay disabled (restorable)"  'grep -q "^#lcd35-touchfix-disabled: dtoverlay=waveshare35a:rotate=90" "$CFG"'
check "stray own line replaced (not restorable)" 'grep -q "^#lcd35-touchfix-replaced: dtoverlay=lcd35-touchfix,speed=8000000" "$CFG"'
check "no active conflicting overlay"         '! grep -qE "^dtoverlay=(piscreen|waveshare35|tft35a|mhs35)" "$CFG"'

echo "== re-install with params (idempotent)"
bash "$SCRIPT_DIR/install.sh" --params "debounce_tol=20,settle=200" > "$T/install2.log" 2>&1; rc=$?
check "re-install exits 0"                    '[ $rc -eq 0 ] || { cat "$T/install2.log"; false; }'
check "still one managed block"               '[ "$(grep -c "^# >>> lcd35-touchfix >>>" "$CFG")" -eq 1 ]'
check "params written"                        'grep -qx "dtoverlay=lcd35-touchfix,debounce_tol=20,settle=200" "$CFG"'
check "bad params rejected"                   '! bash "$SCRIPT_DIR/install.sh" --params "x;reboot" >/dev/null 2>&1'

echo "== uninstall"
bash "$SCRIPT_DIR/uninstall.sh" > "$T/uninstall.log" 2>&1; rc=$?
check "uninstall exits 0"                     '[ $rc -eq 0 ] || { cat "$T/uninstall.log"; false; }'
check "managed block removed"                 '! grep -q "lcd35-touchfix >>>" "$CFG"'
check "no active lcd35 line"                  '! grep -qE "^[[:space:]]*dtoverlay=lcd35-touchfix" "$CFG"'
check "vendor overlay restored"               'grep -qx "dtoverlay=waveshare35a:rotate=90" "$CFG"'
check "dtbo removed"                          '[ ! -e "$T/boot/overlays/lcd35-touchfix.dtbo" ]'

echo "== calibrate.py"
python3 "$SCRIPT_DIR/calibrate.py" --selftest > "$T/cal.log" 2>&1
check "calibration maths selftest"            'grep -q "SELFTEST PASSED" "$T/cal.log" || { cat "$T/cal.log"; false; }'
python3 - "$SCRIPT_DIR" "$T" <<'PY' > "$T/xml.log" 2>&1
import sys, importlib.util, xml.etree.ElementTree as ET
spec = importlib.util.spec_from_file_location("cal", sys.argv[1] + "/calibrate.py")
cal = importlib.util.module_from_spec(spec); spec.loader.exec_module(cal)
rc = sys.argv[2] + "/rc.xml"
open(rc, "w").write('<?xml version="1.0"?>\n<openbox_config xmlns="http://openbox.org/3.4/rc">\n'
                    '\t<keyboard><default/></keyboard>\n</openbox_config>\n')
cal.write_rc_xml(rc, "ADS7846 Touchscreen", "SPI-1", [1, 0, 0, 0, -1, 1])
cal.write_rc_xml(rc, "ADS7846 Touchscreen", "SPI-1", [1.2, 0, -0.1, 0, -1.27, 1.12])  # update in place
ns = {"o": "http://openbox.org/3.4/rc"}
r = ET.parse(rc).getroot()
assert r.tag == "{http://openbox.org/3.4/rc}openbox_config", r.tag
assert len(r.findall("o:touch", ns)) == 1
assert r.find("o:touch", ns).get("mapToOutput") == "SPI-1"
assert len(r.findall("o:libinput/o:device", ns)) == 1
assert r.find("o:libinput/o:device/o:calibrationMatrix", ns).text == "1.2000 0.0000 -0.1000 0.0000 -1.2700 1.1200"
assert r.find("o:keyboard", ns) is not None, "existing settings lost"
assert "ns0:" not in open(rc).read(), "namespace prefix leaked"
print("XML OK")
PY
check "rc.xml written/updated correctly"      'grep -q "XML OK" "$T/xml.log" || { cat "$T/xml.log"; false; }'
check "calibrate default margin is 0.03"      'grep -q "\"--margin\", type=float, default=0.03" "$SCRIPT_DIR/calibrate.py"'

echo "== fix-refresh.sh (kanshi config only, nothing applied live)"
export KANSHI_CONFIG="$T/kanshi/config"
mkdir -p "$T/kanshi"
printf 'profile docked {\n\toutput HDMI-A-1 enable\n}\n' > "$KANSHI_CONFIG"
bash "$SCRIPT_DIR/fix-refresh.sh" --no-apply > "$T/kr.log" 2>&1; rc=$?
check "fix-refresh exits 0"                   '[ $rc -eq 0 ] || { cat "$T/kr.log"; false; }'
check "existing kanshi profile kept"          'grep -q "profile docked" "$KANSHI_CONFIG"'
check "60 Hz custom mode written"             'grep -q "mode --custom 480x320@60Hz" "$KANSHI_CONFIG"'
bash "$SCRIPT_DIR/fix-refresh.sh" --no-apply --rate 30 > /dev/null 2>&1
check "re-run replaces block (idempotent)"    '[ "$(grep -c "lcd35-touchfix refresh >>>" "$KANSHI_CONFIG")" -eq 1 ] && grep -q "480x320@30Hz" "$KANSHI_CONFIG" && ! grep -q "480x320@60Hz" "$KANSHI_CONFIG"'
check "bad rate rejected"                     '! bash "$SCRIPT_DIR/fix-refresh.sh" --no-apply --rate abc >/dev/null 2>&1'
bash "$SCRIPT_DIR/fix-refresh.sh" --remove > /dev/null 2>&1
check "remove leaves only user profile"       '! grep -q "lcd35-touchfix" "$KANSHI_CONFIG" && grep -q "profile docked" "$KANSHI_CONFIG"'
unset KANSHI_CONFIG

echo "== overlay defaults"
OV="$SCRIPT_DIR/../overlay/lcd35-touchfix.dts"
check "touch defaults are the tuned values"   'grep -q "spi-max-frequency = <200000>" "$OV" && grep -q "x-plate-ohms = /bits/ 16 <60>" "$OV" && grep -q "pressure-max = /bits/ 16 <400>" "$OV" && grep -q "debounce-tol = /bits/ 16 <40>" "$OV" && grep -q "debounce-rep = /bits/ 16 <2>" "$OV"'
check "settle property spelt -usec"           'grep -q "ti,settle-delay-usec = " "$OV" && ! grep -q "ti,settle-delay-usecs" "$OV"'

echo
echo "Result: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
