#!/usr/bin/env bash
#
# uninstall.sh — Revert everything install.sh did.
#
# Removes the compatibility symlinks, the tmpfiles config, the patched driver,
# and the LD_PRELOAD line from the emBridge unit.
#
# Usage:  sudo ./uninstall.sh
#
set -euo pipefail

INNAIT_DIR="${INNAIT_DIR:-/opt/Precision_Biometric/InnaITDSC}"
PATCHED="${PATCHED:-$INNAIT_DIR/libraries/libInnaITPKCS11Driver.patched.so}"
EMBRIDGE_DIR="${EMBRIDGE_DIR:-/opt/eMudhra/emBridge}"
EMBRIDGE_UNIT_SRC="$EMBRIDGE_DIR/emBridge.service"
EMBRIDGE_UNIT_DST="/etc/systemd/system/emBridge.service"
TMPFILES_CONF="/etc/tmpfiles.d/innaitdsc-embridge.conf"
ETOKEN_LINK="/usr/lib/libeTPkcs11.so"

step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }

if [[ $EUID -ne 0 ]]; then
  echo "Run as root: sudo $0"; exit 1
fi

step "Removing symlinks"
for l in "$ETOKEN_LINK" /usr/lib/libdl.so /usr/lib/libpthread.so /usr/lib/librt.so; do
  if [[ -L "$l" ]]; then rm -f "$l" && echo "  removed $l"; fi
done

step "Removing tmpfiles config"
rm -f "$TMPFILES_CONF" && echo "  removed $TMPFILES_CONF" || true

step "Removing patched driver"
if [[ -e "$PATCHED" ]]; then
  LIBDIR="$(dirname "$PATCHED")"
  chmod u+w "$LIBDIR" 2>/dev/null || true
  rm -f "$PATCHED" && echo "  removed $PATCHED"
  chmod a-w "$LIBDIR" 2>/dev/null || true
fi

step "Removing LD_PRELOAD from emBridge unit"
if [[ -f "$EMBRIDGE_UNIT_SRC" ]] && grep -q 'LD_PRELOAD' "$EMBRIDGE_UNIT_SRC"; then
  sed -i '\#Environment=LD_PRELOAD=/usr/lib/libcurl.so.4#d' "$EMBRIDGE_UNIT_SRC"
  cp -f "$EMBRIDGE_UNIT_SRC" "$EMBRIDGE_UNIT_DST" 2>/dev/null || true
  systemctl daemon-reload 2>/dev/null || true
  echo "  removed LD_PRELOAD line"
fi

step "Done. Note: the glibc-split symlinks (libdl/libpthread/librt) were removed."
echo "If other software on your system relied on them, recreate as needed."
