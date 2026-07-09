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

## Portal error: "No certificate is mapped with the token" (token shown, cert not)

This is a **different** empty-certificate symptom than the emBridge-can't-find-
the-driver case above — here emBridge *is* loading the driver and opening a
session, but `ListCertificate` still returns zero objects. Confirm from the
functional log:

```bash
sudo tail -f /opt/eMudhra/emBridge/$(date +%d%m%Y).log
```

```
ListCertificate -> Slot found
ListCertificate -> Session open
ListCertificate -> Total Certificates are 0
ListCertificate -> Certificates with keyId are 0
```

`Session open` without a login is normal — emBridge's `ListCertificate` step
never sends the PIN, it just enumerates public objects. If your token exposes
the X.509 cert as a public (pre-login) object, as most do, this returns fine.
If it comes back `0` anyway, the driver/token itself needs to be checked
independently of emBridge — go straight to the vendor GUI
(`/opt/Precision_Biometric/InnaITDSC/InnaITDSC_Run.sh`) and confirm the
certificate is visible and the PIN validates there. If the vendor GUI also
shows no certificate, this is a token-provisioning problem (talk to the DSC
provider), not something fixable in this repo.

If the vendor GUI **does** show the certificate and validates the PIN fine,
the token/driver stack is healthy — go back and re-check emBridge itself
(is it actually running? see below) and hard-refresh the portal tab.

## `pkcs11-tool --login` fails with `CKR_FUNCTION_FAILED`, same error for right and wrong PIN

Seen while debugging the above symptom by hand with `pkcs11-tool` directly
(bypassing emBridge). Two separate things can cause this, check both:

