# Presentation DOX

## Purpose

SwiftUI views, view models, and reusable components for macOS and iOS from one
target. Screens compose Components; view models hold state and talk to
Domain.

## Ownership

- `Screens/` — full surfaces (compose, inbox, contacts, PGP)
- `Components/` — reusable views with no screen-specific knowledge
- `Shared/ViewModels/` — `@Observable @MainActor` state, injected from `SingletonGraph`
- `macOS/` — macOS-only shells (`MacRootView`)
- The iOS shell is `Screens/MainTabView` (tabs, the stack/split switch, the
  one compose sheet) with `Screens/InboxSplitView`; its rules are
  `Shared/Navigation/ShellLayout.swift` and its state
  `Shared/ViewModels/MailShellState.swift`

## Local Contracts

- **Themes are a Krotri build's six light/dark pairs** (`AppTheme.pairs`, ky-ui
  0.22.0 `pairsForBrand('krotri')`): Heather, Matter, Keystone, Forest, Damson, Nord, hex for hex
  with ky-ui `themes.js` and `tokens.css`, opaque (Nord's
  `accentSoft` is a composite over `panel`). `ThemeManager` saves the
  pair ID (`theme.pair`) and the mode (`theme.mode`: System, the default, or
  a forced Light or Dark). **`AppTheme.defaultPair` (Heather, following the
  system) is the only fallback**: a fresh install, an unknown saved pair and
  a removed palette all resolve to it. A saved `busnes-pair` becomes Heather and
  keeps its mode (`AppTheme.savedPair`).
- **Saved single-palette names migrate on read** (`AppTheme.migrate`): the
  old `theme.selectedName` is read only when no pair is saved and is never
  written or removed. Busnes Light/Dark become Heather with that half forced;
  Light/Dark Matter and Forest
  keep their pair with that half forced; everything else (Tropics, Tropic
  Night, Coffee, Cyber Punk, Neon Purple, Space, Sky, Sun, Ocean, White Cliffs,
  Polished Ky, Patina Ky, unknown) resets to Heather following the system. `ThemeManagerTests` holds the table.
