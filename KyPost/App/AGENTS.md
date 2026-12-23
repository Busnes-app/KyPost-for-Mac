# App layer — dependency graph, lifecycle, and the rebuild rule

Scope: `KyPost/App/` — the entry point, delegates, `SingletonGraph`,
`AppEnvironment`, and the pull-polling scheduler.

## The one rule that must not regress

`SingletonGraph.shared` is a **computed alias** into
`AppEnvironment.shared.graph`. Hostile Location Protection swaps the whole
graph at runtime (`AppEnvironment.rebuild`), so:

- **Re-read `SingletonGraph.shared` (or a child) at every use.** Computed
  properties and closure bodies that dereference `.shared` inline are safe.
- **Never capture the graph or one of its children into long-lived state**
  (an `App`-level `@State`, a global, a notification-observer capture list)
  unless that state sits inside a view tree keyed with
  `.id(environment.generation)` — those are torn down and rebuilt on swap.
- Every scene root in `KyPostApp` carries `.id(environment.generation)`.
  A new `WindowGroup`/`Settings` scene must too, plus the
  `lockCover(theme:)` and `protectedFromCapture()` modifiers its siblings
  have.
- `SingletonGraph.shutdown()` must stop any new long-lived task or resource
  a graph child owns (pollers, monitors, auto-refresh loops, and
  `relaySession`, whose delegate-backed `URLSession` holds its delegate and
  connection pool until `invalidateAndCancel()`; it is ephemeral, with no
  cache or cookies — see the root pinning contract). If you add one, add its
  stop call there, or the superseded graph keeps writing to a database the
  app no longer shows — or, worse, keeps relay connections open through the
  Hostile Location Protection swap that was meant to close them.

`KyIdentitySignOnCoordinator` (iOS) is App-level `@State` beside the router
for the same reason: a sign-on spans a trip to KyAuth, during which the lock
tears the pairing sheet down. It holds no graph child and re-reads `.shared`
per use. `onOpenURL` offers `kypost://kyidentity-signon` to it before the
router, and `scenePhase == .active` makes it check for KyAuth's response.

- **The token exchange is gated like any windowless entry point.** While
  `KyIdentitySignOnCoordinator.appIsGated()` (locked, `startupWipeVerdict`
  pending, or `blockedByAbandonedWipe`) the response stays unread in the App
  Group — no ID token in memory, no relay call. `KyPostApp` re-checks on the
  gate clearing, which is how a return that lands on the lock screen
  completes after unlock. The 180 s deadline still applies.
- **`.kyPostSessionReset` clears App-level state.** `performSecurityWipe`
  (first, before any await), `resetAfterFailedUnlock`, and
  `SettingsViewModel.unpair` post it; the coordinator `reset()`s (withdraws
  the request, discards the response, drops a finished link, voids in-flight
  work), the router drops its deferred action and presented routes, and
  `ForwardAttachmentHandoff` drops a forward's held attachments and voids any
  forward still in flight, and `RsvpTracker` ends its RSVP session (which also
  voids any calendar handoff waiting on its confirmation or the permission
  prompt).
  Anything new that erases the pairing posts it, and any new App-level state
  that could present or re-pair observes it (`NotificationObservation`).

