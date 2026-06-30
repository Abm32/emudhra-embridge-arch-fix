# Reverse-engineering eMudhra emBridge (Linux)

This document records how we understood emBridge's internals well enough to fix
the empty-certificate problem. Everything here was derived from decompiling the
locally-installed `emBridge.dll` to interoperate with it on our own machine.

## Decompile

```bash
sudo pacman -S dotnet-sdk
dotnet tool install --global ilspycmd
~/.dotnet/tools/ilspycmd -o ~/embridge_src /opt/eMudhra/emBridge/emBridge.dll
```

`emBridge.dll` is a .NET (ASP.NET Core) assembly. Output lands in `~/embridge_src`.

## The request pipeline

`DSCController` exposes the HTTP API. The relevant actions:

- `Version()` — plaintext.
- `ListToken(EncryptedRequest)` — decrypts, calls the token enumerator.
- `ListCertificate(EncryptedRequest)` — decrypts, calls `ReadCertificates`.
- `PKCSSign(EncryptedRequest)` — logs in with PIN, signs.

Bodies are AES-encrypted with a per-session key (`encryptionKeyId`), so you can't
hand-craft them with `curl`.

## Provider → library discovery (`dllPaths`)

On Linux, `ProviderToken.A()` builds a provider→library dictionary from a
**hardcoded** table (`dictCSPAndDllNamesLinux`), checking two base directories:

```csharp
// pseudo-decompiled
foreach (var kv in dictCSPAndDllNamesLinux) {
    var p1 = Path.Combine("/usr/lib/",   kv.Value);
    var p2 = Path.Combine("/usr/lib64",  kv.Value);
    if (File.Exists(p2)) dict.Add(kv.Key, p2);
    else if (File.Exists(p1)) dict.Add(kv.Key, p1);
}
_dllPaths = dict.ToList();   // cached for the process lifetime
```

The five entries:

| Provider key                              | Library                                            |
|-------------------------------------------|----------------------------------------------------|
| `eToken Base Cryptographic Provider`      | `libeTPkcs11.so`                                   |
| `EnterSafe ePass2003 CSP v2.0`            | `libcastle_v2.so.1.0.0`                            |
| `TRUST KEY CSP V1.0`                      | `WatchData/TRUSTKEY/lib/libwdpkcs_TRUSTKEY.so`     |
| `PROXKey CSP India V2.0`                  | `WatchData/ProxKey/lib/libwdpkcs_SignatureP11.so`  |
| `Bit4id Universal Middleware Provider`    | `libbit4ipki.so`                                   |

If none exist, `dllPaths` is empty and **no PKCS#11 module is ever loaded**.
`_dllPaths` is cached, so changes require an emBridge restart.

## `ListCertificate` logic

```csharp
// pseudo
if (string.IsNullOrWhiteSpace(req.KeyStoreDisplayName))
    return ListAllTokens("");      // loops dllPaths; if(!File.Exists) continue;

var token = ProviderToken.GetProviderToken(req.KeyStoreDisplayName);
var path  = dllPaths.First(k => k.Key == token.KeyStoreProvider).Value;
if (!File.Exists(path)) throw;     // EMBException
var mgr   = new TokenManagerPKCS11(path);
var certs = mgr.ReadCertificates(token.KeyStoreID, token.KeyStoreName, ...);
certs = certs.FindAll(c => !IsNullOrWhiteSpace(c.KeyId) && !IsNullOrEmpty(c.CommonName));
```

Two ways to get an **empty list with Status=1**:

