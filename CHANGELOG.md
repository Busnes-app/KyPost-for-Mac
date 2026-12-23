# Changelog

## Unreleased

### Changed

- **New icon and the Krotri Heather theme.** Heather replaces Busnes as the default
  theme, Keystone replaces Ocean and Damson replaces Ky, matching the other Krotri apps.
  If you used Busnes, your light or dark choice is kept; Ocean and Ky become Heather.

- **An interrupted unpair finishes by itself.** If the app is closed or something cannot be
  erased while you unpair, the next start finishes the job before anything opens. Contacts
  you chose to keep stay. Notifications and background checks wait for that as well.
  Data that an interrupted unpair in an older version left behind is erased too. On a new
  iPhone restored from an older version's backup, pair again, then set your signature and
  verify your contacts' keys again.
- **Pairing again with your server's address written differently keeps your data.** Capital
  letters or an explicit `:443` no longer make it another account.
- **Unpairing removes the app's notifications** from Notification Center.
- **A device key that could never work is refused when it arrives.** Some malformed X-Wing
  keys (a low-order X25519 half) passed the first check and failed only when the app tried
  to encrypt with them.
- **Device enrollment encryption uses Apple's CryptoKit.** X-Wing (ML-KEM-768 with
  X25519) moved from the bundled Go library to the system's. The format is the same, so
  enrolled devices stay enrolled. Encrypted mail still uses GopenPGP, because CryptoKit
  does not read or write OpenPGP.

### Added

- **Snooze.** Put a message away until later today, tomorrow morning, next
  week, or a date and time you choose, from the reader, the row's context
  menu, the iOS swipe and selection bar, or Message ▸ Snooze… on macOS. Your
  KyPost server returns it to the Inbox as unread, with a notification, when
  it wakes. The Snoozed folder shows when each message wakes, and Unsnooze
  brings one back now. Snoozing from the list can be undone for five seconds.

- **KyPost is now Krotri Mail.** The menu bar, About window, permission
  prompts, notifications and in-app text say "Krotri Mail"; on iPhone and
  iPad the Home Screen label is "Mail". KyCalendar, KyIdentity and KyAuth are
  named Krotri Calendar, Krotri Account and Krotri Auth. New
  client-encrypted mail goes out as "[Encrypted] Email sent by Krotri
  Mail"; mail already sent as "[Encrypted] Email Sent by KyPost" reads the
  same. The bundle ID, keychain, pairing links (`kypost://`), app file name
  and stored data are unchanged, so nothing needs pairing again.

- **Post-quantum enrollment and mail reads.** New enrollments use X-Wing HPKE
  v6 and SAS v2. The X-Wing seed is wrapped by a Secure Enclave key under
  user presence, with no software fallback on a device; existing P-256 enrollments
  and old mail remain readable. This client reads OpenPGP v6/RFC 9980 messages,
  dual-active v2 keyrings and 64-hex key-exchange fingerprints, and reports its
  read capability. Sending remains v4 pending the separate P4 rollout.
- The crypto framework is built locally from checksum-verified Go source modules;
  source builds now require Go 1.27.x and the crypto build script before Xcode.

- **"Finish encryption setup" when the server needs it.** If your KyPost
  server requires email encryption setup before your mail can be read here,
  KyPost says so and offers "Open KyPost on the web" to do it. It stops
  syncing mail until then instead of retrying, keeps you paired, and keeps
  your key, cached mail and any message you are writing. It checks again when
  you come back to the app, or when you choose "Check again".

### Fixed

- **Save Draft with Encrypt ticked no longer stores a readable draft.** When
  the server holds the account's key, the app cannot encrypt a draft to you.
  It now saves nothing, keeps the message open, and says to set up a key in
  webmail or turn off Encrypt.
- **Your encryption key leaves with your account.** If this device cannot
  erase it when you remove the pairing or pair another account, the app says
  so and pairs no account until a retry has erased all of it, also after a
  restart. Setting up encrypted mail saves nothing if the account is removed or
  replaced meanwhile. Before sending an encrypted message or saving an
  encrypted draft, the app also checks that the key on this device is your
  account's current one, and again after you unlock the key.
- **A message is only sent from the account it was written for.** A New Email
  window that stays open while you remove the pairing or pair another account
  no longer sends or saves through the new one. Your text stays, the window
  says which account it was for, and Copy Message lets you keep it. This also
  covers windows macOS reopens after a restart. A window reopened from an
  earlier version, which didn't record the account, can only be copied.
