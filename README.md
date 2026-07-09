# eMudhra emBridge + Precision Biometric (InnaIT) DSC on Arch Linux

Get a **Precision Biometric / InnaIT USB DSC token** working with the **MCA portal**
(and any site that uses **eMudhra emBridge**) on **Arch Linux**.

If your token is **detected** but the **certificate list is empty** in the portal —
this repo is for you. There is a one-command fix:

```bash
sudo ./install.sh
```

…but please read the analysis below, because the failure is the result of **four
stacked bugs**, and understanding them will save you (and the next person) hours.

> Status: ✅ Verified working — `ListToken` returns the token, `ListCertificate`
> returns the certificate, and `PKCSSign` produces a signature, all on Arch Linux.

## 📝 The full story / write-up

The complete debugging journey (why the certificate list was empty, and the four
stacked bugs behind it) is written up here:

- **Substack:** https://abhimanyurb.substack.com/p/i-refused-to-boot-windows-just-to
- **Medium:** https://medium.com/@abhimanyurbsa/i-refused-to-boot-windows-reverse-engineering-a-windows-only-dsc-to-work-on-arch-linux-8f90f9d88d66

---

## TL;DR — what was actually wrong

The token worked at the hardware and PKCS#11 level the whole time. The certificate
never reached the browser because of a chain of issues **inside emBridge + the
Arch runtime**:

| # | Layer | Problem | Fix |
|---|-------|---------|-----|
| 1 | emBridge driver discovery | emBridge only looks for **5 hardcoded** PKCS#11 libraries in `/usr/lib[64]`. The InnaIT driver isn't one of them and lives in `/opt`. So it's never found → `ReadCertificates()` is never called → empty list. | Symlink the driver to a recognized name. |
| 2 | Dynamic linker (Arch) | The driver `dlopen()`s **unversioned** `libdl.so`/`libpthread.so`/`librt.so`. Arch merged these into `libc`, so the unversioned `.so` names don't exist. → *"Unable to load library 'libdl'"*. | Create compat symlinks. |
| 3 | Driver packaging bug | The driver calls libcurl (`curl_easy_perform`, …) but **does not declare `libcurl` as a dependency**. Under emBridge's `RTLD_NOW` load, the symbols are undefined → load fails. (`pkcs11-tool` worked only because it uses `RTLD_LAZY`.) | `patchelf --add-needed libcurl.so.4` (or `LD_PRELOAD`). |
| 4 | Wrong masquerade slot | emBridge's `GetTokenName()` has **no mapping for "Bit4id"**, so masquerading there makes building the token display-name **throw** and the token disappears. Only `eToken`, `ePass2003`, `TRUSTKEY`, `PROXKey` have mappings on Linux. | Masquerade as **eToken**. |

`install.sh` applies all four fixes idempotently and makes them survive reboots.

---

## Architecture: how the portal reaches your token

```
   Browser (MCA portal)
        │  HTTPS to https://localhost.emudhra.com:26769
        ▼
   eMudhra emBridge  (local ASP.NET service, runs as root)
        │
        ▼
   TokenManagerPKCS11   (Pkcs11Interop wrapper)
        │  dlopen(RTLD_NOW) of a PKCS#11 .so
        ▼
   Vendor PKCS#11 driver:  libInnaITPKCS11Driver.so
        │  talks to the token over hidraw (this token is HID-class, not CCID!)
        ▼
   USB token (Precision Biometric, USB ID 338c:0022)
```

Key facts that trip people up:

- **The browser never touches the USB token.** It only speaks HTTP to emBridge.
- **This token is a HID device, not a CCID smartcard reader.** Its two USB
  interfaces are class 0x03 (HID). `pcsc_scan` / `opensc-tool --list-readers`
  will **never** see it, and that is *normal* — the vendor driver talks to it
  directly over `hidraw`. Don't waste time on pcscd for this token.
