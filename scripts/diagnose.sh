#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# diagnose.sh - report the state of the 3.5" LCD + touch setup.
# Safe to run as a normal user; nothing is changed.
#
#   bash scripts/diagnose.sh
#   bash scripts/diagnose.sh --watch-touch 10   # also print raw touches for 10 s
#
# Paste the output into an issue when asking for help.

WATCH=0
[ "${1:-}" = "--watch-touch" ] && WATCH="${2:-10}"

ok()   { printf '  [ OK ] %s\n' "$*"; }
bad()  { printf '  [FAIL] %s\n' "$*"; }
note() { printf '  [ -- ] %s\n' "$*"; }
hdr()  { printf '\n== %s ==\n' "$*"; }

BOOT=/boot/firmware; [ -d "$BOOT/overlays" ] || BOOT=/boot
CFG="$BOOT/config.txt"

hdr "System"
note "Model : $(tr -d '\0' < /proc/device-tree/model 2>/dev/null)"
note "OS    : $(. /etc/os-release 2>/dev/null; echo "$PRETTY_NAME")"
note "Kernel: $(uname -r)"
note "Session: ${XDG_SESSION_TYPE:-unknown (normal over SSH)}"
if command -v labwc >/dev/null; then note "labwc : $(labwc --version 2>/dev/null | head -1)"; fi

hdr "config.txt ($CFG)"
grep -nE '^[[:space:]]*(dtoverlay|dtparam=spi|display_auto_detect|\[)' "$CFG" | sed 's/^/  /'
if grep -qE '^[[:space:]]*dtoverlay=lcd35-touchfix' "$CFG"; then ok "lcd35-touchfix overlay enabled"; else bad "dtoverlay=lcd35-touchfix not found"; fi
if grep -qE '^[[:space:]]*dtoverlay=vc4-kms-v3d' "$CFG"; then ok "KMS (vc4-kms-v3d) enabled"; else bad "vc4-kms-v3d not enabled - desktop will not use DRM"; fi
OTHERS=$(grep -nE '^[[:space:]]*dtoverlay=(piscreen|waveshare35|tft35a|mhs35|mis35|ads7846)' "$CFG")
if [ -n "$OTHERS" ]; then bad "conflicting LCD overlays still active:"; echo "$OTHERS" | sed 's/^/         /'; else ok "no conflicting LCD overlays"; fi
if [ -f "$BOOT/overlays/lcd35-touchfix.dtbo" ]; then ok "overlay file present ($BOOT/overlays/lcd35-touchfix.dtbo)"; else bad "overlay file missing in $BOOT/overlays"; fi

hdr "Display (DRM)"
FOUND_LCD=0
for c in /sys/class/drm/card[0-9]; do
	drv=$(basename "$(readlink -f "$c/device/driver")" 2>/dev/null)
	note "$(basename "$c"): $drv"
	[ "$drv" = "ili9486" ] && FOUND_LCD=1
done
if [ $FOUND_LCD -eq 1 ]; then ok "ili9486 DRM driver bound"; else bad "ili9486 DRM driver not bound"; fi
for d in /sys/class/drm/card*-SPI-*; do
	[ -e "$d" ] || continue
	st=$(cat "$d/status"); en=$(cat "$d/enabled")
	if [ "$st" = connected ] && [ "$en" = enabled ]; then ok "$(basename "$d"): $st, $en"; else bad "$(basename "$d"): $st, $en"; fi
done
for d in /sys/class/drm/card*-HDMI-*; do
	[ -e "$d" ] && note "$(basename "$d"): $(cat "$d/status")"
done

hdr "SPI devices"
for s in /sys/bus/spi/devices/spi0.*; do
	[ -e "$s" ] || continue
	note "$(basename "$s"): driver=$(basename "$(readlink -f "$s/driver")" 2>/dev/null) of_node=$(basename "$(readlink -f "$s/of_node")" 2>/dev/null)"
done

hdr "Touch controller (live device tree)"
TS=$(dirname "$(grep -l 'ti,ads7846' /proc/device-tree/soc/spi@*/*/compatible 2>/dev/null | head -1)" 2>/dev/null)
if [ -n "$TS" ] && [ -d "$TS" ]; then
	ok "touch node: $TS"
	for p in spi-max-frequency ti,x-plate-ohms ti,pressure-max ti,settle-delay-usec \
	         ti,penirq-recheck-delay-usecs ti,debounce-max ti,debounce-tol ti,debounce-rep; do
		if [ -e "$TS/$p" ]; then
			v=$(od -An -tx1 "$TS/$p" | tr -d ' \n')
			printf '         %-31s %d\n' "$p" "$((16#$v))"
		else
			printf '         %-31s (not set)\n' "$p"
		fi
	done
	[ -e "$TS/touchscreen-swapped-x-y" ] && printf '         %-31s yes\n' "touchscreen-swapped-x-y"
	[ -e "$TS/ti,settle-delay-usecs" ] && bad "found 'ti,settle-delay-usecs' (with s) - the driver ignores it; use 'ti,settle-delay-usec'"