- **"Encryption is set up" is only said while it is true.** If the key is
  removed while setup is finishing, the app no longer reports it as set up,
  and tells your server again that it is not.

## 0.6.1 — 2026-11-17

### Added

- **Invitations are answered through KyCalendar.** Accept, Maybe and Decline
  go to your calendar on the server first, with no email. KyPost emails the
  organizer only when KyCalendar is not in use or has no copy of the event,
  and asks before it does. An updated invitation you already answered says
  what changed and asks again; a cancelled one says "Cancelled"; an invitation
  with a secure meeting link shows "Join meeting".
- **Releases carry build provenance.** The Mac disk image and the GopenPGP
  framework are published with a `.intoto.jsonl` attestation naming the
  workflow run that built them, checkable with `gh attestation verify`
  (see `docs/VERIFYING-RELEASES.md`).
- **Replies are threaded.** Reply and Reply All name the message they answer,
  so recipients see them in the same conversation. If the server cannot link
  a reply (the original moved or is gone), nothing is sent and KyPost asks
  before sending it as a new conversation.
- **A renewed server certificate no longer forces you to unpair.** Open a new
  pairing link for the same account from your KyPost web page; KyPost warns
  that the certificate changed and, once you confirm, keeps your key, mail and
  settings.
- **Contacts never move to another account unasked.** After pairing a
  different account, KyPost asks "Bring your N contacts into …?" before
  uploading anything. Remove Pairing offers "Unpair and Remove Contacts",
  which warns about changes that have not synced.

### Fixed

- **Locking the app while it refreshed its registration could erase the
  account's key, pins, signature and mail** when "Require unlock for
  notifications" was on. A late refresh can also no longer undo pairing a
  different account.
- **An on-device encrypted send with no answer from the server now says it
  may have been sent**, instead of inviting a second send.
- **A security wipe stuck on cards in Contacts can be retried** from the
  recovery screen, which says what to fix. Before, the app stayed blocked for
  good, and on a Mac reinstalling did not clear it.
- **Deleting a contact no longer deletes the user's own Apple Contacts card**
  that KyPost had only linked to, and a card whose delete is refused stays on
  record for a later wipe.
- **The reader shows an encrypted message's real subject** once it is
  decrypted.
- The signature switches are disabled while the signature text is refused,
  since nothing is saved until the text is fixed.

- **A message nested thousands of MIME levels deep no longer crashes the
  reader** when it is decrypted or verified. Parsing stops at 12 levels and
  1,000 parts.
- **An attachment that finishes downloading after the app locks no longer
  opens** its preview or save panel over the lock.
- **Unpairing in Settings forgets the account's key custody and aliases**, so
  the next account's drafts and replies do not use the previous account's.
- **A security wipe that could not remove the cards it exported to Contacts
  no longer reports complete** on its next run. It keeps the list of cards
  until they are deleted.
- **A recipient key that cannot be read refuses the encrypted send**, instead
  of sending mail that recipient cannot open.
- **Attachment names, the subject and the sender line are shown with control
  and text-direction characters removed**, and an attachment is saved under
  the cleaned name. System keywords (`$Phishing` and so on) are no longer
  shown as chips in the reader.
- **Compose is read-only while a draft saves or a message sends**, so text
  typed meanwhile is not lost when the window closes.
- "Unlock Key to Verify" no longer keeps the private key in memory if the
  app locks while it opens.

### Changed

- **The signature is a mobile signature, kept on this device** and separate
  from the web signature you set in KyPost on the web. Settings → Signature
  has an on/off switch (off for a new signature; one you already saved stays
  on) and "Add to replies" / "Add to forwards". It is inserted without a
  `-- ` line, with a blank line each side, above any quoted text, and up to
  2,000 characters; control characters and invisible text-direction
  characters are refused.

### Security

- **KyIdentity sign-in is bound to this device's attempt.** KyPost makes a
  one-time key for each sign-in, KyAuth names it in the token, and the server
  accepts the token only with KyPost's signature. A token intercepted on its
  way to KyAuth can no longer pair another device. Needs updated KyIdentity,
  KyAuth and KyPost server; until all are updated, sign-in through KyAuth is
  refused and QR or link pairing keeps working.

## 0.6.0 — 2026-11-02

### Fixed