- **emBridge runs as `root`**, so its `$HOME` is `/root`. This matters for logs
  (see [Logs](#where-are-the-logs)).

### emBridge HTTP endpoints

```
GET  /DSC/Version          → {"status":1,"version":"3.3.0.2"}
POST /DSC/ListToken        → list of tokens (shown in the dropdown)
POST /DSC/ListCertificate  → list of certificates (the part that was empty)
POST /DSC/PKCSSign         → performs the signature
```

Request/response bodies are AES-encrypted (`edata` + `encryptionKeyId`), so you
can't easily forge them with `curl` — only `/DSC/Version` is plaintext.

---

## The fix, in detail

### 1. emBridge only knows 5 PKCS#11 libraries (decompiled)

Decompiling `emBridge.dll` reveals that on Linux, the provider→library map is
**hardcoded**. It checks each of these in `/usr/lib64` then `/usr/lib/` and only
keeps the ones where `File.Exists()` is true:

| Provider name (used internally)         | Library file (Linux)                                   | Has display-name? |
|------------------------------------------|--------------------------------------------------------|-------------------|
| `eToken Base Cryptographic Provider`     | `libeTPkcs11.so`                                       | ✅ "eToken"       |
| `EnterSafe ePass2003 CSP v2.0`           | `libcastle_v2.so.1.0.0`                                | ✅ "ePass V 2.0"  |
| `TRUST KEY CSP V1.0`                     | `WatchData/TRUSTKEY/lib/libwdpkcs_TRUSTKEY.so`         | ✅ "TrustKey"     |
| `PROXKey CSP India V2.0`                 | `WatchData/ProxKey/lib/libwdpkcs_SignatureP11.so`      | ✅ "PROXKey V 2.0"|
| `Bit4id Universal Middleware Provider`   | `libbit4ipki.so`                                       | ❌ **throws**     |

Your InnaIT driver is none of these and lives under `/opt`, so emBridge never
loads it. In `ListCertificate`, the all-providers loop does
`if (!File.Exists(path)) continue;` for every entry → `ReadCertificates()` is
never reached → **empty list, HTTP 200, ~20 ms, no error.** Meanwhile `ListToken`
still shows *a* token because emBridge always appends a hardcoded
"Save as PFX/P12" pseudo-entry — which is why people think "the token is detected"
while certificates stay empty.

**Fix:** symlink the driver to `/usr/lib/libeTPkcs11.so` (the **eToken** slot —
it has a valid `GetTokenName` mapping; **do not use Bit4id**, see bug #4).

### 2. Arch's merged glibc (`libdl`, `libpthread`, `librt`)

Modern glibc folded `libdl`/`libpthread`/`librt` into `libc`. Arch only ships the
**versioned** stubs (`libdl.so.2`, …), not the unversioned `libdl.so`. The vendor
driver (and/or .NET's loader) requests the unversioned names, producing:

```
Unable to load shared library 'libdl' or one of its dependencies …
liblibdl: cannot open shared object file: No such file or directory
```

**Fix:** create the unversioned symlinks:

```bash
ln -sf /usr/lib/libdl.so.2      /usr/lib/libdl.so
ln -sf /usr/lib/libpthread.so.0 /usr/lib/libpthread.so
ln -sf /usr/lib/librt.so.1      /usr/lib/librt.so
```

### 3. The driver needs libcurl but doesn't declare it

`nm -D libInnaITPKCS11Driver.so` shows undefined curl symbols
(`curl_easy_perform`, `curl_easy_init`, `curl_mime_*`, …), but `objdump -p` shows
**no `NEEDED libcurl`**. emBridge loads PKCS#11 modules with `RTLD_NOW` (resolve
everything up front), so the missing symbols make `dlopen` fail:

```
undefined symbol: curl_easy_perform
```

`pkcs11-tool` "worked" only because it uses `RTLD_LAZY` and never calls the
curl-using code path — a classic red herring.

**Fix (robust):** patch the driver so it declares the dependency:

```bash
patchelf --add-needed libcurl.so.4 libInnaITPKCS11Driver.patched.so
```

`install.sh` creates a `*.patched.so` copy and points the symlink at it, so you
don't depend on `LD_PRELOAD` and it survives any restart method. As a safety net
it also adds `Environment=LD_PRELOAD=/usr/lib/libcurl.so.4` to the emBridge unit.

### 4. Masquerade as eToken, not Bit4id

The natural instinct is to symlink to `libbit4ipki.so` ("Bit4id Universal
Middleware"). **Don't.** emBridge's `GetTokenName()` switch has no case for the
Bit4id provider, so when it builds the token's display name it throws an
`EMBException` and the token vanishes from the dropdown entirely. The **eToken**
slot has a complete mapping and works. Your token will appear labeled as an
"eToken" — that's cosmetic; signing works regardless.

---

## Install

```bash
git clone https://github.com/Abm32/emudhra-embridge-arch-fix.git
cd emudhra-embridge-arch-fix
sudo ./install.sh
```

Then in the browser:

1. **Hard-refresh** the MCA portal (`Ctrl+Shift+R`) or open a fresh tab.
   The portal caches the (empty) cert list per page-load, so a stale tab will
   keep showing empty even after the fix.
2. Start the DSC flow, pick the token (shows as **eToken …**), enter your PIN.
3. The certificate (e.g. `CN=ABHIMANYU R B`) appears and signing works.

### Uninstall

```bash
sudo ./uninstall.sh
```

### Diagnose

If something's off, run the layer-by-layer checker:

```bash
./diagnose.sh
```

It tells you exactly which of the four layers is failing and what to do.

> **Beyond the four stacked bugs:** the four fixes above get the token and
> certificate visible to emBridge. If you still hit `No certificate is mapped
> with the token` on a portal, or confusing `pkcs11-tool --login` failures
> while debugging by hand, see
> [`docs/TROUBLESHOOTING.md`](docs/TROUBLESHOOTING.md) — it covers a
> `PrivateTmp`/log-path permission trap and a FIDO2-combo-token quirk where
> `pkcs11-tool --login` is not a reliable test (use the vendor GUI instead).

---

## Verifying each layer by hand

Verify the **token + driver** independently before blaming emBridge:

```bash
# List objects (cert + keys). Use the patched/symlinked path emBridge uses:
pkcs11-tool --module /usr/lib/libeTPkcs11.so --login --list-objects

# Export and inspect the cert:
pkcs11-tool --module /usr/lib/libeTPkcs11.so --read-object --type cert --output-file cert.der
openssl x509 -inform DER -in cert.der -text -noout
```

Verify the **driver loads the way emBridge loads it** (`RTLD_NOW`):

```bash
cat > /tmp/dl.c <<'C'
#include <dlfcn.h>
#include <stdio.h>
int main(int c,char**v){void*h=dlopen(v[1],RTLD_NOW|RTLD_LOCAL);
if(!h){printf("FAIL %s\n",dlerror());return 1;}
printf("OK %p\n",dlsym(h,"C_GetFunctionList"));return 0;}
C
cc /tmp/dl.c -ldl -o /tmp/dl && sudo /tmp/dl /usr/lib/libeTPkcs11.so
# Want: "OK 0x..."   Bad: "FAIL ... undefined symbol: curl_easy_perform"
```

Verify **emBridge**:

```bash
curl -k https://127.0.0.1:26769/DSC/Version    # {"status":1,...}
```

### Where are the logs?

emBridge writes **two** different logs (this confused us for a while):

- **HTTP pipeline (Serilog):** `/opt/eMudhra/emBridge/Logs/emBridge-YYYYMMDD.txt`
- **Functional / token activity (`CommonUtils.WriteLog`):**
  `/opt/eMudhra/emBridge/DDMMYYYY.log` ← **this is the useful one**
  (path is `AppDomain.BaseDirectory + ddMMyyyy + ".log"`).

> ⚠️ Because emBridge runs as **root**, ignore any `~/Logs/…` files under your
> user home — those belong to a different (user-run) instance.

Watch the functional log live while you click in the portal:

```bash
sudo tail -f /opt/eMudhra/emBridge/$(date +%d%m%Y).log
```

**Working** looks like:

```
Driver Found => eToken Base Cryptographic Provider
Token eToken Base Cryptographic Provider => 1 slots found
Token eToken Base Cryptographic Provider => Serial Number = PR58ECDABC...
PKCSSign -> Signing process complete
```

**Broken** looks like:

```
Token Bit4id Universal Middleware Provider => error:- Unable to load library
```

Response-size heuristic in the HTTP log (`grep ListCertificate`):
`~161 B` ≈ empty list, `~4000 B` ≈ certificate present.

---

## How we reverse-engineered emBridge (reproducible)

```bash
sudo pacman -S dotnet-sdk
dotnet tool install --global ilspycmd
~/.dotnet/tools/ilspycmd -o ~/embridge_src /opt/eMudhra/emBridge/emBridge.dll
```

Files worth reading:

- `DSCController` — the HTTP endpoints (`ListToken`, `ListCertificate`, `PKCSSign`).
- `TokenManagerPKCS11` — `GetTokens()`, `ReadCertificates()`, slot selection.
- `ProviderToken` — provider→library map (`dllPaths`), `GetTokenName()`,
  `GetProviderName()`, the display-name format.
- `PKCSCertificate` — how `CommonName`/`KeyId` are parsed from the cert.

The filter that quietly drops certificates:

```csharp
Certificates = Certificates.FindAll(c =>
    !string.IsNullOrWhiteSpace(c.KeyId) &&
    !string.IsNullOrEmpty(c.CommonName));
```

So even a present certificate is hidden if `KeyId` (from `CKA_ID`) or `CommonName`
(parsed from the Subject DN) come out empty. In our case they were fine; the real
blocker was that `ReadCertificates()` never ran (bugs #1–#3) and then the token
display-name threw (bug #4).

> Many internal strings are XOR-obfuscated. They decode with
> `b[i] = b[i] ^ (i & 0xFF) ^ 0xAA` over the embedded byte blob, then
> `Encoding.UTF8.GetString(blob, offset, len)`. See
> [`docs/REVERSE_ENGINEERING.md`](docs/REVERSE_ENGINEERING.md).

---

## Checklist before you blame emBridge

- [ ] USB token shows in `lsusb` (vendor `338c`)
- [ ] `pkcs11-tool --module <driver> --login --list-objects` shows cert + keys
- [ ] `openssl x509` parses the exported cert
- [ ] Vendor app `/opt/Precision_Biometric/InnaITDSC/InnaITDSC_Run.sh` shows the cert
- [ ] `curl -k https://127.0.0.1:26769/DSC/Version` responds
- [ ] Functional log shows `Driver Found => eToken …` and `slots found`

---

## What `install.sh` changes on your system

| Path | Purpose |
|------|---------|
| `/opt/Precision_Biometric/InnaITDSC/libraries/libInnaITPKCS11Driver.patched.so` | Driver with `libcurl` added to NEEDED |
| `/usr/lib/libeTPkcs11.so` → patched driver | eToken-slot masquerade so emBridge finds it |
| `/usr/lib/libdl.so`, `libpthread.so`, `librt.so` | glibc-split compatibility |
| `/etc/tmpfiles.d/innaitdsc-embridge.conf` | Recreates all symlinks on boot |
| `/etc/systemd/system/emBridge.service` (+ template) | Adds `LD_PRELOAD=libcurl` safety net |

All reversible via `uninstall.sh`.

---

## Credits & disclaimer

Community debugging notes for getting a legitimately-owned DSC token working on
Arch Linux. Not affiliated with eMudhra or Precision Biometric. Decompilation was
done solely to interoperate with software running on the author's own machine.
Paths/USB IDs may differ for your token — adjust the variables at the top of the
scripts.
