#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# install.sh - install the lcd35-touchfix overlay on Raspberry Pi OS.
#
#   sudo bash scripts/install.sh                 # install with defaults
#   sudo bash scripts/install.sh --params "debounce_tol=20,settle=200"
#   bash scripts/install.sh --dry-run            # show what would change
#
# What it does:
#   1. Checks this is a Raspberry Pi running a KMS (vc4-kms-v3d) system.
#   2. Installs device-tree-compiler if needed and compiles the overlay.
#   3. Validates the overlay against the running device tree (dtmerge).
#   4. Backs up config.txt, comments out other 3.5" LCD overlays
#      (piscreen, waveshare35a, tft35a, mhs35, ...), and adds a marked
#      block that enables SPI and this overlay.
#   5. Copies lcd35-touchfix.dtbo into the overlays directory.
# A reboot is needed afterwards. Then run scripts/calibrate.py.

set -euo pipefail

OVERLAY_NAME="lcd35-touchfix"
BEGIN_MARK="# >>> ${OVERLAY_NAME} >>>"
END_MARK="# <<< ${OVERLAY_NAME} <<<"
DISABLED_PREFIX="#${OVERLAY_NAME}-disabled: "
REPLACED_PREFIX="#${OVERLAY_NAME}-replaced: "
# Other overlays that drive the same panel/touch and must not be loaded twice.
# These are commented out with DISABLED_PREFIX and restored by uninstall.sh.
CONFLICT_RE='^[[:space:]]*dtoverlay=(piscreen|piscreen2r|waveshare35[a-z0-9-]*|tft35a|mhs35[a-z0-9-]*|mis35|pitft35-resistive|ads7846)([,:].*)?[[:space:]]*$'
# Our own overlay added by hand outside the managed block: commented out with
# REPLACED_PREFIX (never restored - the managed block replaces it).
SELF_RE='^[[:space:]]*dtoverlay=lcd35-touchfix([,:].*)?[[:space:]]*$'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
DTS="$REPO_DIR/overlay/${OVERLAY_NAME}.dts"

DRY_RUN=0
PARAMS=""

usage() {
	sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'
	exit "${1:-0}"
}

while [ $# -gt 0 ]; do
	case "$1" in
		--dry-run) DRY_RUN=1 ;;
		--params) shift; PARAMS="${1:-}" ;;
		--params=*) PARAMS="${1#--params=}" ;;
		-h|--help) usage 0 ;;
		*) echo "Unknown option: $1" >&2; usage 1 ;;
	esac
	shift
done

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARNING:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- checks
[ -f "$DTS" ] || die "Overlay source not found: $DTS"

if ! tr -d '\0' < /proc/device-tree/model 2>/dev/null | grep -q "Raspberry Pi"; then
	die "This does not look like a Raspberry Pi (no 'Raspberry Pi' in /proc/device-tree/model)."
fi
MODEL="$(tr -d '\0' < /proc/device-tree/model)"
info "Board: $MODEL"

if [ -n "${LCD35_BOOT_DIR:-}" ]; then
	BOOT="$LCD35_BOOT_DIR"          # override, e.g. for testing on a copy
elif [ -d /boot/firmware/overlays ]; then
	BOOT=/boot/firmware
elif [ -d /boot/overlays ]; then
	BOOT=/boot
else
	die "Cannot find the boot partition overlays directory (/boot/firmware/overlays or /boot/overlays)."
fi
CFG="$BOOT/config.txt"
OVL_DIR="$BOOT/overlays"
[ -f "$CFG" ] || die "$CFG not found."
[ -d "$OVL_DIR" ] || die "$OVL_DIR not found."
info "Boot partition: $BOOT"

if [ "$DRY_RUN" -eq 0 ] && { [ ! -w "$CFG" ] || [ ! -w "$OVL_DIR" ]; }; then
	die "No write access to $BOOT - run with sudo (or use --dry-run to preview)."
fi

if ! grep -qE '^[[:space:]]*dtoverlay=vc4-kms-v3d' "$CFG"; then
	warn "dtoverlay=vc4-kms-v3d not found in $CFG. This overlay is meant for KMS systems (Bookworm/Trixie default)."
fi

if [ -n "$PARAMS" ]; then
	# allow "a=1,b=2" or "a=1 b=2"
	PARAMS="$(echo "$PARAMS" | tr ' ' ',' | sed 's/,,*/,/g; s/^,//; s/,$//')"
	echo "$PARAMS" | grep -qE '^[a-z_]+=[0-9]+(,[a-z_]+=[0-9]+)*$' \
		|| die "--params must look like name=number[,name=number...] (got: $PARAMS)"
	info "Overlay parameters: $PARAMS"
fi

# ----------------------------------------------------------- compile
if ! command -v dtc >/dev/null 2>&1; then
	if [ "$DRY_RUN" -eq 1 ]; then
		warn "dtc not installed; would run: apt-get install -y device-tree-compiler"
		warn "Skipping compile/validation in dry-run."
		DTC_OK=0
	else
		info "Installing device-tree-compiler"
		apt-get install -y device-tree-compiler
		DTC_OK=1
	fi