1. The all-tokens loop skips every provider because `File.Exists` is false
   (our case — driver wasn't in `/usr/lib`). `ReadCertificates` never runs, so
   **none of its log lines appear**.
2. `ReadCertificates` runs but every cert is filtered out for empty `KeyId`/`CommonName`.

The absence of `ReadCertificates` log lines told us it was case (1).

## `ReadCertificates` (in `TokenManagerPKCS11`)

```csharp
// finds X.509 cert objects on the token
list3 = { CKA_CLASS=CKO_CERTIFICATE, CKA_TOKEN=true, CKA_CERTIFICATE_TYPE=CKC_X_509 };
foreach (cert in session.FindAllObjects(list3)) {
    attrs = GetAttributeValue(cert, [CKA_LABEL(3), CKA_ID(258), CKA_VALUE(17)]);
    keyId = BytesToHexString(attrs[CKA_ID]);
    pk    = new PKCSCertificate(label, keyId, derBytes, tokenInfo, provider);
    list.Add(pk);
}
```

## `PKCSCertificate` — how `CommonName`/`KeyId` are derived

```csharp
KeyId      = keyId.Replace("\0", "");            // NUL-stripped
CommonName = ParseDN(cert.SubjectDN.ToString(), "CN");  // substring after "CN=" up to ','
KeyStoreID = tokenInfo.SerialNumber.Replace("\0","");
```

The DN parser looks for the literal `CN=` in BouncyCastle's `SubjectDN.ToString()`
and takes up to the next comma. For our cert
(`CN=ABHIMANYU R B,serialNumber=…`) this yields `ABHIMANYU R B`.

## `GetTokenName()` — why Bit4id breaks

`ProviderToken.KeyStoreDisplayName` is built as:

```
GetTokenName(provider) + "-" + KeyStoreID + "(" + KeyStoreName + ")"
```

`GetTokenName()` is a `switch` with cases for: eToken, ePass2003, TRUSTKEY,
PROXKey, HyperPKI, PROXKey v3, plus Windows-store/PFX. There is **no case for
"Bit4id Universal Middleware Provider"**, so it falls through to
`throw new EMBException(...)`. Masquerading as Bit4id therefore makes token
enumeration throw and the token disappears. Masquerade as **eToken** instead.

## Token enumeration accepts unknown serials

`GetTokens(providerName)` adds tokens whose serial starts with `"HS"` or `"WD"`
under specific provider names; **any other serial** (ours: `PR58ECDABC`) falls
into the `else` branch and is added under the passed `providerName`. So the
eToken masquerade enumerates our token fine.

## Logging

`CommonUtils.WriteLog(msg)` appends to:

```
AppDomain.CurrentDomain.BaseDirectory + DateTime.Now.ToString("ddMMyyyy") + ".log"
```

i.e. `/opt/eMudhra/emBridge/DDMMYYYY.log`. The HTTP pipeline log (Serilog) is the
separate `/opt/eMudhra/emBridge/Logs/emBridge-YYYYMMDD.txt`.

## Obfuscated string table

Most string literals are `95C59D30-...XXX()` accessors into a big XOR-encoded byte
blob. Decoder (from the decompiled static ctor):

```python
# blob = bytes from the 'data(...)' field + trailing decimal byte initializers
for i in range(len(blob)):
    blob[i] = blob[i] ^ (i & 0xFF) ^ 0xAA
# each accessor X() returns:
#   Encoding.UTF8.GetString(blob, start, len)
# where (index, start, len) are the literal args in 'return cache[index] ?? (index,start,len);'
```

This is how we recovered strings like `/usr/lib64`, `libeTPkcs11.so`,
`Bit4id Universal Middleware Provider`, `CN`, etc.

## RTLD_NOW vs RTLD_LAZY (the libcurl trap)

`pkcs11-tool` opens modules with `RTLD_LAZY` (symbols resolved on first use),
so it never trips over the driver's undeclared `libcurl` symbols. emBridge's
PKCS#11 wrapper uses `RTLD_NOW` (resolve everything immediately), so the missing
`curl_easy_perform` makes `dlopen` fail outright. Reproduce the emBridge behavior:

```c
dlopen("/usr/lib/libeTPkcs11.so", RTLD_NOW | RTLD_LOCAL);   // fails without libcurl
```

`patchelf --add-needed libcurl.so.4` fixes it permanently.
