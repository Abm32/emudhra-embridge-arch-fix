#!/usr/bin/env bash
#
# install.sh — Make eMudhra emBridge work with a Precision Biometric (InnaIT) DSC
#              USB token on Arch Linux (and Arch-based distros).
#
# This is idempotent: safe to run multiple times.
#
# What it does (see README.md for the full root-cause analysis):
#   1. Installs prerequisites (pcsclite, ccid, patchelf, opensc) if missing.
#   2. Patches the vendor PKCS#11 driver to declare libcurl as a dependency,
#      so it loads under emBridge's RTLD_NOW dlopen() (vendor packaging bug).
#   3. Masquerades the driver under emBridge's hardcoded "eToken" provider path
#      (/usr/lib/libeTPkcs11.so), because emBridge only searches 5 fixed names.
#   4. Creates glibc-split compatibility symlinks (libdl/libpthread/librt),
#      which Arch merged into libc but the vendor driver still dlopen()s.
#   5. Persists every symlink across reboots via systemd-tmpfiles.
#   6. Adds LD_PRELOAD=libcurl to the emBridge systemd unit as a safety net.
#
# Usage:  sudo ./install.sh
#
set -euo pipefail

# ---- Configuration (override via env if your paths differ) -------------------
INNAIT_DIR="${INNAIT_DIR:-/opt/Precision_Biometric/InnaITDSC}"
DRIVER="${DRIVER:-$INNAIT_DIR/libraries/libInnaITPKCS11Driver.so}"
PATCHED="${PATCHED:-$INNAIT_DIR/libraries/libInnaITPKCS11Driver.patched.so}"
EMBRIDGE_DIR="${EMBRIDGE_DIR:-/opt/eMudhra/emBridge}"
EMBRIDGE_UNIT_SRC="$EMBRIDGE_DIR/emBridge.service"
EMBRIDGE_UNIT_DST="/etc/systemd/system/emBridge.service"
TMPFILES_CONF="/etc/tmpfiles.d/innaitdsc-embridge.conf"

# emBridge's expected "eToken" provider path (it has a complete GetTokenName mapping).
ETOKEN_LINK="/usr/lib/libeTPkcs11.so"

c_green() { printf '\033[32m%s\033[0m\n' "$*"; }
c_yellow(){ printf '\033[33m%s\033[0m\n' "$*"; }
c_red()   { printf '\033[31m%s\033[0m\n' "$*"; }
step()    { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }

# ---- Pre-flight --------------------------------------------------------------
if [[ $EUID -ne 0 ]]; then
  c_red "This script must run as root. Try: sudo $0"
  exit 1
fi

if [[ ! -e "$DRIVER" ]]; then
  c_red "Vendor driver not found at: $DRIVER"
  c_red "Install the InnaITDSC vendor package first (InnaITDSCSetup.sh), then re-run."
  exit 1
fi