- **Every scene root uses `.themed(themeManager)`**: it injects the half,
  forces the mode (`.preferredColorScheme` on iOS; `NSApp.appearance` on
  macOS, where `.preferredColorScheme(nil)` does not return a window to the
  system's), and reports the system appearance back while the mode is
  System. Never read `colorScheme` to pick a palette elsewhere.
- **Status colours are per half and never the accent** (ky-ui 0.8.0):
  `theme.danger` (a cool crimson; vermilion on Damson), `warning`, `success` (teal on Forest;
  Nord has its own), each with a `*Soft` tint at 12% over `panel`. A status
  is never colour alone: use `StatusText` (icon + words), an icon beside
  its words, or `StatusBadgeView`'s dot. Failure toasts pass `kind:`.
- **Every text color reads at least 4.5:1 (WCAG AA) on every half**
  (`Contrast`, `ThemeContrastTests`: ink, inkStrong, `secondaryInk` and
  `link` on bg and panel; `readableOnAccent` on accent; inkStrong on the
  danger and warning tints). `statusColoursPassTheKyUiGate` ports ky-ui
  `scripts/check-status-colours.mjs`: each status on bg, panel and its tint
  at 4.5:1, CIEDE2000 ΔE ≥ 20 accent–danger and ≥ 10 between any two of
  accent, danger, warning and success. Secondary text is
  `theme.secondaryInk`, never `ink.opacity(…)`. New text colors join the
  test. Derived, as before: `secondaryInk` is `ink` blended toward `bg` from
  70% in 5% steps until it reads; the HTML reader's `link` is the accent
  where it reads, else blended toward `inkStrong`, and underlined;
  `readableOnAccent` keeps the web's charcoal/white pick unless it fails.
- **Sheets do not inherit `\.theme`.** Every `.sheet` re-injects
  `.environment(\.theme, theme)`. A sheet that skips it renders unthemed.
- **Nothing presents while the app is locked — the router enforces it, not
  the cover.** `NavigationRouter.handle` defers the action when `isLocked()`
  and replays it from `resumeDeferredAction`; `lockAwareRouting(router)` on
  each scene root wires both directions and dismisses presented routes on
  lock. The lock cover cannot be the control: on macOS a window-modal sheet
  renders *above* `LockedOverlay`, and on iOS SwiftUI allows one presentation
  per view, so a sheet already on screen stops the `fullScreenCover`
  presenting at all. Either way MFA approval and pairing were reachable on a
  locked app. A new scene root gets `.lockAwareRouting(router)` alongside its
  `.id(generation)`, `lockCover(theme:)`, and `protectedFromCapture()`.
- **The macOS lock cover covers the chrome, not just the content**
  (`lockCover(theme:)`, `UnlockView.swift`). While locked it hides the window
  toolbar (`.toolbar(.hidden, for: .windowToolbar)`), disables the content
  (which reaches the toolbar items it declares) and hides it from
  accessibility; the `LockedOverlay` sits outside all three. An overlay alone
  left toolbar Delete/Archive/Move and the search field working behind it.
  Never apply `LockedOverlay` on its own.
- **`PushPairingView` closes itself on iOS when the lock engages.** Settings
  presents it outside the router, so `dismissPresentedRoutes` cannot reach
  it, and "Sign in with KyIdentity" backgrounds the app on purpose. A sign-on
  that finishes while a pairing screen is on screen lands in that screen's
  confirmation step; otherwise it goes through `router.handle`, which defers it
  until unlock. A link the screen never took (it was dismissed first) goes to
  the router when the last pairing screen disappears, so it is never stranded.
- **Encryption setup required is a hold, not a sign-out or an error**
  (`NetworkError.encryptionSetupRequired`, decoded only in
  `NetworkError.from` from a 403 whose JSON `error` is
  `encryption_setup_required`; any other 403 stays `.unauthorized`).
  `InboxViewModel.encryptionSetupMessage` holds the server's `message` (or
  the app's sentence); while set, `refresh` sends nothing and no retry or
  connection banner runs. `KyPostApp.appContent` overlays
  `EncryptionSetupRequiredView` on the shell — an overlay, so an open
  compose sheet survives — with "Open Krotri Mail on the web" (`Brand.name`)
  (`webmailEncryptionSetupURL`, `<srv>/setup/encryption`) and "Check again".
  `recheckEncryptionSetup` (Check again, iOS `scenePhase` active, macOS
  `didBecomeActive`) makes one inbox request; only success lifts the hold.
  Never touch the pairing, keys or cache for it; `forgetAccount` clears it.
- **Paused access (iOS):** `AccessPausedView` covers the shell the same way while
  `AccountAccess.pause` is set, and VoiceOver skips what it covers. An open compose sheet
  stays above it and offers the sign-in itself (`AccessPausedRows`), so an unsent message
  need not be closed. Settings stays reachable, for Remove Pairing.
- **An unpaired Mac says exactly how to pair** (`PairingInstructions`): on the
  web, Settings → Security → Devices → Pair a new device → Pair this device,
  which opens a `kypost://native-pair` link. The wording follows KyPost-Server
  `frontend/src/pages/security/PairingPanel.tsx`; change both together. The
  inbox empty state and Settings → Connection use it; Settings → Connection
  offers only "Paste Pairing Link…" (the native `PushPairingView`, for the
  link the web page shows when the browser could not open it). There is no
  desktop pairing screen.
- **A signed-in device is not told to pair or enroll** (iOS, `\.deviceIsSignedIn`,
  `PairingDisplay.signedIn`). Settings → Connection and Security offer "Sign In Again"
  (`KrotriSignInRows`), and `MissingMailKeyRows` says why encrypted mail is locked
  (`NoMailKey.now`: what this device's settings forbid first, then the last sign-in's
  answer). Progress and errors live in the app-scope coordinator, never in a screen.
- **A pending pairing shows its approval code until the web answers**
  (`PushPairingView.awaitingApprovalContent`): the six digits large, the
  server it waits on, "Approve this device on the Krotri Mail web page that
  showed the code. Check the code matches." and Cancel. Polling runs only
  while that screen is up: Cancel and `onDisappear` both call
  `cancelPairing`, which also ends a registration still in flight, so a
  late 200 or 202 stores, keeps and polls nothing. Not approved (410 or expiry) returns to the scan/paste
  screen with "Not approved: denied or timed out. Scan a new code."
  (`PushPairingViewModel.notice`).
- **A new pairing reloads the Mac window at once.** `MacRootView` observes
  `.kyPostPaired` and loads the inbox, its subfolders and a contact sync,
  rather than leaving "not paired" up until the 90 s refresh.
- **Notification history renders nothing while locked or after an abandoned
  wipe.** `NotificationHistorySections` (iOS Settings → Notifications →
  Notification History; macOS Notifications tab) shows sender and subject
  lines, so it decides `NotificationHistoryAccess` itself rather than trusting
  the cover, for the same macOS sheet reason as the router — and because the
  macOS Settings scene sits outside the main window's `ManualRecoveryView`.
  After an abandoned wipe the view model does not even load the history. Rows
  for a synthesized `pull-<seq>` id mark read but open nothing.
- **The MFA approval screen has no plain Approve button.** When the payload
  carries no usable `matchDigits`, `MfaApprovalView` offers Deny and an
  explanation — never a generic Approve. Number matching exists because a
  contentless Approve is the tap an MFA-fatigue attack collects, so falling
  back to that button handed the downgrade to whoever shapes the push payload.
  `MfaApprovalViewModel.respond` refuses a numberless approval before any
  request, and the server refuses it too.
- **The lock screen leads with a PIN when one is set**, and auto-prompts
  `LAContext` only when one is not. A system authentication sheet raised over a
  PIN field asks for something the user did not ask for; a PIN exists only
  because they chose it. Removing a PIN is an *off* path and re-authenticates
  like the rest. The automatic prompt goes through
  `AppLockManager.autoPromptUnlock` — once per lock, and on macOS only from
  the key window (`controlActiveState`); every window's lock screen shares one
  in-flight `requestUnlock`, so no window stacks a second Touch ID sheet. A
  reset that finished incomplete keeps the app locked; the lock screen says so
  and keeps Reset offered.
- **Every PIN outcome gets its own sentence, and `verifierUnavailable` is the
  one that matters.** It means the PIN was *not* wrong — telling the user it was
  invites them to burn attempts against a threshold that outcome deliberately
  does not advance. The two wipe outcomes say nothing on the lock screen: the
  wipe rebuilds the app underneath it, so the notice is carried in
  `AppEnvironment.wipeNotice` and rendered by the rebuilt window.
- **"Erased" and "partly erased" are different banners**, and "it will be
  retried" must never be shown by the run that stopped retrying. An abandoned
  wipe replaces the whole app with `ManualRecoveryView` rather than warning
  above it.
- **Every *off* path in Security settings re-authenticates first.** Turning a
  protection off is the destructive direction and the pane is reachable from
  the macOS menu bar. Authentication must precede the downgrade, not follow
  it: turning the credential gate off writes the device secret back into the
  plain Keychain item, and doing that before the prompt left it applied even
  when the user cancelled. The combined lock-off path authenticates once via
  `confirmWithDeviceAuth` and then uses
  `AppLockManager.disableLockAfterAuthentication`, so one prompt covers both
  changes.
- **The contacts list carries `ContactSyncBanner`** on both platforms
  (`safeAreaInset`), re-evaluated each minute because a change turns "stuck"
  by age alone. Retry is `ContactsViewModel.sync()`. It also says when a
  reconcile kept Apple Contacts cards rather than delete more than half of
  them (`withheldCardDeletes`). vCard export goes through
  `VCardShareMenu` only — it owns the Hostile Location Protection refusal.
- **Loosening a Security picker re-authenticates; tightening does not.** A
  longer lock delay or a higher wipe threshold (or Never) goes through
  `confirmWithDeviceAuth` first, like the *off* paths.
- **The iOS background snapshot is covered by a window, not an overlay.**
  `PrivacySnapshotCover` (AppDelegate) puts an opaque `UIWindow` at
  `.alert + 1` over each scene entering the background whenever the lock is
  on. On return the grace deadline is resolved first
  (`AppLockManager.sceneReturningMayUncover`), and the window lifts only if
  the app is unlocked; a locked app keeps it, hosting `UnlockView`
  (`promptsOnAppear: false`, so one return raises one prompt), until the lock
  clears. The in-tree lock UI animates in and is not above every
  presentation, so it is never what the window lifts for. An in-tree overlay
  sits below presented sheets, so an open reply would show.
- **Generated HTML uses a link-scheme allowlist.** `RichTextHTML` emits an
  `<a href>` only for `http`, `https`, `mailto`, `tel`. Escaping the attribute
  value stops it breaking out of the quotes and does nothing about
  `javascript:` or `data:text/html` — and this app is the *sender* of the mail
  it builds, so that would ship an active payload under the user's address.
- **Fonts carry meaning**: `AppFont.ui` for names and prose (message bodies included), `AppFont.mono`
  for email addresses and other machine text. A bare address rendered in mono
  is the signal a recipient isn't in the address book. The reader header's
  sender address sits under the sender's name, so it is `AppFont.ui`, as are
  avatar initials.
- **Only four font weights ship.** Space Grotesk and IBM Plex Mono are bundled
  from `Resources/Fonts` in regular, medium, semibold, and bold only. Any other
  `AppFont` weight silently resolves to the nearest bundled face — add the TTF
  and list it in `UIAppFonts` before using one. The bundle is flat, so
  `ATSApplicationFontsPath` is `.` and `UIAppFonts` carries bare filenames.
- **New pure value types must be declared `nonisolated`.** The target defaults
  to MainActor isolation (`SWIFT_DEFAULT_ACTOR_ISOLATION`), which infers
  isolated conformances; SwiftData casts codable composites off the main actor
  and an isolated conformance fails that cast at runtime, not compile time.
  See `Domain/Models/Contact.swift`.
- **Contacts are searched in memory, not in the store.** `Contact.emails` is an
  encoded blob `#Predicate` cannot see into, so both compose autocomplete and
  the address book run `ContactSearch` over `ContactsViewModel.searchIndex`,
  rebuilt in `load()`. Do not add a second contact cache.
- **Compose recipients are `[RecipientToken]`; `ComposeDraft` stays strings.**
  `ComposeDraft` is a `WindowGroup` scene value, so its `Codable` shape is a
  serialization contract — decode every key with `decodeIfPresent` or an
  archive from an older build throws and the window restores blank. Tokens are
  live editing state and are deliberately not `Codable`.
- **Closing a compose with content asks first** (Android #118):
  `ComposeViewModel.closingNeedsConfirmation` — any recipient, pending
  recipient text, subject, attachment or non-blank body, a signature-only body
  included — until the message was sent, handed off or saved to Drafts. Cancel asks; iOS
  refuses the swipe-down and `SheetDismissGuard` turns the refused attempt into
  the same prompt; macOS answers `windowShouldClose` through
  `WindowCloseGuard`. Both are proxies that forward every other delegate call
  to SwiftUI's. Closes the app forces (Hostile Location Protection, wipe) never
  ask. Quitting on macOS asks once for every open compose: each registers in
  `OpenComposeRegistry` on appear, and `applicationShouldTerminate` shows the
  same Discard / Keep editing question as an alert.
- **Send with a blank subject asks "Send without a subject?" first.**
  `ComposeViewModel.send` sets `confirmingBlankSubject` (empty or
  whitespace-only, `subjectIsBlank`) and sends nothing; the dialog's Send is
  `sendWithoutSubject`, its default Add Subject cancels and focuses the
  subject field. The answer is not remembered, except that
  `sendAgainAfterUncertainOutcome` never asks (same request, same
  Idempotency-Key). Save Draft and the pickup re-send never ask. It is an
  `.alert`, not a `.confirmationDialog`: from the toolbar's Send, iOS 26
  presents a dialog as a popover and drops its cancel-role button, so the
  iPhone showed Send alone.
- **A compose open when the lock engages stays, covered, and sends nothing.**
  The iOS shell owns the one compose sheet (`MailShellState.compose`, below),
  outside the router, so `dismissPresentedRoutes` cannot reach it and the
  root `fullScreenCover` cannot present over it:
  `ComposeView` overlays `UnlockView` on itself (navigation bar included) and
  blocks the swipe-down while locked. `ComposeViewModel` takes `isLocked` and
  refuses send, pickup and unthreaded re-sends, webmail hand-off and Save Draft while it is true, on both
  platforms. The lock also closes compose's own sheets and dialogs, which
  would otherwise sit above the cover.
- **The signature is the mobile signature: on this device only**
  (`MailSignatureStore`, owner decision 2026-11-03). Unpairing clears it; a sign-in that
  stops halfway does not (`keptFor`). It is separate from the
  web signatures KyPost-Server stores (`docs/SIGNATURES.md` there); the app
  never fetches `/api/mail/signatures` and never sends the signature except
  in a message body. Settings → Signature: a switch (off by default; a text
  saved before the switch existed reads as on), plain text, "Add to replies"
  and "Add to forwards" (on by default), each saved on change. The text
  follows the server's `config/signatures.go` text rules
  (`MailSignatureStore.problem`): at most 2000 Unicode scalars, no Cc control
  character except newline and tab, no bidi embedding/override/isolate
  (U+202A–202E, U+2066–2069); a refused text saves nothing, says why, and
  disables the switches until it is fixed (owner Q4 B).
  Compose inserts it once at open (`ComposeDraft.initialBody`, by
  `ComposeDraft.kind`): web placement, typing line, blank line, signature,
  blank line, quote; no `-- `. Never into `.draft` (a saved or restored
  draft) or above a non-blank external body (`ComposeDraft.bodyIsExternal`,
  a `mailto:` body), and never touched again, so the user's edits stay.
  Compose builds its `AttributedString` from plain text, so markup in a
  signature or a mailto body is shown, never interpreted. Account data:
  unpair, the failed-unlock reset and the wipe clear it; Hostile Location
  Protection does not.
- **`mailto:` links are compose prefills, nothing more** (Android #105,
  `MailtoLinkParser`): `to`/`cc`/`bcc`/`subject`/`body` only, split before
  decoding, header fields flattened to one line, the body capped. They route
  as `NavigationAction.composeMail`, so the lock defers them like any deep
  link; the shell takes the request (`takeComposeRequest`) and owns the
  window (macOS) or sheet (iOS) from then on. iOS shows one compose at a
  time, so a link arriving while one is open stays pending
  (`takeComposeRequest(composeIsOpen:)`, latest wins) and opens when it
  closes — never by swapping the open sheet's content. The message body's link policy
  still never hands a `mailto:` link to `openURL`.
- **Regular-width iOS windows get a navigation rail on the right**
  (`ShellNavigation`, `NavigationRail`): the unfolded iPhone Duo, iPad, a
  large iPhone in landscape. Always the trailing edge, with no setting (the
  owner's rule, 2026-10-31). Compact windows (iPhones in portrait, the
  folded Duo, Slide Over) keep the system tab bar. Rail and tab icons are
  outline unless selected (the tab bar gets template `UIImage`s: iOS 26 fills
  any SF Symbol named to it); the selected rail icon is `inkStrong` on its
  `accentSoft` pill, never accent on accent-soft. The split's open row is
  `accentSoft` with a 3 pt accent bar, its secondary text in `ink`
  (`secondaryInk` falls below 4.5:1 on that tint). The rail shows the
  selected root beside it, so switching roots rebuilds the root (the
  Settings stack starts over); a rail ↔ tab bar switch re-arms the stacks
  like a layout switch.
- **Wide iOS windows split** (`ShellLayout`, `MainTabView`,
  `InboxSplitView`). A regular-width window of at least
  `ShellLayout.splitMinimumWidth` (800 pt, safe areas included — Android's
  measured 800dp, so unfolding or rotating never narrows the list; measured
  widths in its doc comment) shows Inbox as a collapsible folder sidebar,
  the list and the reader, and Contacts as list and detail. Anything
  narrower keeps the stacks exactly; Settings is always a stack.
  **The unfolded iPhone Duo in portrait (669 pt) does not split, by the
  maintainer's decision** (2026-10-13): keep 800 pt, as Android does, even
  though Apple's Duo listing screenshot is portrait. Do not lower the
  threshold to make the Duo portrait split. The `TabView` keeps its default
  style (iPad: the floating top tab bar); `.sidebarAdaptable` opened a second
  sidebar beside the folders in a landscape split and squeezed the reader.
  - **Everything either layout shows lives in `MailShellState`**, owned by
    `MainTabView` above the switch: the open message (the row, by (folder,
    id)), the open contact (by local id), select mode and its rows, the search
    field, the compose sheet, the split's columns. Never view `@State` in
    `InboxView`, `ContactsListView` or a column: the switch rebuilds them.
    Scene memory only, replaced by `.id(generation)`.
  - **The shell observes the inbox, not the list view** (`ShellObservers`):
    a folder change (picker, sidebar, notification tap) closes the message
    and ends the selection; a selection reset ends the selection;
    `accountGeneration` (`forgetAccount`) clears message, search and contact;
    a row leaving the list leaves the selection, and in the split also closes
    the reader showing it (the stack's reader stays open, as before); a
    deleted contact closes. Leaving the list is decided there too (root
    "Inbox list actions").
  - The reader closes through `onClose` (the stack pops, the split empties)
    and hides the tab bar only in the stack (`\.shellLayout`).
  - **One compose sheet** for new mail, `mailto:` and Reply/Forward
    (`\.presentCompose`), at `.presentationSizing(.page)`. At
    `ComposeView.twoColumnMinimumWidth` (600 pt of its own width, iOS only —
    Android's two-column compose) the envelope takes the left 40% and the
    body the rest. Discard guard, lock cover and mailto queueing unchanged.
  - Not kept across a switch: transient UI of the rebuilt views (an alert,
    Quick Look, the New Contact sheet, a contact edit in progress) and the
    reader's plaintext (root "Reading client-protected mail").
- **Uncommitted recipient text lives on the view model**, not in view `@State`,
  so `send()` can flush it. Typing an address and pressing ⌘↩ must still mail
  it.
- **Floating overlays anchor from the top of the view tree.** Compose's
  dropdown uses `anchorPreference` + `.overlayPreferenceValue` at the content
  level. `.popover` steals key-window focus on macOS; `.overlay` on a field
  inside the header `Grid` draws under the AppKit-hosted `TextEditor`.
- **Rows in a focus-sensitive overlay must not be `Button`s.** A `Button`
  takes first responder, dropping the field's focus and tearing the overlay
  down before the action runs. Use `.contentShape` + `.onTapGesture`.
- **`.toast(message:)` is a pure renderer** — the caller owns dismissal.
  `ContactsViewModel.statusMessage` persists by design; compose expires its own
  toast on a timer. A toast bound to a window renders *behind* any sheet over
  it, so a sheet that raises toasts binds `.toast` itself.
- **`SecondaryButtonStyle` stretches to `maxWidth: .infinity`** (built for
  sheet footers). Constrain it with `.frame(width:)` inside an `HStack`.
- **Aligning columns across separate rows takes fixed widths**, not `Grid`:
  each `Grid` sizes its columns independently, so a header `Grid` drifts out
  of line with row `Grid`s. See `AddressBookView.Column`.
- PGP message state is decided in `Domain/Models/PgpMessageState.swift` and
  never re-derived in a view. `EmailListRow` marks only the two unreadable
  states (`lock.fill` / `exclamationmark.triangle.fill`); a server-decrypted
  row is deliberately unmarked. `EmailDetailView` shows the signature badge
  **only** for `.decryptedByServer` — for a client-protected message the
  server never saw the plaintext, so `pgpSigned`/`pgpVerified` are not a
  verdict about anything. A client-protected message automatically decrypts
  when its key is already held; otherwise it shows Decrypt, whose deliberate
  press opens the key — prompting only if no presence check has happened
  since the app last locked (`PresenceContext`). Cancelling leaves Decrypt
  available. The reader has no webmail fallback. PGP explanation and controls
  disappear once plaintext is visible — the signature line
  (`EncryptedReadViewModel.signatureLine`, identity from `signatureIdentity`),
  the identity-mismatch warning (`signatureIdentityWarning`, danger colour), a
  dropped-attachment notice and the decrypted files then show beside the body
  instead — and the body has
  layout priority so it owns the remaining scrollable space without imposing
  an infinite-height content constraint on its macOS window. The reader navigation bar does not repeat
  the sender, and client-protected PGP/MIME transport parts are not presented
  as attachments. Message bodies (plain, decrypted and HTML) are set in the
  body face, Space Grotesk 15 with open leading, as Gmail sets prose, in
  `inkStrong` like the subject (muted ink is for the encryption notice and
  metadata); `<pre>` keeps its monospace. The subject wraps up to three lines, and keyword chips
  are the list row's outlined ink chips. The mail action icons are ink
  (`.tint(theme.ink)`), Delete included; with no message open the reader is
  an unframed `EmptyStateView` (muted icon and text, no dashed box). The HTML constrains text, tables, images, and preformatted
  blocks to the reader width. Decrypt uses `PrimaryButtonStyle`, whose accent
  fill and `readableOnAccent` foreground are contrast-tested for every theme.
- **The reader's subject, sender and To/Cc lines are flattened**
  (`displayHeaderText`): controls, format characters and line/paragraph
  separators become one space, so a display name cannot forge a labelled line
  or reverse an address with a bidi override. A field with nothing left is
  hidden. Attachment names, server and decrypted alike, are flattened the same
  way for display and through `safeAttachmentFileName` for any file written
  (preview file and Save As name). The reader's keyword chips leave out
  system (`$`) keywords, as the list row does.
- **Forward carries the original's attachments through
  `ForwardAttachmentHandoff`, never `ComposeDraft`** (a scene value restoration
  archives). One slot keyed by draft id, claimed once from compose's `.task`,
  at most 12 MiB, refusing rather than evicting; what did not come along is
  said in compose. Dropped on `.kyPostSessionReset`,
  `.kyPostCloseComposeWindows` and by the wipe's in-memory step. Forward runs
  through `runForward`: it waits for the attachment listing (a failed listing
  is said in compose, not read as "no files"), and a forward still in flight
  when any of those boundaries passes stores nothing and opens no compose
  window (`ForwardAttachmentHandoff.begin`/`isCurrent`). The same once the
  account changed (`accountGeneration`). The reader cancels it on disappear.
  Both views start it with `InboxViewModel.startForward`, and take replies
  through `owned`, so the draft names the account of the message.
- **The invite card is only as reliable as the relay's listing** (root
  AGENTS.md, "Calendar invites and RSVP"). It loads after the attachment chips,
  never for a client-protected message, and derives its RSVP buttons from
  `RsvpTracker`. The RSVP alert's binding setter must not release the revision
  directly: SwiftUI clears it before the tapped button runs
  (`InviteCardModel.rsvpPromptDismissed`). The alert appears only on the mail
  fallback; an answer through KyCalendar has no prompt
  (`docs/KYCALENDAR-RSVP.md`). Join meeting goes through `openURL`, never a
  web view.
- **The whole email row is the open target.** `EmailListRow` expands to the
  list width and supplies a rectangular content shape, including whitespace.
  The decrypt action uses visible button chrome rather than link styling.
- **Keyword order is a device-local setting.** Both platforms use native List
  movement so the whole row is draggable and neighboring rows move live. They
  persist the complete order in `KeywordSettingsStore` and apply it to Inbox
  tabs. Newly observed keywords follow the saved names alphabetically.
  Returning from Settings recomputes tabs locally rather than fetching mail.
- **Initial inbox refresh failures get a 90-second grace period and one silent
  retry after 15 seconds.** Cached mail remains usable while a transient launch
  failure may recover. A persistent connectivity failure is separate toast
  state whose only copy is "Unable to connect to the mail server." Raw
  transport descriptions never reach the view; explicit refreshes show the
  same sanitized toast immediately, while pairing errors remain inline and
  never wait. Leaving Inbox cancels both pending timers and clears the toast.
  Returning calls `loadIfNeeded`, so tab switching never starts another cache
  read or network refresh; only the foreground cadence resumes.
- **The inbox list's signals are per folder on screen.** The freshness line
  under the tabs reads "Not updated yet" until that folder's first successful
  refresh, then "Updated … ago" (`FreshnessLine`, re-rendering on its own).
  "No messages in {folder}" shows only once that folder refreshed successfully
  (`showsEmptyFolderState`); a loading or failed folder with an empty cache
  shows a spinner or nothing, never "empty". A refresh that finishes after a
  folder switch is not painted, and refreshes are tracked per folder so a slow
  one for the folder just left cannot block the new one. Every pick bumps
  `selectionGeneration`; a Sent/Drafts listing that answers after a newer pick
  is dropped silently rather than selected.
- **Row dates** come from `InboxRules.rowDate`: time for today, medium date
  otherwise, device zone, blank for a missing `atUtc` (`Email.unknownDate`,
  which sorts last — never "now"). List roots apply `relabelsAtMidnight()`.
- **The All tab is hideable** (`KeywordSettingsStore.allTabVisible`, iOS
  Keyword Settings). A vanished selected tab falls back to All, or with All
  hidden to the first visible tab; with every tab hidden there is no strip and
  no filter. A relay label spelt "All" is not a second All tab. macOS ignores
  the setting (`appliesAllTabSetting`): its sidebar's Inbox row is the folder.
  `$`-keywords stay filtered.
- **Selection:** iOS uses edit mode ("Select") with a bottom action bar; macOS
  the list's own selection. Both cap at 500 rows (the 501st is refused with a
  notice), end the selection on any folder change, and send ids in on-screen
  order. Swipes and row context menus are off while selecting.
- **New mail:** a repaint of the same folder and tab that lands rows above the
  old top keeps them in sight when the list is at its top (`scrollToTopRequest`)
  and otherwise counts them on the "N new messages" pill, which scrolls up on
  tap and clears on reaching the top or switching tab/folder. A first paint or
  folder switch announces nothing.
- **"Load older mail" is the list's last row** (`LoadOlderFooter`, both
  shells): not selectable, no swipes, hidden while selecting on iOS. It shows
  under a non-empty folder until that folder has nothing older or its server
  cannot page; the per-folder paging state lives in `InboxViewModel` and is
  dropped by `forgetAccount()` (wipe, rebuild, unpair, pairing another
  account), with the rows on screen and the folder lists. A page that lands
  after a folder switch is not painted; a refresh or page that lands after
  `forgetAccount()` changes nothing (`accountGeneration`).
- **Search is the system search field on both shells** (`inboxSearch`,
  `InboxListChrome.swift`): `.searchable` in the iOS navigation bar and the
  macOS toolbar, submit-only, autocorrection off. While a search is on screen
  the keyword tabs (iOS strip, macOS sidebar rows) and the "Load older mail"
  footer step aside, the results replace the list, "No matching messages"
  replaces the empty-folder line, and results never raise the new-mail pill:
  starting a search clears it, and no folder repaint counts new rows while a
  search is in flight or on screen.
  Starting a search, its results landing, and the search ending all end the
  selection (`selectionResetRequest`); a search the view model ends itself
  clears and closes the field (`searchDismissRequest`). A search that
  answers after `forgetAccount()` never lands (`accountGeneration`).
- **The reader fetches a missing body before rendering**
  (`EmailDetailView.loadBodyIfNeeded`): a spinner while it loads, the failure's
  own sentence and "Try again" if it fails — never an empty screen passing for
  a short message. Reply/Forward quote the fetched body, so they open no draft
  until it has arrived (`draftBodyReadiness`): pressed while it loads or after
  it failed, they explain instead.
- **Replies leave out every address of ours** (`ComposeDraft.reply` /
  `replyAll`, fed `PgpSendService.ownAddresses`): the pairing's sub plus all
  of bootstrap's `sendingAddresses` (`accountAddresses`, or
  `suggestedUserIDs` from a relay without it; send-as aliases included),
  compared as bare addresses, case-insensitively. Before bootstrap loads (the reader starts
  it) only the sub is left out. A reply to a message we sent goes to its
  original To minus us; a note to self opens with To empty, never to us.
