#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# fix-refresh.sh - give the SPI LCD output a normal refresh rate.
#
#   bash scripts/fix-refresh.sh              # apply now + make permanent (kanshi)
#   bash scripts/fix-refresh.sh --rate 30    # other rate (Hz)
#   bash scripts/fix-refresh.sh --no-apply   # only write the kanshi config
#   bash scripts/fix-refresh.sh --remove     # remove our kanshi profiles
#
# Run as the desktop user (NOT sudo), after install.sh + reboot.
#
# Why: the kernel's ili9486 (tiny DRM / MIPI-DBI) driver gives its only
# display mode a placeholder 1 kHz pixel clock, which works out to a
# refresh rate of 0.007 Hz. labwc/wlroots pace frame callbacks by that
# rate, so apps and the panel only redraw every ~2.5 minutes: taps seem
# to do nothing, menus appear minutes later, the clock lags.
# The driver only checks the resolution of a mode, so a custom
# 480x320@60Hz mode is accepted and everything redraws immediately.
# (The panel itself still updates as fast as SPI allows, ~6-7 full
# frames/s at 16 MHz; asking for 60 Hz just removes the throttling.)
#
# Persistence: Raspberry Pi OS starts kanshi with the desktop; this
# script adds a kanshi profile for the SPI output to
# ~/.config/kanshi/config (override with KANSHI_CONFIG=...).

set -euo pipefail

RATE=60
APPLY=1
REMOVE=0
OUTPUT=""
while [ $# -gt 0 ]; do
	case "$1" in
		--rate) shift; RATE="${1:-}" ;;
		--output) shift; OUTPUT="${1:-}" ;;
		--no-apply) APPLY=0 ;;
		--remove) REMOVE=1 ;;
		-h|--help) sed -n '3,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) echo "Unknown option: $1" >&2; exit 1 ;;
	esac
	shift
done
echo "$RATE" | grep -qE '^[0-9]+$' && [ "$RATE" -ge 1 ] && [ "$RATE" -le 120 ] \
	|| { echo "--rate must be 1..120" >&2; exit 1; }

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARNING:\033[0m %s\n' "$*" >&2; }

[ "$(id -u)" -ne 0 ] || { echo "Run as the desktop user, not root." >&2; exit 1; }

CFG="${KANSHI_CONFIG:-$HOME/.config/kanshi/config}"
BEGIN="# >>> lcd35-touchfix refresh >>>"
END="# <<< lcd35-touchfix refresh <<<"

# --- find the Wayland session + SPI output (only needed to apply live)
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [ -z "${WAYLAND_DISPLAY:-}" ]; then
	WAYLAND_DISPLAY=$(ls "$XDG_RUNTIME_DIR" 2>/dev/null | grep -E '^wayland-[0-9]+$' | head -1 || true)
	export WAYLAND_DISPLAY
fi
HAVE_SESSION=0
if command -v wlr-randr >/dev/null 2>&1 && [ -n "$WAYLAND_DISPLAY" ] && wlr-randr >/dev/null 2>&1; then
	HAVE_SESSION=1
	[ -n "$OUTPUT" ] || OUTPUT=$(wlr-randr | awk '/^SPI-/{print $1; exit}')
fi
OUTPUT="${OUTPUT:-SPI-1}"

# --- kanshi config: strip our old block, optionally add a new one
mkdir -p "$(dirname "$CFG")"
touch "$CFG"
TMP="$(mktemp)"; trap 'rm -f "$TMP"' EXIT
awk -v b="$BEGIN" -v e="$END" '$0==b{s=1;next} $0==e{s=0;next} !s{print}' "$CFG" > "$TMP"

if [ "$REMOVE" -eq 1 ]; then
	cat "$TMP" > "$CFG"
	info "Removed lcd35-touchfix profiles from $CFG"
	[ "$HAVE_SESSION" -eq 1 ] && pkill -HUP -x kanshi 2>/dev/null || true
	info "Takes full effect after the next login/reboot."
	exit 0
fi

if grep -qE "^[[:space:]]*output[[:space:]]+\"?${OUTPUT}\"?" "$TMP"; then
	warn "$CFG already configures $OUTPUT outside our block - check it does not set the 0.007 Hz mode."
fi

[ -s "$TMP" ] && cp "$CFG" "$CFG.bak-lcd35-$(date +%Y%m%d-%H%M%S)"
{
	cat "$TMP"
	[ -s "$TMP" ] && echo
	cat <<EOF
$BEGIN
# The ${OUTPUT} LCD reports a placeholder 0.007 Hz refresh rate; give it a
# normal one so the desktop redraws immediately (same 480x320 size).
profile lcd35-only {
	output ${OUTPUT} mode --custom 480x320@${RATE}Hz
}
profile lcd35-plus-other {
	output ${OUTPUT} mode --custom 480x320@${RATE}Hz
	output * enable
}
$END
EOF
} > "$CFG"
info "Wrote kanshi profiles to $CFG"

if [ "$APPLY" -eq 1 ]; then
	if [ "$HAVE_SESSION" -eq 1 ]; then
		wlr-randr --output "$OUTPUT" --custom-mode "480x320@${RATE}Hz"
		pkill -HUP -x kanshi 2>/dev/null || warn "kanshi is not running - the setting applies from the next login."
		sleep 1
		info "Now: $(wlr-randr | awk -v o="$OUTPUT" '$1==o{f=1;next} /^[^ ]/{f=0} f&&/current/{$1=$1;print}')"
	else
		warn "No Wayland session found (run this from the desktop user's session or via SSH as that user); the setting applies from the next login."
	fi
fi