else
	DTC_OK=1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if [ "$DTC_OK" -eq 1 ]; then
	info "Compiling $OVERLAY_NAME.dts"
	dtc -@ -q -I dts -O dtb -o "$TMP/${OVERLAY_NAME}.dtbo" "$DTS" \
		|| die "dtc failed to compile the overlay."

	# Validate: merge onto this board's pristine base DTB from the boot
	# partition (the same file the firmware starts from), after spi=on,
	# exactly as the firmware will do at boot.
	BASE_DTB=""
	BOARD_COMPAT="$(tr '\0' '\n' < /proc/device-tree/compatible | head -1)"
	if command -v fdtget >/dev/null 2>&1; then
		for f in "$BOOT"/bcm27*.dtb; do
			[ -f "$f" ] || continue
			if fdtget -t s "$f" / compatible 2>/dev/null | tr ' ' '\n' | grep -qxF "$BOARD_COMPAT"; then
				BASE_DTB="$f"; break
			fi
		done
	fi
	if command -v dtmerge >/dev/null 2>&1 && [ -n "$BASE_DTB" ]; then
		dtmerge "$BASE_DTB" "$TMP/base-spi.dtb" - spi=on \
			|| die "dtmerge could not apply dtparam=spi=on to $BASE_DTB."
		# shellcheck disable=SC2086
		dtmerge "$TMP/base-spi.dtb" "$TMP/merged.dtb" "$TMP/${OVERLAY_NAME}.dtbo" ${PARAMS//,/ } \
			|| die "dtmerge could not apply the overlay/parameters to $BASE_DTB."
		# (decompile to a file: "dtc | grep -q" trips pipefail via SIGPIPE)
		dtc -q -I dtb -O dts -o "$TMP/merged.dts" "$TMP/merged.dtb" \
			|| die "Could not decompile the merged device tree."
		grep -q 'compatible = "ti,ads7846"' "$TMP/merged.dts" \
			&& grep -q 'compatible = "waveshare,rpi-lcd-35"' "$TMP/merged.dts" \
			|| die "Merged device tree lacks the LCD/touch nodes - overlay did not apply."
		info "Overlay validated against $(basename "$BASE_DTB") ($BOARD_COMPAT)"
	else
		warn "Skipping dtmerge validation (dtmerge/fdtget missing or no base DTB matches '$BOARD_COMPAT')."
	fi
fi

# ------------------------------------------------------ new config.txt
OVERLAY_LINE="dtoverlay=${OVERLAY_NAME}"
[ -n "$PARAMS" ] && OVERLAY_LINE="${OVERLAY_LINE},${PARAMS}"

# 1) drop any previous block of ours, 2) comment out conflicting overlays,
# 3) append a fresh block
awk -v b="$BEGIN_MARK" -v e="$END_MARK" '
	$0 == b { skip = 1; next }
	$0 == e { skip = 0; next }
	!skip { print }
' "$CFG" > "$TMP/config.stage1"

# Comment out conflicts (keeps a recognisable prefix so uninstall can restore
# them) and any stray copy of our own overlay line (not restorable).
while IFS= read -r line || [ -n "$line" ]; do
	if printf '%s\n' "$line" | grep -qE "$CONFLICT_RE"; then
		printf '%s%s\n' "$DISABLED_PREFIX" "$line"
	elif printf '%s\n' "$line" | grep -qE "$SELF_RE"; then
		printf '%s%s\n' "$REPLACED_PREFIX" "$line"
	else
		printf '%s\n' "$line"
	fi
done < "$TMP/config.stage1" > "$TMP/config.stage2"

# Remove trailing blank lines, then append our block
sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$TMP/config.stage2" > "$TMP/config.new"
cat >> "$TMP/config.new" <<EOF

${BEGIN_MARK}
# 3.5" ILI9486 SPI LCD + ADS7846 touch - added by rpi-lcd35-touchfix install.sh
[all]
dtparam=spi=on
${OVERLAY_LINE}
${END_MARK}
EOF

info "Changes to $CFG:"
diff -u "$CFG" "$TMP/config.new" | sed -n '3,$p' || true

if [ "$DRY_RUN" -eq 1 ]; then
	info "Dry run: nothing was changed."
	exit 0
fi

# ----------------------------------------------------------- apply
STAMP="$(date +%Y%m%d-%H%M%S)"
cp -p "$CFG" "$CFG.bak-${OVERLAY_NAME}-${STAMP}"
info "Backup: $CFG.bak-${OVERLAY_NAME}-${STAMP}"

install -m 0644 "$TMP/${OVERLAY_NAME}.dtbo" "$OVL_DIR/${OVERLAY_NAME}.dtbo"
info "Installed $OVL_DIR/${OVERLAY_NAME}.dtbo"

cat "$TMP/config.new" > "$CFG"
sync
info "Updated $CFG"

cat <<EOF

Done. Next steps:
  1. Reboot:              sudo reboot
  2. Fix refresh rate:    bash scripts/fix-refresh.sh      (desktop user, NOT sudo - REQUIRED,
                                                           otherwise the screen redraws only every ~2.5 min)
  3. Calibrate touch:     python3 scripts/calibrate.py     (desktop user, NOT sudo)
  4. Check everything:    bash scripts/diagnose.sh

To undo:                  sudo bash scripts/uninstall.sh
EOF