- **A notification-tap target is consumed once**, at the start of the hunt:
  `router.pendingMessageId` is cleared before the resync, found or not.
  `prepareForPushTap` switches to Inbox and waits out an in-flight refresh so
  the forced full resync actually runs; if the wait (30 s) expires or the
  resync is skipped (`refresh` returns false), it reports failure and returns
  nil, never the cached row.
- `notice` is the inbox's transient toast (rejected actions, missing Sent
  folder, selection limit, a failed bulk mark-read, a refused folder
  create/rename/delete); it expires itself. `connectionNotice` keeps its own
  contract above. **`errorMessage` is only for a list that cannot load**
  (unpaired): it renders in place of an empty list, so anything else put
  there is never seen.
- **The reader says its own failures** (`EmailDetailView.readerNotice`, a
  toast): attachment preview/download, Save As, mark-as-read. The view model
  throws `ReaderFailure` with the sentence (`InboxViewModel.readerFailure`:
  what failed, then the relay's reason, never a transport description).
  Forward and the invite card treat a failed fetch as nil, as before.
- **macOS Message menu** (`KyPostCommands`, `MessageCommands`): the reader
  (`EmailDetailView`) and the list (`MacRootView`) each publish a
  `MessageCommands` as a focused scene value; `MessageCommands.resolve`
  takes Reply/Reply All/Forward from the reader (body readiness, the
  client-protected gate) and Archive/Junk/Delete/Snooze…/Unsnooze/Mark as
  Read from the list (held for Undo), and disables everything while locked or
  unpaired. The
  list composes only for one selected message whose body is cached and may
  be quoted. Shortcuts are Apple Mail's; Refresh moved to ⇧⌘N. **No bare ⌫
  key equivalent in a menu or the main window**: it would fire while typing
  in the search field. ⌫ is the list's `onDeleteCommand`, the reader's when
  it holds focus, and a hidden shortcut in pop-outs only
  (`EmailDetailView.isPopOut`). No Mark as Unread: `/api/inbox/actions` has
  no unread action (KyPost-Server `server_inbox.go`, 2026-10-13).
  **Publish `MessageCommands` on macOS only** (`#if os(macOS)` in
  `ReaderCommandHandling`): nothing on iOS reads it, and because it holds
  closures every body pass publishes a new value. On iOS 26.5 that hung
  the iPhone the moment a message was pushed: the main thread spun in one
  Core Animation commit, re-running layout and never showing the reader
  (iOS 27.0 did not hang). `ReaderOpenTests` (UI, iOS) guards it.
- **Snooze** (`Domain/Models/Snooze.swift`, `Components/SnoozePicker.swift`;
  contract in `docs/agents/client-contracts.md`, "Snooze"): every list and
  reader surface offers it where it offers Archive — the iOS trailing swipe
  beside Archive, the iOS selection bar, row context menus on both shells,
  the macOS list toolbar, the reader's action bar and the Message menu. Each
  opens one `SnoozePicker` sheet (`SnoozeRequest` for list rows, a flag in the
  reader); the list holds the snooze for Undo, the reader runs it at once.
  **Inside `Snoozed` the same slot is Unsnooze**, never Snooze: snoozing
  there only moves the wake time and the row would wrongly vanish. The
  Snoozed folder row (macOS sidebar, iOS folder menu) appears once the
  account has the folder (`InboxViewModel.hasSnoozedFolder`) and is never a
  drop target; its rows show "Until …" from `snoozeTimes` in place of the
  woken "Snoozed" chip.
- **A pop-out reader owns its row** (`EmailWindowView`,
  `InboxViewModel.resolveEmail`; root "Inbox search"). Never read the main
  list from the window's body. It resolves only while `MailAccessGate` is
  open (App AGENTS.md) and only for the account it resolved under: a gate
  or `accountGeneration` change removes the reader, dropping its
  plaintext, and resolves again. Its ⌫ re-checks lock, gate and pairing on
  the key press — `LockedOverlay` covers a window but takes no keys.
- Encrypted send is decided by key custody, not by hope.
  `Domain/Models/PgpKeyCustody.swift` maps `/api/pgp/bootstrap` to
  `serverHeld` / `clientHeld` / `noIdentity`, and anything unrecognised
  degrades to `clientHeld`. Compose shows Encrypt/Sign **only** for
  `serverHeld`; `clientHeld` gets the webmail handoff (`openURL`, never an
  in-app WebView), and `.noIdentity` or a nil custody shows nothing at all.
- **The webmail handoff never posts a draft in the clear.** Both callers
  (`handOffToWebmail`, `deliver`'s `.clientSideNeeded`) go through `handOff`,
  which reads `draftHandoffMode` when it runs, never when the window opened:
  `encryptAndSave` (client custody, enrolled, account address) encrypts and
  signs the draft on this device to the account's own key
  (`ClientEncryptedDraftSaver`) and uploads only `{to, pgpDraft}`;
  `openWithoutSave` (client custody, not enrolled) uploads nothing, opens
  webmail and leaves `isSent` false so the window still guards the message;
  `refuse` (unknown or server custody, blank address) uploads nothing and
  shows an error. The handoff never posts plaintext.
- **Save Draft (⌘S) posts plaintext only when `draftSaveMode` is `plain`.**
  `ComposeViewModel.saveDraft` decides the mode when it runs, from bootstrap's
  raw `hasIdentity`/`protection` (never `PgpKeyCustody`, which reads unknown
  as no identity): `encrypted` (exactly the handoff's `encryptAndSave`) goes
  through `ClientEncryptedDraftSaver`; `plain` (server custody, or no
  identity and no protection) posts the send body through
  `SendEmailUseCase.savePlainDraft`, except with Encrypt ticked, which uploads
  nothing and says why (`encrypt` is the one PGP flag the request carries, so
  the relay refuses such a draft too); `unavailable` (unknown custody,
  client custody unenrolled or without an address) uploads nothing and hides
  the button. No path falls back from encrypted to plain, and a refused plain
  draft (a 409) is shown, never retried another way. Success sets
  `didSaveDraft` and the window closes, because the relay cannot replace a
  draft; failure keeps every field. The lock is checked on entry and again
  before upload, and the button is disabled under Send's conditions plus the
  lock. While it runs, `isSavingDraft` puts the spinner on Save Draft, not Send.
- **The keyless-recipient confirmation copy is contract.** It lives in
  `ComposeViewModel.pickupConfirmationMessage`, and must name every address, say the plaintext
  sits on the server for up to 7 days, and default to Cancel. Every pickup
  link this app can cause is the server-readable kind; softening the wording
  defeats the opt-in.
- **The pickup opt-in is per message and never remembered.** `encrypt`, `sign`
  and `allowPickupFallback` live on the view model and die with the window.
  Do not persist them to `ComposeDraft`, `UserDefaults`, or the keychain.
- **A keyless 409 re-send must reuse the refused `OutgoingEmail`**
  (`PendingPickup.email`), flipping only `allowPickupFallback`. Rebuilding from
  live compose state risks a subtly different message; re-running the preflight
  wastes a round trip on a question the 409 already answered.
- **A reply names the message it answers** (owner Q3 A, Android parity).
  `ComposeDraft.reply`/`replyAll` carry `replyToMessageId`/`replyToMailbox`
  (`Email.serverId`, `folder`) onto `/api/mail/send` only, never a draft save
  or the client-encrypted path, and the relay adds the threading headers. Its
  threading refusals (`RelayMailSource.replyThreadingRefusals`, matched whole:
  another 502 can follow a delivery) sent nothing; compose shows "Send as a
  new conversation?" (`pendingUnthreaded`), default Cancel, and only Send
  anyway re-sends the refused `OutgoingEmail` without the reference, which
  the window then drops for good.
- **The preflight is a lower bound.** `/api/pgp/recipients/check` searches only
  the user's contacts, while the send path also runs WKD and keyserver
  discovery. Word it "no key on file", never "this will be sent in the clear".
- **A relay `warning` on a 200 means the message was sent.** Show it as a
  notice, keep the window open, and leave Send disabled (`isSent`) — a retry
  duplicates the message. Never pattern-match the warning's wording.
- **A send with no trustworthy answer may have gone out**
  (`MailOutcome.mayHaveBeenSent`: timeout, dropped connection, 5xx). Compose
  says to check Sent, sets `sendOutcomeUnknown`, and keeps Send, pickup and
  webmail hand-off disabled; the only way on is the explicit "Not in Sent —
  Send Again" (`sendAgainAfterUncertainOutcome`), which reuses the same
  `idempotencyKey`. Any definite answer mints a new key, so a corrected
  message is never the refused request's duplicate.
- **Entry points own `isSending`, and claim it before their first `await`.**
  `send`, `confirmPickupFallback`, `confirmUnthreadedSend`, `handOffToWebmail` and `saveDraft` set it
  immediately after their `!isSending, !isSent, !didSend` guard; `deliver` and `handOff`
  never touch it (a nested `defer` would clear it early on the handoff path).
  With Encrypt on, the recipient preflight is a live round trip sitting right
  after that guard — claiming the flag any later lets a second ⌘↩ through and
  posts the message twice.
- **The message reader's navigation policy is default-deny.**
  `EmailBodyWebView.navigationPolicy` allows the `about:` load of the message
  itself, routes link taps to `openURL`, and blocks everything else. JS off
  and `loadsSubresources = false` do not cover main-frame navigation — a
  `<meta http-equiv="refresh">` is neither script nor subresource — so an
  allow-by-default branch here silently reopens the remote-content beacon.
  The remote-content block itself is a content rule list (root AGENTS.md);
  build reader pages only through `EmailBodyWebView.makePage`.

## Work Guidance

- About and Support are shared across iOS Settings and the macOS About window.
  macOS exposes one standard About Krotri Mail app-menu item; it does not duplicate
  the surface as a Preferences tab. `AboutView` owns the version, 2026
  Busnes.app copyright, privacy-policy link, embedded MIT license, the
  Acknowledgements link (`AcknowledgementsView`: pushed on iOS, a sheet in
  the macOS About window). There is no tip jar or other purchase (root
  "Release and store readiness"). If one is ever added back, App Review
  reads "donate" as a charitable donation, allowed only for approved
  nonprofits: call it a tip, through In-App Purchase.

- Reuse `ContactSearch` for any contact matching; don't hand-roll a filter.
  `localizedCaseInsensitiveContains` over every contact per keystroke routes
  through ICU collation — prefer the prebuilt folded index.
- Never map a range found in a folded string onto the original: folding isn't
  length-preserving ("ß"→"ss"), so indices misalign or trap. Fold to filter;
  match the original to highlight.
- Validate addresses with `EmailAddress.isValid` (HTML5 grammar, not RFC 5322).

## Platform deviations (compose recipients)

Recorded so they aren't re-litigated as bugs:

- **No arrow-key/Escape navigation on iOS.** `onKeyPress` needs a hardware
  keyboard; the soft keyboard has no arrows. iOS is tap-driven.
- **No backspace-deletes-last-token.** AppKit's field editor consumes
  backspace before `onKeyPress` sees it at any level of the focus chain, even
  with the field empty. The only workaround is a zero-width sentinel in the
  text, which corrupts paste. Tokens come off via their X button. Tab, Return,
  Escape and the arrows *do* arrive.
- **The dropdown highlights nothing by default.** Preselecting row 0 would
  make Return on a fully-typed address insert a different contact.

## Verification

- Unit: `xcodebuild test -scheme "KyPost" -destination 'platform=macOS'`
  (Swift Testing; `ContactSearchTests`, `ComposeRecipientTests`,
  `ThemeTests` (pairs, migration, the status-colour gate),
  `InboxParityTests.swift` for the inbox-list rules and the undo
  window, `OlderMailTests.swift` for older mail, delta overflow and bodies on
  open, `MailIdentityTests.swift` for the (folder, id) key,
  `MailSearchTests.swift` for search, `WideLayoutTests.swift` for the iOS
  stack/split and rail decisions, what a switch keeps, and its Undo rule,
  `SnoozeTests.swift` for snooze presets, requests, the gate and the list,
  `ThemeContrastTests` for WCAG AA, `RemoteContentBlockingTests` for the
  reader's block against real WebKit, `ReaderWindowTests.swift` for pop-out
  rows, reader failures and the Message menu, `ComposeBlankSubjectTests` in
  `ComposeParityTests.swift` for the blank-subject prompt).
- Opening a message on an iPhone: `KyPost UITests/ReaderOpenTests`, under
  `-destination 'platform=iOS Simulator,name=iPhone 17 Pro Max,OS=26.5'`
  (not skipped, unlike the capture runs).
- The Message menu's enablement and ⌫ routing are focus behaviour: check
  them in the running app (main window with and without the preview pane,
  a pop-out, typing ⌫ in the search field).
- Pass `debounceInterval: .zero` to `ComposeViewModel` in tests, and poll for
  the result rather than sleeping a fixed span — the search lands a scheduling
  hop later even at zero, so a fixed sleep goes flaky under load.
- Focus, key routing, overlay z-order, and `FlowLayout` wrapping are not
  unit-testable — drive the app (XCUITest against the `New Email` window
  reaches them) and look at the result.
- Themes and the rail on screen: `KyPost UITests/ThemeCaptureTests`, a
  capture run like `ScreenshotTests` (skips unless `KYPOST_SCREENSHOTS=1`;
  `KYPOST_THEME_ARGS` such as `-theme.pair|keystone-pair|-theme.mode|dark`,
  `KYPOST_ORIENTATION`, `KYPOST_CAPTURE_DIR`). Writes the inbox, Settings →
  Theme and a message.
- The iOS layouts: launch the demo build (`-KyPostDemo`) on an iPad and an
  iPhone simulator, rotate (`xcrun simctl io <udid> screenshot` before and
  after), and look. A foldable's pose cannot be scripted.

## Child DOX Index

None.