**1. Stale/inaccessible driver log path under `/var/tmp`.** The InnaIT driver
writes its own log to `/var/tmp/Precision Biometric/<caller>/<ddmmyyyy>.LOG`
(note the space in the folder name). `emBridge.service` runs with
`PrivateTmp=true`, so **emBridge's own writes to this path are invisible to
your normal shell** — they land in its private tmp namespace, not the real
`/var/tmp`. If a stale, root-owned log file from an earlier *non-systemd* run
is sitting in the real `/var/tmp/Precision Biometric/...`, your unprivileged
`pkcs11-tool` run can fail to open it for append even though `ls -la` shows it
as world-writable (mode bits can look fine while the specific open still
fails — don't trust `ls` alone, reproduce with a real `strace`). Fix:

```bash
sudo rm -f "/var/tmp/Precision Biometric/pkcs11-tool/"*.LOG
mkdir -p "/var/tmp/Precision Biometric/pkcs11-tool"
```

Then retry. Confirm the driver can now log by checking the file is owned by
your user afterwards and its content is fresh, using strace if you want the
exact syscall:

```bash
strace -f -e trace=openat,write -o /tmp/pkcs11_trace.log \
  pkcs11-tool --module /usr/lib/libeTPkcs11.so --login --list-objects --type cert
grep -E 'ENOENT|EACCES|EPERM' /tmp/pkcs11_trace.log | tail -40
```

**2. `pkcs11-tool` itself is not a reliable test for this combo token.** This
token enumerates as **two HID interfaces** and identifies itself as a "FIDO2
Biometric Key" in its USB configuration descriptor (`lsusb -v`) — it is a
combined FIDO2 + PKCS#11 device. In testing, `pkcs11-tool --login` consistently
failed with `CKR_FUNCTION_FAILED` (device response code 48 in the driver's own
log — `Response code failed from device for command 2`) regardless of PIN
correctness, surviving a full USB replug and with `pcscd` stopped (both ruled
out as causes). The vendor's own GUI app
(`/opt/Precision_Biometric/InnaITDSC/InnaITDSC_Run.sh`) logged in and read the
certificate **successfully** on the same token, same PIN, same moment — so the
token, PIN, and driver were all fine. The conclusion: don't use
`pkcs11-tool --login` as your go/no-go test for this specific token; it
appears to drive the login command frame differently than the vendor app (and
differently than emBridge, which also doesn't send a PIN for `ListCertificate`
at all — see above). **Use the vendor GUI to verify PIN/cert health**, and use
`pkcs11-tool` (without `--login`) only to check that the slot/token itself is
visible.

## Portal shows no provider / dropdown is empty (after everything above checked out)

Simplest cause, easy to miss after a debugging session: **emBridge isn't
running.** If you stopped it manually while testing (`sudo systemctl stop
emBridge`), it stays stopped.

```bash
systemctl is-active emBridge
sudo systemctl start emBridge
curl -k https://127.0.0.1:26769/DSC/Version   # should return {"status":1,...}
```

Then hard-refresh the portal tab.

## Portal error: "No certificate is mapped with the token" (token shown, cert not)

This is a **different** empty-certificate symptom than the emBridge-can't-find-
the-driver case above — here emBridge *is* loading the driver and opening a
session, but `ListCertificate` still returns zero objects. Confirm from the
functional log:

```bash
sudo tail -f /opt/eMudhra/emBridge/$(date +%d%m%Y).log
```

```
ListCertificate -> Slot found
ListCertificate -> Session open
ListCertificate -> Total Certificates are 0
ListCertificate -> Certificates with keyId are 0
```

`Session open` without a login is normal — emBridge's `ListCertificate` step
never sends the PIN, it just enumerates public objects. If your token exposes
the X.509 cert as a public (pre-login) object, as most do, this returns fine.
If it comes back `0` anyway, the driver/token itself needs to be checked
independently of emBridge — go straight to the vendor GUI
(`/opt/Precision_Biometric/InnaITDSC/InnaITDSC_Run.sh`) and confirm the
certificate is visible and the PIN validates there. If the vendor GUI also
shows no certificate, this is a token-provisioning problem (talk to the DSC
provider), not something fixable in this repo.

If the vendor GUI **does** show the certificate and validates the PIN fine,
the token/driver stack is healthy — go back and re-check emBridge itself
(is it actually running? see below) and hard-refresh the portal tab.

## `pkcs11-tool --login` fails with `CKR_FUNCTION_FAILED`, same error for right and wrong PIN

Seen while debugging the above symptom by hand with `pkcs11-tool` directly
(bypassing emBridge). Two separate things can cause this, check both:

**1. Stale/inaccessible driver log path under `/var/tmp`.** The InnaIT driver
writes its own log to `/var/tmp/Precision Biometric/<caller>/<ddmmyyyy>.LOG`
(note the space in the folder name). `emBridge.service` runs with
`PrivateTmp=true`, so **emBridge's own writes to this path are invisible to
your normal shell** — they land in its private tmp namespace, not the real
`/var/tmp`. If a stale, root-owned log file from an earlier *non-systemd* run
is sitting in the real `/var/tmp/Precision Biometric/...`, your unprivileged
`pkcs11-tool` run can fail to open it for append even though `ls -la` shows it
as world-writable (mode bits can look fine while the specific open still
fails — don't trust `ls` alone, reproduce with a real `strace`). Fix:

```bash
sudo rm -f "/var/tmp/Precision Biometric/pkcs11-tool/"*.LOG
mkdir -p "/var/tmp/Precision Biometric/pkcs11-tool"
```

Then retry. Confirm the driver can now log by checking the file is owned by
your user afterwards and its content is fresh, using strace if you want the
exact syscall:

```bash
strace -f -e trace=openat,write -o /tmp/pkcs11_trace.log \
  pkcs11-tool --module /usr/lib/libeTPkcs11.so --login --list-objects --type cert
grep -E 'ENOENT|EACCES|EPERM' /tmp/pkcs11_trace.log | tail -40
```

**2. `pkcs11-tool` itself is not a reliable test for this combo token.** This
token enumerates as **two HID interfaces** and identifies itself as a "FIDO2
Biometric Key" in its USB configuration descriptor (`lsusb -v`) — it is a
combined FIDO2 + PKCS#11 device. In testing, `pkcs11-tool --login` consistently
failed with `CKR_FUNCTION_FAILED` (device response code 48 in the driver's own
log — `Response code failed from device for command 2`) regardless of PIN
correctness, surviving a full USB replug and with `pcscd` stopped (both ruled
out as causes). The vendor's own GUI app
(`/opt/Precision_Biometric/InnaITDSC/InnaITDSC_Run.sh`) logged in and read the
certificate **successfully** on the same token, same PIN, same moment — so the
token, PIN, and driver were all fine. The conclusion: don't use
`pkcs11-tool --login` as your go/no-go test for this specific token; it
appears to drive the login command frame differently than the vendor app (and
differently than emBridge, which also doesn't send a PIN for `ListCertificate`
at all — see above). **Use the vendor GUI to verify PIN/cert health**, and use
`pkcs11-tool` (without `--login`) only to check that the slot/token itself is
visible.

## Portal shows no provider / dropdown is empty (after everything above checked out)

Simplest cause, easy to miss after a debugging session: **emBridge isn't
running.** If you stopped it manually while testing (`sudo systemctl stop
emBridge`), it stays stopped.

```bash
systemctl is-active emBridge
sudo systemctl start emBridge
curl -k https://127.0.0.1:26769/DSC/Version   # should return {"status":1,...}
```

Then hard-refresh the portal tab.