# ---- 1. Prerequisites --------------------------------------------------------
step "Installing prerequisites (pcsclite, ccid, patchelf, opensc)"
PKGS=()
command -v patchelf  >/dev/null 2>&1 || PKGS+=(patchelf)
command -v pkcs11-tool >/dev/null 2>&1 || PKGS+=(opensc)
pacman -Qq pcsclite >/dev/null 2>&1 || PKGS+=(pcsclite)
pacman -Qq ccid     >/dev/null 2>&1 || PKGS+=(ccid)
if [[ ${#PKGS[@]} -gt 0 ]]; then
  pacman -S --needed --noconfirm "${PKGS[@]}"
else
  c_green "All prerequisites already installed."
fi
systemctl enable --now pcscd.socket 2>/dev/null || true

# ---- 2. Patch the driver to declare libcurl ----------------------------------
step "Patching vendor driver to declare libcurl.so.4 as NEEDED"
LIBDIR="$(dirname "$DRIVER")"
# The vendor install marks the dir read-only (chmod a-w); make it writable briefly.
chmod u+w "$LIBDIR"
if [[ ! -e "$PATCHED" ]] || ! objdump -p "$PATCHED" 2>/dev/null | grep -q 'libcurl.so.4'; then
  cp -f "$DRIVER" "$PATCHED"
  chmod u+w "$PATCHED"
  patchelf --add-needed libcurl.so.4 "$PATCHED"
  c_green "Created patched driver: $PATCHED"
else
  c_green "Patched driver already present and correct."
fi
chmod a-w "$LIBDIR" 2>/dev/null || true

# ---- 3 + 4. Symlinks (eToken masquerade + glibc-split compat) ----------------
step "Creating compatibility symlinks"
ln -sf "$PATCHED"            "$ETOKEN_LINK"
ln -sf /usr/lib/libdl.so.2       /usr/lib/libdl.so
ln -sf /usr/lib/libpthread.so.0  /usr/lib/libpthread.so
ln -sf /usr/lib/librt.so.1       /usr/lib/librt.so
c_green "Symlinks created:"
for l in "$ETOKEN_LINK" /usr/lib/libdl.so /usr/lib/libpthread.so /usr/lib/librt.so; do
  printf '    %s -> %s\n' "$l" "$(readlink "$l")"
done

# ---- 5. Persist symlinks across reboots via tmpfiles -------------------------
step "Persisting symlinks across reboots (systemd-tmpfiles)"
cat > "$TMPFILES_CONF" <<EOF
# InnaITDSC + eMudhra emBridge compatibility symlinks (Arch Linux)
# Recreated on every boot. See https://github.com/Abm32/emudhra-embridge-arch-fix
# Masquerade the (patched) InnaIT PKCS#11 driver under emBridge's "eToken" provider path.
L+ $ETOKEN_LINK - - - - $PATCHED
# glibc-split compatibility (Arch merged these into libc; vendor driver dlopen()s unversioned names).
L+ /usr/lib/libdl.so       - - - - libdl.so.2
L+ /usr/lib/libpthread.so  - - - - libpthread.so.0
L+ /usr/lib/librt.so       - - - - librt.so.1
EOF
systemd-tmpfiles --create "$TMPFILES_CONF"
c_green "Wrote $TMPFILES_CONF"

# ---- 6. LD_PRELOAD safety net in the emBridge unit ---------------------------
step "Adding LD_PRELOAD=libcurl to emBridge service (belt-and-suspenders)"
if [[ -f "$EMBRIDGE_UNIT_SRC" ]]; then
  if ! grep -q 'LD_PRELOAD' "$EMBRIDGE_UNIT_SRC"; then
    cp -a "$EMBRIDGE_UNIT_SRC" "$EMBRIDGE_UNIT_SRC.bak.$(date +%s)"
    sed -i '/Environment=ASPNETCORE_URLS=/a Environment=LD_PRELOAD=/usr/lib/libcurl.so.4' "$EMBRIDGE_UNIT_SRC"
    c_green "Patched $EMBRIDGE_UNIT_SRC"
  else
    c_green "emBridge unit template already has LD_PRELOAD."
  fi
  cp -f "$EMBRIDGE_UNIT_SRC" "$EMBRIDGE_UNIT_DST"
  systemctl daemon-reload
else
  c_yellow "emBridge unit template not found ($EMBRIDGE_UNIT_SRC); skipping. The patched driver alone is sufficient."
fi

# ---- 7. Restart emBridge -----------------------------------------------------
step "Restarting emBridge"
if systemctl list-unit-files | grep -q '^emBridge.service'; then
  systemctl enable emBridge.service 2>/dev/null || true
  systemctl restart emBridge.service 2>/dev/null || true
  sleep 4
else
  pkill -f "$EMBRIDGE_DIR/emBridge" 2>/dev/null || true
  sleep 2
  ( cd "$EMBRIDGE_DIR" && setsid bash -c "ASPNETCORE_ENVIRONMENT=Production ASPNETCORE_URLS=https://localhost.emudhra.com:26769 exec ./emBridge >/tmp/emBridge.out 2>&1" </dev/null & )
  sleep 5
fi

# ---- 8. Verify ---------------------------------------------------------------
step "Verifying"
echo "  - Driver loads under RTLD_NOW (no LD_PRELOAD):"
if printf '%s' "$PATCHED" | grep -q .; then
  ldd "$PATCHED" 2>/dev/null | grep -qi 'libcurl' && c_green "    libcurl resolves OK" || c_yellow "    libcurl not in ldd output (check manually)"
fi

echo "  - PKCS#11 enumerates the certificate:"
if pkcs11-tool --module "$ETOKEN_LINK" --list-objects --type cert 2>/dev/null | grep -q 'Certificate Object'; then
  c_green "    Certificate object found via $ETOKEN_LINK"
else
  c_yellow "    Could not list cert (is the token plugged in?)"
fi

echo "  - emBridge /DSC/Version:"
if curl -sk --max-time 6 https://127.0.0.1:26769/DSC/Version | grep -q '"status":1'; then
  c_green "    emBridge is up and responding"
else
  c_yellow "    emBridge did not respond on 127.0.0.1:26769 (start it from its desktop launcher)"
fi

cat <<'DONE'

------------------------------------------------------------------
Done.

Now in your browser:
  1. Hard-refresh the MCA portal (Ctrl+Shift+R) or use a fresh tab.
  2. Start the DSC flow and pick the token (it shows as "eToken ...").
  3. The certificate should now appear and signing will work.

If it still shows empty, watch the functional log live:
  sudo tail -f /opt/eMudhra/emBridge/$(date +%d%m%Y).log
and look for: "Driver Found => eToken Base Cryptographic Provider"
followed by "slots found" and PKCSSign success.
------------------------------------------------------------------
DONE