else
	bad "no ti,ads7846 node in the live device tree"
fi

EV=$(awk '/^N: Name="ADS7846 Touchscreen"/{f=1} f&&/^H: Handlers/{match($0,/event[0-9]+/); print substr($0,RSTART,RLENGTH); exit}' /proc/bus/input/devices)
if [ -n "$EV" ]; then ok "input device: /dev/input/$EV"; else bad "ADS7846 Touchscreen input device not found"; fi
IRQ=$(awk '/ads7846/{s=0; for(i=2;i<=NF;i++) if($i ~ /^[0-9]+$/) s+=$i; else break; print s}' /proc/interrupts)
[ -n "$IRQ" ] && note "touch interrupts since boot: $IRQ (increases while the screen is pressed)"
if id -nG | grep -qw input; then ok "user $(id -un) is in the 'input' group"; else bad "user $(id -un) not in 'input' group (calibrate.py needs it)"; fi

hdr "Kernel messages"
if journalctl -k -b --no-pager >/dev/null 2>&1; then
	journalctl -k -b --no-pager | grep -iE 'ili9486|ads7846|mipi.dbi|spi0' | tail -10 | sed 's/^/  /'
else
	dmesg 2>/dev/null | grep -iE 'ili9486|ads7846' | tail -10 | sed 's/^/  /' || note "no permission to read kernel log (try with sudo)"
fi

hdr "Desktop (labwc)"
RC="$HOME/.config/labwc/rc.xml"
if [ -f "$RC" ]; then
	grep -E 'touch |calibrationMatrix|device category' "$RC" | sed 's/^[[:space:]]*/  /'
	grep -q 'calibrationMatrix' "$RC" && ok "calibration matrix configured" || bad "no calibrationMatrix in $RC - run scripts/calibrate.py"
else
	bad "$RC not found - run scripts/calibrate.py"
fi
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [ -z "${WAYLAND_DISPLAY:-}" ]; then
	WAYLAND_DISPLAY=$(ls "$XDG_RUNTIME_DIR" 2>/dev/null | grep -E '^wayland-[0-9]+$' | head -1)
	export WAYLAND_DISPLAY
fi
if command -v wlr-randr >/dev/null && [ -n "$WAYLAND_DISPLAY" ]; then
	wlr-randr 2>/dev/null | grep -E '^[^ ]|current' | sed 's/^/  /'
	HZ=$(wlr-randr 2>/dev/null | awk '/^SPI-/{f=1;next} /^[^ ]/{f=0} f&&/current/{for(i=1;i<=NF;i++) if($i=="Hz") print $(i-1)}' | head -1)
	if [ -n "$HZ" ]; then
		if awk -v h="$HZ" 'BEGIN{exit !(h >= 1)}'; then
			ok "LCD refresh rate ${HZ} Hz"
		else
			bad "LCD refresh rate ${HZ} Hz - desktop redraws only every few minutes; run scripts/fix-refresh.sh"
		fi
	fi
else
	note "wlr-randr not available or no Wayland session found"
fi
KCFG="${KANSHI_CONFIG:-$HOME/.config/kanshi/config}"
if grep -q 'lcd35-touchfix refresh' "$KCFG" 2>/dev/null; then
	ok "refresh-rate fix saved in $KCFG"
else
	bad "refresh-rate fix not saved in $KCFG - run scripts/fix-refresh.sh"
fi
pgrep -x kanshi >/dev/null && ok "kanshi running" || note "kanshi not running (needed to apply the saved refresh rate at login)"

if [ "$WATCH" != 0 ] && [ -n "$EV" ]; then
	hdr "Raw touches for ${WATCH}s - press the screen now"
	timeout "$WATCH" python3 -u - "/dev/input/$EV" <<'PY' || true
import struct, sys
fmt = 'llHHi'; sz = struct.calcsize(fmt)
f = open(sys.argv[1], 'rb')
x = y = p = None; n = 0
while True:
    s, us, t, c, v = struct.unpack(fmt, f.read(sz))
    if t == 3 and c == 0: x = v
    elif t == 3 and c == 1: y = v
    elif t == 3 and c == 24: p = v
    elif t == 1 and c == 330: print('  touch', 'DOWN' if v else 'UP', flush=True)
    elif t == 0 and x is not None:
        n += 1
        if n % 5 == 0: print(f'  x={x:4d} y={y:4d} pressure={p}', flush=True)
PY
fi
echo
