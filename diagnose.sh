#!/usr/bin/env bash
#
# diagnose.sh — Walk the whole chain (USB -> driver -> emBridge -> portal)
#               and tell you exactly which layer is broken.
#
# Usage:  ./diagnose.sh         (some checks use sudo and will prompt)
#
set -uo pipefail

INNAIT_DIR="${INNAIT_DIR:-/opt/Precision_Biometric/InnaITDSC}"
DRIVER="${DRIVER:-$INNAIT_DIR/libraries/libInnaITPKCS11Driver.so}"
PATCHED="$INNAIT_DIR/libraries/libInnaITPKCS11Driver.patched.so"
ETOKEN_LINK="/usr/lib/libeTPkcs11.so"
USB_VENDOR="338c"

ok()   { printf '  \033[32m[ OK ]\033[0m %s\n' "$*"; }
bad()  { printf '  \033[31m[FAIL]\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m[WARN]\033[0m %s\n' "$*"; }
hdr()  { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }

hdr "1. USB token present"
if lsusb 2>/dev/null | grep -qi "$USB_VENDOR"; then
  ok "USB device $USB_VENDOR detected: $(lsusb | grep -i $USB_VENDOR)"
else
  bad "No USB device with vendor $USB_VENDOR. Plug in the token."
fi

hdr "2. Vendor driver file"
[[ -e "$DRIVER" ]] && ok "Driver present: $DRIVER" || bad "Driver missing: $DRIVER (run InnaITDSCSetup.sh)"
[[ -e "$PATCHED" ]] && ok "Patched driver present: $PATCHED" || warn "Patched driver missing (run install.sh)"

hdr "3. glibc-split compat symlinks"
for l in libdl.so libpthread.so librt.so; do
  if [[ -e /usr/lib/$l ]]; then ok "/usr/lib/$l -> $(readlink -f /usr/lib/$l)"; else bad "/usr/lib/$l missing (run install.sh)"; fi
done

hdr "4. libcurl available + declared by driver"
[[ -e /usr/lib/libcurl.so.4 ]] && ok "libcurl.so.4 present" || bad "libcurl.so.4 missing (pacman -S curl)"
if [[ -e "$PATCHED" ]]; then
  if objdump -p "$PATCHED" 2>/dev/null | grep -q libcurl.so.4; then ok "Patched driver declares libcurl"; else bad "Patched driver does NOT declare libcurl"; fi
fi

hdr "5. emBridge 'eToken' masquerade symlink"
if [[ -L "$ETOKEN_LINK" ]]; then ok "$ETOKEN_LINK -> $(readlink "$ETOKEN_LINK")"; else bad "$ETOKEN_LINK missing (run install.sh)"; fi

hdr "6. Driver loads under RTLD_NOW (how emBridge loads it)"
TMPC=$(mktemp --suffix=.c); TMPB=$(mktemp)
cat > "$TMPC" <<'C'
#include <dlfcn.h>
#include <stdio.h>
int main(int c,char**v){void*h=dlopen(v[1],RTLD_NOW|RTLD_LOCAL);
if(!h){printf("FAIL %s\n",dlerror());return 1;}
printf("OK GetFunctionList=%p\n",dlsym(h,"C_GetFunctionList"));return 0;}
C
if cc "$TMPC" -ldl -o "$TMPB" 2>/dev/null; then
  RES=$(sudo "$TMPB" "${ETOKEN_LINK}" 2>&1 || true)
  if echo "$RES" | grep -q '^OK'; then ok "dlopen(RTLD_NOW) succeeds: $RES"; else bad "dlopen(RTLD_NOW) failed: $RES"; fi
else
  warn "Could not compile dlopen test (no C compiler); skipping."
fi
rm -f "$TMPC" "$TMPB"

hdr "7. PKCS#11 enumerates the certificate"
if command -v pkcs11-tool >/dev/null 2>&1; then
  if sudo pkcs11-tool --module "$ETOKEN_LINK" --list-objects --type cert 2>/dev/null | grep -q 'Certificate Object'; then
    ok "Certificate object visible through the emBridge path"
    sudo pkcs11-tool --module "$ETOKEN_LINK" --list-objects --type cert 2>/dev/null | grep -E 'subject|CN=' | sed 's/^/        /'
  else
    warn "No certificate object without --login via $ETOKEN_LINK (expected on some tokens -- the cert may only be a post-login object; this alone is NOT proof of a problem. Don't trust --login with pkcs11-tool on FIDO2-combo tokens either -- see docs/TROUBLESHOOTING.md. Use the vendor GUI to verify PIN/cert health.)"
  fi
else
  warn "pkcs11-tool not installed (pacman -S opensc)"
fi

hdr "8. emBridge service responding"
V=$(curl -sk --max-time 6 https://127.0.0.1:26769/DSC/Version 2>/dev/null || true)
if echo "$V" | grep -q '"status":1'; then ok "emBridge up: $V"; else bad "emBridge not responding on 127.0.0.1:26769 -- if you stopped it manually while debugging, it stays stopped: sudo systemctl start emBridge"; fi

hdr "9. Recent emBridge functional log"
FLOG="/opt/eMudhra/emBridge/$(date +%d%m%Y).log"
if sudo test -f "$FLOG"; then
  echo "  (last token/cert/sign events from $FLOG)"
  sudo grep -aiE "Driver Found|slots found|error|PKCSSign ->|Reponse status" "$FLOG" 2>/dev/null | tail -10 | sed 's/^/    /'
else
  warn "Functional log $FLOG not found yet (no requests since last start)."
fi

echo
echo "Interpretation:"
echo "  - Steps 1-5 FAIL  -> run sudo ./install.sh"
echo "  - Step 6 FAIL     -> driver load problem (libcurl/libdl). Re-run install.sh."
echo "  - Step 7 WARN     -> not conclusive on its own (no login attempted here)."
echo "                       If the portal says 'No certificate is mapped with the"
echo "                       token', check the functional log for 'Total Certificates"
echo "                       are 0' and verify against the vendor GUI -- see"
echo "                       docs/TROUBLESHOOTING.md."
echo "  - Step 8 FAIL     -> start emBridge (desktop launcher / systemctl start emBridge)."
echo "  - All OK but portal empty -> hard-refresh the browser / use a fresh tab, or"
echo "                       emBridge may have been stopped after your last debug session."
