# Troubleshooting

Run `./diagnose.sh` first — it checks every layer and points you to the section
below.

## Symptom: token appears, but the certificate dropdown is empty

The classic InnaIT-on-Arch failure. Cause: emBridge never loads the driver, so
`ReadCertificates()` never runs. Run `sudo ./install.sh`, then **hard-refresh**
the browser. Confirm in the functional log:

```bash
sudo tail -f /opt/eMudhra/emBridge/$(date +%d%m%Y).log
```

You want `Driver Found => eToken …` then `slots found`.

## Symptom: the token itself disappears from the dropdown

You probably masqueraded as **Bit4id** (`/usr/lib/libbit4ipki.so`). emBridge's
`GetTokenName()` has no mapping for Bit4id and throws while building the display
name. Use the **eToken** path instead (this is what `install.sh` does):

```bash
sudo rm -f /usr/lib/libbit4ipki.so
sudo ln -sf /opt/Precision_Biometric/InnaITDSC/libraries/libInnaITPKCS11Driver.patched.so /usr/lib/libeTPkcs11.so
# restart emBridge
```

## Functional log: "Unable to load library 'libdl'"

Arch's merged glibc lacks unversioned `libdl.so`. Create the compat symlinks:

```bash
sudo ln -sf /usr/lib/libdl.so.2      /usr/lib/libdl.so
sudo ln -sf /usr/lib/libpthread.so.0 /usr/lib/libpthread.so
sudo ln -sf /usr/lib/librt.so.1      /usr/lib/librt.so
```

## dlopen test: "undefined symbol: curl_easy_perform"

The driver needs libcurl but doesn't declare it. Either run `install.sh` (which
patches the driver) or launch emBridge with `LD_PRELOAD`:

```bash
sudo pacman -S curl
# permanent option:
sudo patchelf --add-needed libcurl.so.4 \
  /opt/Precision_Biometric/InnaITDSC/libraries/libInnaITPKCS11Driver.patched.so
```

## "Unable to load library" (generic, after fixing libdl)

That's usually the libcurl issue (#3). Verify with the RTLD_NOW dlopen test in
the README. If it still fails, run `ldd` on the patched `.so` and look for any
`=> not found` line, then install the missing package.

## `pcsc_scan` / `opensc-tool --list-readers` shows nothing

**Expected.** This token is HID-class, not CCID. It is driven over `hidraw` by
the vendor PKCS#11 library, not by pcscd. Ignore pcscd entirely for this token.

## emBridge isn't responding on 26769

```bash
curl -k https://127.0.0.1:26769/DSC/Version
```

If no response, start it (desktop "emBridge → Restart Service", or):

```bash
sudo systemctl restart emBridge      # if installed as a service
# or manually:
cd /opt/eMudhra/emBridge && sudo ./emBridge
```

Check `localhost.emudhra.com` resolves to 127.0.0.1 (the portal uses that host):

```bash
getent hosts localhost.emudhra.com
```

## Everything checks out but the portal is still empty

The portal caches the certificate list per page-load. A stale tab keeps showing
the old (empty) result. Fully reload (`Ctrl+Shift+R`), use a fresh/incognito tab,
or restart the DSC flow from the beginning. Open DevTools → Network and confirm a
fresh `POST …/DSC/ListCertificate` is actually being sent when you select the
token.

## After a reboot it broke again

The symlinks are recreated on boot by `/etc/tmpfiles.d/innaitdsc-embridge.conf`.
If they're missing, re-apply:

```bash
sudo systemd-tmpfiles --create /etc/tmpfiles.d/innaitdsc-embridge.conf
```

If the whole InnaITDSC vendor package was reinstalled, the patched `.so` may be
gone — just re-run `sudo ./install.sh`.