- **Reply All leaves out your account address even when your IMAP login is
  not one.** The app now reads your own addresses from the relay's bootstrap
  `accountAddresses` (KyPost-Server 0.4.3 and later), falling back to
  `suggestedUserIDs` on older relays. Before, an account whose login was not
  an email address put its own address back in Cc.

### Changed

- **Themes are the suite's six light/dark pairs**: Busnes (the default),
  Matter, Ocean, Forest, Ky and Nord, matching the web apps (ky-ui 0.11.0).
  Each pair follows the device's light or dark setting unless Settings →
  Theme (macOS: Settings → Appearance) forces Light or Dark. A saved Busnes
  Light or Dark keeps Busnes with that half forced, a palette that lives on
  in a pair keeps it, and a removed palette (Tropics, Tropic Night, Coffee,
  Cyber Punk, Neon Purple, Space, Sky, Sun) resets to Busnes following the
  device.
- **Errors, warnings and success have their own colours**, never the accent:
  a cool crimson for errors, and a teal success on Forest. Every status
  shows an icon beside its words, including the "Unable to connect" toast.
- **iPad and the unfolded iPhone Duo use a navigation rail on the right**
  instead of the tab bar.

### Security

- **Contacts leave Apple Contacts only after you agree.** Turning on Sync with
  Apple Contacts now first shows what is sent, to which server (named by its
  address), how that server uses contacts and how long it keeps them, with
  **Agree** and **Not now**. Only Agree leads to the Contacts permission
  prompt. Consent belongs to one server, by its full address: pairing
  another, even on the same host with another port or path, needs it again.
  Turning it off also stops cards already imported from Apple Contacts but
  not yet sent from going out, including during a sync already under way
  and after "Remove Exported Contacts". The
  Contacts row says "On. Contacts are sent to <server>." or "Off.", and
  turning it off asks first, then stops sync and keeps the cards. The
  Contacts screen's Sync shows the same text. Before, the toggle started
  two-way sync after only the iOS prompt, and cards added in Apple Contacts
  were uploaded with no warning.
- **Installs that had Sync with Apple Contacts on read as off after updating**
  until you agree. Nothing is read from or written to Apple Contacts until
  then; cards already there stay.
- **Unsent contacts from before this update are held back** until you edit
  them in KyPost: the app cannot tell whether each came from Apple Contacts.
  Cards known to be Apple Contacts imports stay unsent, edited or not.
  Contacts you create in KyPost after updating sync as before.
- **New devices wait for approval on the web** (KyPost-Server 0.6.0, #516).
  A pairing code from Settings → Security → Devices now registers the device
  pending: the app shows a six-digit code and waits until you approve it on
  the web page that showed the same code. Denied or timed out, it says
  "Not approved: denied or timed out. Scan a new code." and keeps nothing.
  KyIdentity sign-on still pairs at once. Before, the app treated the
  server's pending answer as a finished pairing.

- **TLS certificates need strong keys on the whole chain.** Every app connection
  now runs the system's trust evaluation itself, then requires RSA of at least
  2048 actual bits or EC of at least P-256 on every certificate of the evaluated
  chain, root included, and TLS 1.2 or later. A relay whose chain carries a
  shorter key, P-224 or Ed25519 is refused before any request, with its own
  error. Before, a 2047-bit RSA certificate passed system trust and connected.
  See `docs/STRONG-CRYPTO.md`.
- **OpenPGP keys under RSA-2048 are refused.** GopenPGP accepted 2047-bit RSA.
  Encrypting to such a recipient now refuses the message rather than dropping
  the recipient; its signatures no longer verify; a device key that short
  cannot sign. Mail already sent to a short key still decrypts.

- **Device enrollment accepts only RFC 9180 HPKE envelopes (v4/v5).** The app
  publishes `envelopeVersions: [4, 5]` and opens only mode_base, KEM 0x0010
  DHKEM(P-256, HKDF-SHA256), KDF 0x0001 HKDF-SHA256, AEAD 0x0002 AES-256-GCM. The
  HPKE `info` binds `kypost-device-envelope/vN`, this device's id and the account
  fingerprint, each length-prefixed; the HPKE AAD is empty. The custom v2/v3
  formats are retired for new enrollment and their decrypt code is removed. Keys
  already enrolled are unaffected: the vault stores opened material, not
  envelopes.
- **A server that does not record its delivery can no longer enrol this
  device.** The old-server path (an envelope with no `version`, opened as v2) is
  gone. KyPost-Server main already delivers v4/v5 to a device that advertises
  them; an older server must be updated first.
