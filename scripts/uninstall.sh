#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# uninstall.sh - remove the lcd35-touchfix overlay.
#
#   sudo bash scripts/uninstall.sh            # remove, restore previous LCD overlays
#   bash scripts/uninstall.sh --dry-run       # preview
#
# - Removes the "# >>> lcd35-touchfix >>>" block from config.txt
# - Re-enables any overlay lines install.sh commented out
#   (lines starting with "#lcd35-touchfix-disabled: ")
# - Deletes overlays/lcd35-touchfix.dtbo
# The labwc calibration in ~/.config/labwc/rc.xml is left alone (harmless);
# delete its <libinput><device category="ADS7846 Touchscreen"> block by hand
# if you no longer want it.

set -euo pipefail

OVERLAY_NAME="lcd35-touchfix"
BEGIN_MARK="# >>> ${OVERLAY_NAME} >>>"
END_MARK="# <<< ${OVERLAY_NAME} <<<"
DISABLED_PREFIX="#${OVERLAY_NAME}-disabled: "

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

if [ -n "${LCD35_BOOT_DIR:-}" ]; then
	BOOT="$LCD35_BOOT_DIR"          # override, e.g. for testing on a copy
else
	BOOT=/boot/firmware; [ -d "$BOOT/overlays" ] || BOOT=/boot
fi
CFG="$BOOT/config.txt"
[ -f "$CFG" ] || die "$CFG not found."
if [ "$DRY_RUN" -eq 0 ] && { [ ! -w "$CFG" ] || [ ! -w "$BOOT/overlays" ]; }; then
	die "No write access to $BOOT - run with sudo (or use --dry-run to preview)."
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

awk -v b="$BEGIN_MARK" -v e="$END_MARK" -v pre="$DISABLED_PREFIX" '
	$0 == b { skip = 1; next }
	$0 == e { skip = 0; next }
	skip { next }
	index($0, pre) == 1 { print substr($0, length(pre) + 1); next }
	{ print }
' "$CFG" > "$TMP/config.new"

# Also warn about a bare dtoverlay=lcd35-touchfix outside our block (manual install)
if grep -qE '^[[:space:]]*dtoverlay=lcd35-touchfix' "$TMP/config.new"; then
	info "Note: a manually added 'dtoverlay=lcd35-touchfix' line was found and will be commented out."
	sed -i -E 's/^([[:space:]]*dtoverlay=lcd35-touchfix.*)$/# \1/' "$TMP/config.new"
fi

info "Changes to $CFG:"
diff -u "$CFG" "$TMP/config.new" | sed -n '3,$p' || true

if [ "$DRY_RUN" -eq 1 ]; then
	info "Dry run: nothing was changed."
	exit 0
fi

STAMP="$(date +%Y%m%d-%H%M%S)"
cp -p "$CFG" "$CFG.bak-${OVERLAY_NAME}-uninstall-${STAMP}"
cat "$TMP/config.new" > "$CFG"
rm -f "$BOOT/overlays/${OVERLAY_NAME}.dtbo"
sync
info "Removed. Backup: $CFG.bak-${OVERLAY_NAME}-uninstall-${STAMP}"
info "Reboot to apply:  sudo reboot"
