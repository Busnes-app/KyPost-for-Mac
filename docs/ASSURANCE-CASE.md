# Assurance case

[Product overview](../README.md) · [Security](../SECURITY.md) · [Verifying releases](VERIFYING-RELEASES.md)

This is the argument that KyPost for iOS and macOS meets its security requirements: what it
protects, from whom, where the trust boundaries are, and why the design and the code hold at
each one. The detailed behaviour and its limits live in
[SECURITY.md](../SECURITY.md#what-the-app-protects-and-what-it-does-not); the contracts live in
[AGENTS.md](../AGENTS.md). Paths are relative to the `KyPost/` source folder unless they start
with a top-level folder.

## What KyPost must protect

KyPost is a mail client for a self-hosted KyPost relay. It holds a pairing credential, cached
mail and contacts and, after deliberate enrollment, the account's OpenPGP private key. Its
security requirements:

1. **Only the paired relay receives the device credential.** It goes nowhere else, even on
   a redirect, a changed certificate or a hostile network.
2. **The OpenPGP private key does not rest in the clear** and is usable only after a
   presence check on this device. (A key enrolled by a build from before the seal stays in
   the clear until its first presence-checked open seals it.)
3. **Client-encrypted mail stays encrypted** outside this device: the plaintext body never
   reaches the relay on the client-custody path, and a decrypted body is never written to
   disk.
4. **A signature verdict says what this device knows,** not what the relay claims.
5. **Opening a message leaks nothing** until the user asks for remote content.
6. **A locked or seized device gives up as little as possible:** the app lock, the PIN
   lockout and wipe, and Hostile Location Protection.
7. **The app never acts on mail by itself.** It does not archive, delete or move mail
   without an explicit user action ([CONTRIBUTING.md](../CONTRIBUTING.md#the-user-contract)).

## Threat model

| Attacker | Can | Wants |
|---|---|---|
| Network attacker, including one holding a publicly trusted certificate for the relay's name | Intercept and redirect TLS | Steal the device secret, read mail |
| Mail sender | Put any HTML, links and OpenPGP data in a message | Track opens, run script, forge a trusted signature |
| Compromised or curious relay | Return any response, claim any key is verified | Read client-encrypted mail, upgrade a signature verdict |
| APNs and the push relay | See push traffic | Read mail content |
| Someone holding the unlocked device, or seizing it | Open the app, guess PINs, image the disk | Read mail, the key, contacts |
| A swapped GopenPGP binary | Run inside the app's crypto path | Leak keys or plaintext |

Out of scope, as [SECURITY.md](../SECURITY.md#what-is-out-of-scope) lists: an attacker at
the keyboard of an unlocked device with the app open, other apps capturing the screen beyond
the app's own window protection, the mail server itself, and attachments after they leave the
app.

## Trust boundaries

1. **Device → relay.** HTTPS, a per-host SPKI SHA-256 pin on top of normal system trust,
   RSA ≥ 2048 or EC ≥ P-256 on every certificate of the evaluated chain, TLS ≥ 1.2, and
   redirects allowed only to the same host and port over HTTPS
   (`Data/Networking/PinnedSessionDelegate.swift`). Pairing runs on its own pinned connection
   (`Data/Networking/RelayPairingConnection.swift`). A web-minted pairing token only creates a
   pending device; it gets mail access after the user approves it on the web page whose
   six-digit code matches the app's. The pending secret stays in memory and is polled over the
   same pinned connection (`Domain/UseCases/DeviceRegistrationService.swift`).
   KyIdentity sign-on pairs without that approval, so its ID token is bound to a P-256 key
   made for the attempt and kept in memory: KyAuth puts the key's thumbprint in the token,
   and the relay requires a signature by that key over its origin and the token
   (`Domain/SignOn/SignOnProof.swift`). A token read off KyAuth's connection is useless
   without the key.
   A Krotri Account sign-in (iPhone, staging builds only) also makes a paired device without
   that approval. The web page hands the account's app key over sealed to an X-Wing key made
   for the attempt, bound to the account, the code and the nonce
   (`Domain/SignOn/KeyringHandoff.swift`), and iOS gives the page's answer only to an app that
   the mail host names. The relay can end such a phone's access, but erases its data only
   when two routes both answer `device_revoked`; anything else hides mail and keeps it
   (`Domain/SignOn/AccountAccess.swift`).
2. **Relay → device data.** Signature verdicts are decided on this device. The relay supplies
   candidate keys, so a key it offers can reach *signer not confirmed* and, through first-seen
   history, *same key as last time*. Only a key pinned by QR on this device gives *you confirmed
   this key*. The relay's `verified` flag is not read, and its `conflict` flag can only lower a
   verdict ([SECURITY.md](../SECURITY.md#mail-content-and-pgp),
   `Domain/Models/PgpSignatureState.swift`).
3. **Message content → reader.** WebKit with JavaScript off and non-persistent website data
   (`Presentation/Screens/EmailDetailView.swift`, `makeConfiguration`), and a rule list that
   blocks every load except `data:` and `about:` (`Presentation/Components/RemoteContentBlocker.swift`).
4. **App → its storage.** Keychain items are this-device-only. The private key is sealed to a
   X-Wing public key before it reaches the Keychain; its seed is wrapped by a
   Secure Enclave ML-KEM-768 key under user presence and kept in a passcode-set,
   ThisDeviceOnly Keychain item (`Domain/Security/DeviceAgreementKey.swift`).
5. **Build → app.** GopenPGP and KyPost's packet-inspection bridge are source-bound
   through pinned, checksum-verified Go modules and imported by one app file,
   `Domain/Security/GopenPGPCrypto.swift` (and by its tests).

## Secure design principles applied

- **Least privilege.** The device secret is not the account password and cannot sign in to
  webmail. With "Require unlock for notifications & MFA" it sits behind a user-presence
  Keychain item (`Data/Storage/GatedCredentialStore.swift`).
- **Fail-safe defaults.** A pin that cannot be read refuses the connection instead of falling
  back to system trust. An unhashable key on a pinned host refuses. A Secure Enclave that will
  not create the PIN pepper key makes setting a PIN fail instead of using a weaker pepper.
  An incomplete wipe keeps the app locked.
- **Complete mediation.** The PIN lockout delay is enforced in `AppLockManager`, not by a
  disabled button, so no second entry point is an unthrottled oracle.
- **Economy of mechanism.** One third-party dependency. Everything else is Apple's
  frameworks: CryptoKit, Security, WebKit, SwiftData.
- **Separation of privilege.** Decrypting needs both the enrollment envelope from the
  server and the Secure Enclave key on this device, behind a presence check.
- **Open design.** OpenPGP through GopenPGP, RFC 9180 HPKE for enrollment envelopes, plus
  AES-GCM, P-256 ECDH and ECIES, HKDF-SHA-256, and SHA-256 SPKI pins. All published.
- **Psychological acceptability.** Each trade-off is written where the user reads it, for
  example trust-on-first-use pinning without `pin=`, and file removal that does not
  overwrite under Hostile Location Protection ([SECURITY.md](../SECURITY.md)).

## Common weaknesses and how they are countered

| Weakness | Counter | Where |
|---|---|---|
| TLS interception with a mis-issued certificate | Per-host SPKI SHA-256 pin; mismatch, unhashable key or unreadable pin all refuse | `Data/Networking/PinnedSessionDelegate.swift` (`decision`, `failure`) |
| Weak keys | TLS: system trust, then RSA ≥ 2048 / EC ≥ P-256 on the whole chain, anchor included. OpenPGP: RSA ≥ 2048 actual bits on every key packet, other algorithms by allow list ([STRONG-CRYPTO.md](STRONG-CRYPTO.md)) | `PinnedSessionDelegate.acceptsServerTrust`, `Domain/Security/PgpKeyFloor.swift` |
| Credential leak through a redirect | Redirects only to the same host and effective port over HTTPS, judged from the original request | `PinnedSessionDelegate.allowsRedirect` |
| Response caching and cookies | Ephemeral relay sessions, no URL cache, no cookie store | `PinnedSessionDelegate.relaySessionConfiguration` |
| Tracking pixels and remote loads | Block-all WebKit rule list until the user loads remote content | `Presentation/Components/RemoteContentBlocker.swift` |
| Script in mail (XSS) | `allowsContentJavaScript = false`; non-persistent website data | `Presentation/Screens/EmailDetailView.swift` (`makeConfiguration`) |
| Private key at rest | New records sealed with X-Wing; seed is wrapped by a Secure Enclave ML-KEM-768 key and kept in passcode-set, ThisDeviceOnly user-presence Keychain. P-256 and ECIES records remain readable for atomic migration | `Domain/Security/EnrollmentVault.swift`, `Data/Storage/KeychainStorage.swift` |
| Envelope tampering or downgrade | Only RFC 9180 HPKE envelopes (v6 X-Wing 0x647A; legacy v4/v5 P-256 0x0010, KDF 0x0001, AEAD 0x0002); the `info` binds version, device id and fingerprint. Opened only as the version the server's delivery record names; retired v2/v3 and responses with no delivery record are refused | `Domain/Security/VaultSealer.swift`, `Domain/Security/DeviceEnvelope.swift` |
| PIN brute force | 8 to 12 digits, common PINs refused, a peppered verifier, delays of 30 s, 60 s, 5, 15 and 30 min from the third failure, wipe after 10 by default | `Domain/Security/PinPolicy.swift`, `LockoutPolicy.swift`, `PinPepper.swift` |
| Forged signature trust | *Confirmed* only from a QR pin on this device; relay-offered keys reach at most *same key as last time*; the relay's `verified` flag is ignored and its `conflict` flag only lowers a verdict | `Domain/Models/PgpSignatureState.swift` |
| Screen capture | `NSWindow.sharingType = .none` on macOS, a capture cover on iOS | `Presentation/Components/CaptureProtection.swift` |
| Secrets in logs | `os.Logger` (`Utilities/Log.swift`), which redacts interpolated strings unless they are marked public (numbers are public by default); the 8 values marked public, at 6 call sites, are wipe step and marker names, layout values and an error type name | `Log` call sites |
| Tampered dependency binary | Source-built framework from Go modules verified by checksums; one embedded runtime | `Dependencies/GopenPGP/Package.swift`, `.github/workflows/gopenpgp-xcframework.yml` |
| Vulnerable or unpinned actions | Every action pinned by commit; Dependabot for GitHub Actions; OpenSSF Scorecard | `.github/workflows/`, `.github/dependabot.yml` |

SHA-1 appears once, to compute version 4 OpenPGP key fingerprints
(`Domain/Security/PgpFingerprint.swift`), because RFC 4880 defines them that way. It is not
used for signatures or integrity.

## Residual risk

- **The crypto build host and compiler are trusted.** Source checksums do not prove
  the generated binary corresponds to those sources; builds are not bit-reproducible
  and no dependency binary attestation is claimed ([VERIFYING-RELEASES.md](VERIFYING-RELEASES.md#the-gopenpgp-binary)).
- **Pairing without `pin=` is trust on first use.** It cannot detect an attacker already in
  position at pairing.
- **Hostile Location Protection removes files; it does not overwrite them.**
- **Pre-rename Keychain items** on developer machines are out of reach of the wipe.
- **A key enrolled before the seal** stays in the clear in the Keychain until its first
  presence-checked open. In the Simulator, the device key is an ordinary Keychain key, not a
  Secure Enclave one.
- CodeQL scans the Swift code on every push to `main` and weekly, not on each pull request,
  so a finding can land before it is reported. No independent security audit has taken place.

Each item is in [SECURITY.md](../SECURITY.md) with what to do about it.

## Evidence

- **Tests:** `KyPost Tests` covers pinning and redirects (`PinnedSessionTests`,
  `SpkiPinLinkTests`), the key-size floors (`TransportKeyFloorTests`, `PgpKeyFloorTests`), the PIN and lockout (`AppLockPinTests`, `AppLockPinAttemptTests`), the
  wipe (`SecurityWipeTests`, `SecurityWipeStepsTests`), key custody (`VaultCustodyTests`,
  `DeviceEnrollmentTests`, `HPKEDeviceEnvelopeTests`), the reader's remote-content blocking (`RemoteContentBlockingTests`)
  and OpenPGP (`GopenPGPCryptoTests`, `PgpMimeReaderTests`). CI runs the unit target on the
  iOS Simulator and compiles for macOS on every pull request.
- **Supply chain:** Go modules pin and checksum crypto source inputs; native CI
  builds the combined framework ([VERIFYING-RELEASES.md](VERIFYING-RELEASES.md)).
  OpenSSF Scorecard runs on `main`.
- **Review:** every pull request needs green CI and an adversarial review
  ([CONTRIBUTING.md](../CONTRIBUTING.md#every-pr-must-pass-hostile-ai-code-review)).

This case is updated when a trust boundary or a security requirement changes. A pull request
that moves one must update this page in the same change.