`AppEnvironment.eraseHostileLocationDefaults` runs when Hostile Location
Protection turns on and at every launch while it is on (`PushLifecycle.onLaunch`).
A `UserDefaults`-backed store that goes memory-only under the mode erases its
persisted copy there; switching reads to memory does not remove it. Stores that
describe the account (keyword settings, notification and contact cursors
with the contacts' account record, pending contact deletes, verified keys, system-contact links) are built on
`SingletonGraph.hostileMemoryDefaults` (`MemoryOnlyDefaults`) under the mode —
the graph is rebuilt on every switch, so the choice is made once, at
construction. A new account-describing store joins that list and the erase.
`MailCursorStore` and `RecipientPinStore` branch per call instead.

`shutdown()` also **drops** the inbox's held list actions (the undo window),
its older-mail paging state and the rows it shows, voiding any refresh in
flight (`InboxViewModel.forgetAccount`) rather than
sending them: the superseded graph's session is cancelled, and a
rebuild is a Hostile Location Protection switch or a wipe. The lock sites
(`PushLifecycle.onBackground`, the macOS screen-lock observer) instead
**commit** them — on iOS the `didEnterBackgroundNotification` observer in
`installLifecycleObservers` commits first, under a background assertion —
and must do so before `appLockManager.lockAfterGrace()` (a grace period
does not extend the undo window) — see the root "Inbox list actions"
contract.

**Leaving an account is one list, `AccountTeardown`** (a store file kept
under an in-memory session, enrollment vault,
session and pending reports; `PgpSendService`'s cached bootstrap (custody
and the addresses replies leave out; a load in flight is voided); notification
history, pull cursor and every notification still on screen; recipient pins; mail signature; cached mail and cursors; the relay responses and cookies
an older build's `.default` relay session left in `URLCache.shared` and
`HTTPCookieStorage.shared`; the inbox's held actions and rows).
An unpair runs it through `AccountExit` (below), and a
registration that stores a pairing for another `sub` or server over the
current one runs it first (`DeviceRegistrationService.onAccountReplaced`,
wired to `SingletonGraph.makeAccountTeardown`); an unreadable previous
pairing counts as another account. A new account-scoped store adds its clear
there, not at either call site. Held list actions are dropped before the first
`await` (and the inbox cleared again at the end), so an undo deadline passing
mid-teardown sends nothing. `run()` returns false when a step failed: unpair
says so instead of "Pairing removed", and a replacement does not store the new
pairing (the previous one stays, so a retry re-runs the teardown). An
encryption key the vault cannot erase (`destroyReportingFailures`) is a failed
step. An unpair has already dropped the pairing by then, so the next pairing
asks `DeviceRegistrationService.previousKeyRemains`
(`EnrollmentVault.mayHoldKey`: a record, a device key, or a `destroy` that did
not finish; an unreadable Keychain counts as yes, and so does data without an owner,
below) and runs the teardown first.
Another account's pairing is then saved only through `whileNoKeyRemains`, which
checks and saves in one step under the vault's lock: an enrollment that began
behind the teardown has either stored its key, which stops the pairing, or
finds the new pairing and writes nothing.

**An unpair is `AccountExit`, under the wipe's marker.** Order: raise the
epoch (`postSessionReset`), marker, retire the pairing before any network wait,
removal record (or the best-effort deregister of a phone paired by link), `AccountTeardown`,
then the pairing, then the contacts if chosen. Mail goes before the pairing:
without a marker, a removal record that matches the pairing is all that says
an erase is owed. Contacts the person must allow the app to remove are a note,
not a failed step. A replacement (`SingletonGraph.replaceAccount`) uses the same
marker, and deletes the old pairing itself only when it was a sign-in. While an
erase is owed, pairing another account runs the teardown first
(`previousKeyRemains`), or the next launch would run it over the new account.

**Data without an owner is erased, never adopted.** Builds before the marker cleared
the pairing first, so an unpair that was cut off left mail, a signature and pins that
name nobody. `SingletonGraph.holdsUnownedData` finds them, and the exit runs under
`OwedErase.signIn` at launch, before a sign-in starts (`SignInCommit.eraseUnowned`) and
before a pairing (`previousKeyRemains`). A signature or pins alone count only until
`account.ownersChecked` is set: later ones were written by the person using the
unpaired device. A store that would not open is left at launch, because it may hold
contacts the person kept, and goes before the next account. Known limits: a new iPhone
restored from an older version's backup has no pairing, so its signature and pins go; and
a Mac app signed by another team cannot see the pairing at all.

**A phone the server removed** (`eraseRemovedAccount`, called only by `AccountAccess`)
runs the same exit with the contacts, then rebuilds the graph so every open screen,
compose included, closes, and says why once (`removedNotice`).

**The pairing being left is retired, not just outlived.** A replacement keeps
the old pairing readable until the new one is saved, so each teardown step
that moves its own session or epoch (`MailRepository.forgetAccount`,
`PushRepository.clearForUnpair`, `PgpSendService.forgetAccount`) first calls
`SecurePairingStore.retireCurrentPairing`, and work that reaches the relay for
the account (mail requests, notification pulls, re-registration, bootstrap) reads
`loadActivePairing`, which refuses it until another pairing is saved. Capture
the session/epoch *before* loading the pairing, or a request can pair the old
credentials with the new session.

`AppEnvironment.onRebuild` re-runs the launch wiring (`PushLifecycle`)
after a swap; it is nil under tests so no runtime services start there.
It is installed once, from the platform delegate
(`PushLifecycle.installRebuildHandler`), **not** from `onLaunch` — installing
it there made `onLaunch` assign a closure that calls `onLaunch`, reassigning
the property from inside `rebuild` while that same property was being invoked,
and re-ran `requestAuthorization` on every toggle.

`AppEnvironment.shared` never traps on a bad store, and does not delete one
it might still read. A `ModelContainer` that will not open is deleted (and
the contact cursor reset) only when `AppDatabase.openFailureDisposition` says
this build can never read it; otherwise the file is kept and the session runs
in memory. Such a graph has `preservedStoreURL` set, and every
`AccountTeardown` — replacement and Settings → unpair alike, through the
required `erasePreservedStore` argument (`erasePreservedStoreStep`) — erases
the kept file too (`AppDatabase.erasePreservedStore`):
the steps clear only the in-memory copy, and the file would reopen with the
left account's mail. A delete that fails leaves `store.pendingErase` set, and
`makeLaunchGraph` erases the file before opening it (`storeMayOpen`), or runs
in memory if it still cannot. Only an invalid *schema* is fatal. The store holds unsynced
contacts and the rows Apple Contacts cards are linked to, so it is not
disposable (root "The local store"). Every site that deletes the store files
also resets `contactCursorStore`.

**Quitting on macOS** (`applicationShouldTerminate`, `QuitPreparation`) asks
the compose Discard question when any open compose has something to lose
(`OpenComposeRegistry`), then commits held list actions and replies
`.terminateLater` until the relay answers or 10 s pass. Cancelling the quit
leaves held actions undoable.

`AppEnvironment.resetAfterFailedUnlock` is the app lock's only escape hatch,
offered by `UnlockView` once `AppLockManager.shouldOfferReset` is true (and
again while `wipeNotice` says the last wipe was incomplete). It erases rather
than bypasses, and it is `performSecurityWipe` — the same steps, resume marker
and deregister — so the lock comes off only when the wipe reports complete.
Those steps include the pairing and its pin, an older build's desktop session
token, and the legacy shared URL cache and cookies.
Keep it that way: anything that unlocks *without* erasing is a bypass, and a
second, shorter step list is how this path once left the PIN hash, pepper,
counters, tripwire, defaults and exported contacts behind while unlocking.
`makeWipeSteps` / `makeGraphAfterWipe` exist for tests only.

## URL schemes

`KyPost/Info.plist` declares two `CFBundleURLTypes`: `kypost` (`native-pair`
pairing and the iOS KyIdentity return; `desktop-pair` is no longer routed)
and `mailto`, which is what lets
macOS offer KyPost as the default mail app. iOS cannot become the default mail
app without Apple's entitlement, so there a `mailto:` is handled only if
something opens one here. Both arrive through `onOpenURL` →
`NavigationRouter.handleURL`; the mailto parse never touches the pairing
parsers' rules.

## The startup wipe gate

`PushLifecycle.onLaunch` starts `AppEnvironment.enforceWipeAtStartupOnce()`
**first**, and `KyPostApp.rootView` renders `StartupGatePlaceholder` until
`startupWipeVerdict` settles. The check is a gate and has to be used as one:
Android ran the equivalent in a fire-and-forget coroutine under a comment
claiming it ran before anything read cached data, so deleting the app-lock
state to disable the lock got the inbox rendered with every cached message
intact and the wipe landed a few hundred milliseconds later.

- **Once per process.** A wipe rebuilds the graph and a rebuild re-runs
  `onLaunch`; without the guard the app would wipe itself in a loop. Callers at
  once share one check.
- **It finishes the erase that is owed, never less.** `WipeStateStore.owed` says
  which: a full wipe unless both marker copies name the same smaller one. An
  unpair resumes as `AccountExit` and keeps the contacts the person kept; so does a sign-in stopped while
  it was being saved (`OwedErase.signIn`), which also keeps the signature and the recipient pins
  for the same person (`docs/agents/client-contracts.md`). With no
  marker, a removal record for the phone whose pairing is still here
  (`PhoneRemoval.isOwed`) is a full wipe; a record for any other phone erases
  nothing.
- **An unreadable Keychain is not an answer,** whatever the error. The verdict stays
  pending and nothing opens or is erased. `StartupCheckLoop` asks again every two
  seconds, only while the app is in front (on macOS also only with the screen
  unlocked), goes on at activation or screen unlock, and after five failures the
  window says so and offers "Try again".
- **Nothing works before it settles.** `onForeground` waits for it, and pushes,
  background pulls, wake polls and an MFA deny ask `AppEnvironment.mayWork()`. A
  new entry point outside the main window does too.
- `PhoneRemovalRunner` runs `PhoneRemoval` after it, on activation and when the
  network returns. `PhoneRemoval` times its own retries after every run, whoever
  started it. Neither is gated on the app lock.
- `AppEnvironment.performSecurityWipe` reads the pairing **before** the steps
  run (the `pairing` step deletes what the deregister authenticates with; a
  signed-in phone gets its removal record as the first step instead),
  records `wipeNotice` **before** the rebuild (the rebuild replaces the graph a
  notice stored there would live in), and rebuilds last — which is what closes
  the SwiftData file descriptors on the store the wipe unlinked.
- A verdict of `.settled(.incomplete(_, willRetry: false))` blocks the whole
  app behind `ManualRecoveryView`, whose Try Again reruns
  `performSecurityWipe` as a new episode. It is the only way out on macOS:
  deleting the app leaves its container, and the markers, in place. Entry points that never present a window
  guard on `securityWipe.blockedByAbandonedWipe` themselves — currently
  `PushNotificationDispatcher.handleIncoming`, `presentLocally`,
  `presentMfaLocally`, `deliveredRemotePushes`, the KyIdentity sign-on
  (`KyIdentitySignOnCoordinator.appIsGated`), and notification history
  (`NotificationHistoryAccess`), which the macOS Settings scene shows outside
  the main window's recovery screen. macOS pop-out readers, which macOS
  restores at launch outside the main window, check `MailAccessGate`
  (pending verdict or abandoned wipe) before resolving or showing mail
  (`EmailWindowView`, `InboxViewModel.resolveEmail`), and the Message menu
  and a pop-out's ⌫ treat a shut gate like the lock.

`KyPostApp.init` deletes the attachment staging root
(`InboxViewModel.attachmentTempRoot`, decrypted previews included) through
`sweepStaleAttachmentFiles`, before any scene exists. Previews are otherwise
removed only on close, wipe or a Hostile Location Protection toggle, and a
crash skips the close. It lives in `init`, not `onLaunch`, because `onLaunch`
re-runs on every graph rebuild.

`AppLockManager.onWipe` is wired in `onLaunch`. Left unset it fails closed and
reports a wipe that could not run, rather than rejecting the eleventh wrong PIN
exactly like the third.

## iOS lifecycle runs on notifications, not delegate callbacks

The iOS app is scene-based (the SwiftUI lifecycle generates a scene manifest),
and UIKit does not call `applicationDidEnterBackground`,
`applicationWillEnterForeground` or `applicationDidBecomeActive` on the app
delegate in a scene-based app. `AppDelegate.installLifecycleObservers` drives
`PushLifecycle.onBackground` (+ `scheduleBackgroundPull`),
`returnedWithinGrace` and `onForeground` from the matching `UIApplication`
notifications instead. Those fire once per app-level transition however many
scenes are open, and are handled synchronously on the main queue so the lock
engages before the background snapshot. Do not add those delegate methods
back; they are dead code here. `PrivacySnapshotCover` uses the per-scene
`UIScene` notifications because it covers each scene's own window, and lifts
on return only while unlocked (`KyPost/Presentation/AGENTS.md`).

## Lock ordering at launch

`PushLifecycle.onLaunch` wires `credentialGateService.wireAtLaunch()`
**before** any poll, and `onForeground` is gated on
`appLockManager.isLocked` — the deferred sync runs from `onUnlock`.
Reordering these reintroduces either a blank-secret read (gate on) or a
locked-launch poll.

`wireAtLaunch` is also the credential gate's only repair point: the gate
enabled *without* the app lock is a state the running session cannot escape
(its toggle is disabled, and `requestUnlock` returns early once unlocked, so
the in-memory secret can never come back). Settings refuses to create it —
`SecuritySettingsView` authenticates first, then clears the gate *before*
dropping the lock and aborts the whole change if that fails — and a relaunch
resolves it if a partial write ever does.

That repair is driven by `AppLockStore.lockState`, never `lockEnabled`.
`lockEnabled` collapses a Keychain read failure into `false`, which is right
for deciding what to *show* and wrong for deciding to repair: the repair writes
the device secret back into the plain, non-presence-gated item, and one
transient `errSecInteractionNotAllowed` at launch used to trigger it
permanently. Any new caller that acts destructively on this flag uses
`lockState` and fails closed on `.unreadable`. `AppLockManager` decides
whether the app starts locked the same way: `.unreadable` is locked (root
AGENTS.md, "App lock").

`PushLifecycle.runEnrollmentReporter()` restates an enrollment acknowledgement
that did not land, or a Hostile Location Protection teardown. It runs from
`onForeground` and, on macOS, from `applicationDidBecomeActive` — macOS has no
foreground transition, so without it a pending report waits for a relaunch or
an unlock. It is a no-op without a marker, nil when unpaired, and
`EnrollmentReportTrigger` skips it while `appLockManager.isLocked` or
`securityWipe.blockedByAbandonedWipe` (telling the server what key material
this device holds is not a claim to make from a device the app failed to
erase) and while a run is already in flight, so overlapping hooks send once.
A removal marked during a run has its own revision: that run doesn't clear it,
and the trigger starts another one for it.

Background pull is gated on the lock in the `BGTaskScheduler` handler, the
macOS wake observer, and `onForeground`. Each resolves a pending grace-period
deadline (`resolvePendingLock` / `returnedWithinGrace`) before reading
`isLocked`, because a suspended iOS app never ran the timer. On macOS the
screen-unlock notification cancels the deadline only when
`CGSessionCopyCurrentDictionary` confirms the screen is unlocked and the
session is the one on the console, and
`shutdown()` stops the pending-lock timer. `presentLocally`
withholds sender and subject while locked, from the banner *and* its stored
`userInfo`. "Require Unlock to Open" reads as "nobody sees my mail without
authenticating"; a subject line on the lock screen breaks that.

## Pull is also the push-mode heartbeat

The server queues every notification for pull in both delivery modes and never
flips the mode itself (server issue #137 option 1, Android #129), so a device on
a dead relay recovers only by polling. `PullPollingScheduler` runs in both modes
and `PullHeartbeatPolicy.decide` says whether a tick touches the network:

- Pull mode always polls. Anything else (push, or no mode yet) polls only once
  APNs has been quiet for 3 h (a constant), counted from
  `PushSettingsStore.lastPushReceivedAt`, else `lastRegisteredAt`; heartbeat
  polls are then spaced 15 min apart, counted from the later of the last
  successful pull and `lastHeartbeatAttemptAt` (stamped *before* the request,
  so a failing relay is not retried every tick). A pull answer of "push" is
  not "stop".
- `lastRegisteredAt` is set by a new pairing only. Routine re-registration of
  the same account (same `sub` and `srv`) keeps it: it proves the relay
  answers, not that APNs delivers. A same-account pairing with no stamp yet
  (it predates the stamp) gets one, and then
  `DeviceRegistrationService.reconcileExistingPairingPushes` records its
  delivered banners regardless of the stamp, so the next heartbeat does not
  re-alert them.
- **No mail is shown while access is paused or once the account is left**
  (`PushNotificationDispatcher.mayShowMail`): a pause removes delivered mail
  notifications, an exit removes all of them, and one still queued is not added.
  Sign-in requests go on during a pause. A signed-in phone's local mail banner names
  no sender or subject unless the app is in front. The system shows an APNs banner
  itself, as the server wrote it; the server stops sending those when it ends the
  sign-in.
- `lastPushReceivedAt` only moves forward and is fed by every handled APNs
  payload, `willPresent`, and the newest `UNPushNotificationTrigger` banner
  still in Notification Center — the server sends alert pushes, which do not
  wake a suspended iOS app, so the banner is the only evidence. Each tick also
  records those banners' mail into history
  (`PushRepository.reconcileDeliveredPushes`) before pulling, so the heartbeat
  does not alert them a second time — only banners inside the heartbeat
  window and dated after `lastRegisteredAt`, since a push still on its way at an
  unpair is shown after it. A reconcile run is pinned to the session it started under and
  stops when unpair moves it on.
- A heartbeat (and a first pull, cursor 0) drops entries queued more than 6 h
  ago while still advancing the cursor past them; a months-stale cursor would
  otherwise re-alert the whole backlog.
- The wire shape is the server's `{seq,title,body,data,createdAt}` with mail or
  MFA fields inside `data` — `PullNotificationDTO.routed`, MFA first. History
  dedupes by `messageId` as well as `seq`, so mail push already delivered is not
  alerted twice; pulled MFA is never stored and is raised only within the
  server's 5-minute window — measured when the banner is raised, not at tick
  start — as a detail-free tap-to-open banner.
- **Fetch, present, then record** (`PushRepository.fetchPull` /
  `recordPulled` / `commitPull`). History is the record of what was
  presented: an entry is recorded after its banner was raised, and the cursor
  moves only after the whole batch was. A poll cut short in between fetches
  the same entries again; the banner id is `pull-<seq>`, so one raised twice
  replaces itself. `pullOnce` (no presentation) does all three at once.
- `pollNow` is single-flight. The iOS refresh task is armed whenever paired,
  and its `expirationHandler` cancels the poll in flight
  (`cancelInFlightPoll`) and the task's own work.
  `PullPollingScheduler.shutdown` (graph teardown) cancels the poll in flight
  as well as the cadence; backgrounding only stops the cadence. A cancelled
  poll records nothing further and does not move the cursor:
  `PushNotificationDAO.insert` itself refuses a cancelled caller, so an insert
  queued on the actor at shutdown does not land.
- History shows 30 rows (`PushNotificationDAO.historyLimit`). Rows pushed past
  that keep only their message id, seq and time for
  `deliveryIdRetention` (the heartbeat window) and are then deleted; they are
  never listed. The cap is applied at launch and when the history screen
  loads, not only on insert.
- Unpair clears history, the pull cursor and the heartbeat clock
  (`PushRepository.clearForUnpair`), and first moves the repository's
  `session` on. Every write a pull makes — history rows (checked inside the
  DAO actor), cursor, delivery mode, heartbeat stamps — and every banner it
  raises is checked against the session it started under.

## The screenshot demo build

`DemoContent.swift` is `#if DEBUG` in full and inert unless the process is
launched with `-KyPostDemo`. It exists so App Store screenshots can be taken
without photographing the developer's own mail, and without a pairing or a
network. `scripts/capture-screenshots.sh` drives it through
`KyPost UITests/ScreenshotTests`: `ios` (6.9" iPhone → `iOS/`), `ipad` (13"
iPad, preferring iPad Pro 13-inch (M5) → `iPad/`), `macos`, or `all`, plus
`duo-outer` / `duo-inner` (the iPhone Duo simulator, iOS 27.1 runtime →
`iPhone Duo outer/`, 1398 × 2034, or `iPhone Duo inner/`, 2007 × 2853; not
part of `all`). The Duo's fold pose **cannot be scripted**: fold or unfold it
by hand in Xcode's device window, then run the matching platform. The script
prefers a booted Duo, since that is the one whose pose was just set. Every
simulator gets the 9:41 status bar and they share one derived-data build.

Four seams carry it, and each one defaults to the real path:

- `MailRepository(overrideSource:)` — serves `DemoMailSource` and **skips the
  pairing guard in `refreshFolder`**. Without it an unpaired build paints
  the not-paired notice (`PairingInstructions.inbox`) over every shot.
- `PgpSendService.preload(hasIdentity:protection:accountAddress:)` — installs
  a bootstrap answer so compose offers Encrypt/Sign. Nothing in a shipping
  build may decide custody locally; this is the only caller.
- `SettingsViewModel(pairingDisplayOverride:)`, fed by
  `SingletonGraph.pairingDisplayOverride` (`DemoContent.pairingDisplay`) —
  Settings → Connection reads as paired (`kypost.example`,
  `avery.lang@kypost.example`). **Display text only:** the views render
  `pairingDisplay`, while `isPaired`, unpair, Fix Notifications and every
  registration, pull and mail path keep reading `SecurePairingStore`, which
  holds no pairing. Never satisfy a screenshot by storing a pairing, in any
  Keychain, isolated or not.
- `SingletonGraph.isDemo` (init default `launchIsDemo`) — one switch read by
  the stores, the database and photo cache (in-memory, so a demo mailbox never
  lands on disk beside real mail), the mail source, the Contacts adapter, the
  push wiring, and the contact seed in `runStartupMigrationsIfNeeded`.

Rules:

- **Never make the demo switch reachable from the UI or from a Release
  build.** It fabricates mail and asserts a key custody the server never
  confirmed; both are lies if a user can reach them.
- The demo database is in-memory on purpose. Do not "fix" it to persist.
- **The demo graph never touches the real app's state.** It replaces
  whatever defaults, Keychain, gated credential, device-key tag and Contacts
  store it was given with `DemoContent.isolated*` stand-ins and
  `NoopSystemContactStore`, skips APNs registration and the notification
  prompt, and returns from `runStartupMigrationsIfNeeded` after seeding —
  the repairs belong to the real stores. The theme reads
  `SingletonGraph.launchUserDefaults` for the same reason. Anything new that
  persists or reaches the network goes through the graph, or is gated on
  `isDemo` explicitly.
- `-KyPostDemoScreen` is read only together with `-KyPostDemo`.
- `ScreenshotTests.capture` attaches the app's own window or nothing. Never
  add a whole-display fallback on macOS: the display carries other apps.
- `ScreenshotTests` runs one iOS flow on iPhone and iPad. Root tabs go
  through `tab(_:_:)` (iPadOS draws the `TabView` as a floating top bar),
  keyword chips through `keywordChip(_:_:)` (a row's label carries its own
  tags, so a label match can land on a message), and iPad hides its
  half-screen keyboard before the compose shot. The 13-inch iPad splits
  (`ShellLayout`), so after a reading shot the flow goes back only when the
  reader covers the list (`backToListIfCovered`, through `back(_:)`).
- On the folded iPhone Duo, iOS 27 moves the status bar, navigation bar,
  toolbar and tab bar into a system side rail. Its items stay in the app's
  own accessibility tree, but as plain buttons: there is no `tabBars` or
  `navigationBars` element, and back is the `BackButton` identifier. That is
  why `tab(_:_:)` and `back(_:)` fall back to `app.buttons`; query by label
  or identifier, never by bar.
- `-KyPostDemoScreen mfa` exists because MFA approval arrives by push and has
  no navigable route; `pairing-approval` and `pairing-denied` because a
  pending pairing needs a server's 202 (the pairing sheet opens on
  `DemoContent.pairingParams` and shows that state; nothing registers);
  `contacts-sync-on` seeds Settings → Contacts as on (the demo's Contacts
  store refuses access, so Agree cannot get there). Add a case there rather
  than a new launch argument.
- The fixtures are invented. Keep them invented, and keep the addresses on
  `.example` — a screenshot is published, and a real address in one is a
  real person's inbox.

## Crypto capability refresh

`SingletonGraph.enrollmentVault` injects the gated `XWingKeyStore` outside demo
mode. Demo builds never create or read production X-Wing items. Lifecycle
reporters refresh the OpenPGP capability on existing enrolled records as well as
retrying pending acknowledgements; an absent record never invents enrollment.

## Verification

- `xcodebuild test -scheme "KyPost" -destination 'platform=macOS'`
  (`AppEnvironmentTests`, `SecurityTests`, `SecurityWipeTests`,
  `SecurityWipeStepsTests`, `AppLockResetAndHostileTests`,
  `PullHeartbeatTests`, `LaunchSweepTests`, `SchemaMigrationTests` for the
  store-open policy, `DataLossTests` for `QuitPreparation`).
- The rebuild path is exercised end-to-end by toggling Hostile Location
  Protection in Settings → Security on a paired build.

## Child DOX Index

None.
