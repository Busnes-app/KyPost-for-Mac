//
//  SingletonGraph.swift
//  KyPost
//
//  Dependency injection container (spec §Architecture). The app uses `.shared`;
//  tests build their own instance with an in-memory database and scratch
//  UserDefaults suite.
//

import Foundation
import os

@MainActor
final class SingletonGraph {
    /// The current graph. An alias into AppEnvironment so Hostile Location
    /// Protection can swap the graph wholesale — re-read this per use;
    /// never capture it (or a child) into long-lived state outside the
    /// .id(generation)-scoped view trees.
    static var shared: SingletonGraph { AppEnvironment.shared.graph }

    // MARK: - Data

    let database: AppDatabase
    let keychain: KeychainStorage

    // MARK: - Storage

    let appLockStore: AppLockStore
    let hostileLocationProtectionStore: HostileLocationProtectionStore
    let securePairingStore: SecurePairingStore
    let keywordSettingsStore: KeywordSettingsStore
    let notificationCursorStore: NotificationCursorStore
    let contactCursorStore: ContactCursorStore
    let verifiedPgpKeyStore: VerifiedPgpKeyStore
    let contactPendingDeletesStore: ContactPendingDeletesStore
    let contactsSettingsStore: ContactsSettingsStore
    let systemContactsLinkStore: SystemContactsLinkStore
    let systemContactsBaselineStore: SystemContactsBaselineStore
    let pushSettingsStore: PushSettingsStore
    let desktopSessionStore: DesktopSessionStore

    // MARK: - DAOs

    lazy var emailDAO = EmailDAO(modelContainer: database.container)
    lazy var contactDAO = ContactDAO(modelContainer: database.container)
    lazy var pushNotificationDAO = PushNotificationDAO(modelContainer: database.container)

    // MARK: - Networking

    /// TOFU pinning (security-hardening plan, Task 9): enforce the pin stored
    /// for a host, bound to that host — scanned foreign key-exchange URLs
    /// keep default TLS handling. Reads go straight to KeychainStorage
    /// because the delegate runs off the main actor, and a read error throws
    /// so the handshake is refused rather than left to system trust. Nothing
    /// else ever sets a pin here: pairing uses its own connection.
    lazy var pinnedSessionDelegate = PinnedSessionDelegate { [keychain] host in
        try SecurePairingStore.pinnedSpkiHash(in: keychain, forHost: host)
    }
    /// Held rather than captured so `shutdown()` can invalidate it: a
    /// delegate-backed URLSession retains its delegate and its connection pool
    /// until invalidated, so without this a superseded graph would keep live
    /// TLS connections to the relay open — exactly what enabling Hostile
    /// Location Protection is asking us to tear down. Ephemeral, with no
    /// cache and no cookies: relay responses never touch the disk.
    lazy var relaySession = URLSession(
        configuration: PinnedSessionDelegate.relaySessionConfiguration(),
        delegate: pinnedSessionDelegate,
        delegateQueue: nil
    )
    lazy var httpClient = HTTPClient.pinned(session: relaySession, delegate: pinnedSessionDelegate).watched(by: accountAccess)
    /// Asks the server on the session itself, never through `httpClient`, which it can stop.
    lazy var accountAccess: AccountAccess = {
        let access = AccountAccess(
            defaults: userDefaults,
            phone: { [securePairingStore] in securePairingStore.signedInPhone },
            credentials: { [securePairingStore] in
                guard let pairing = (try? securePairingStore.loadActivePairing()) ?? nil, pairing.signIn != nil else { return nil }
                return pairing
            },
            transport: { [relaySession] in try await relaySession.data(for: $0) }
        )
        access.erase = { [weak self] in
            guard let self, AppEnvironment.shared.graph === self else { return }
            await AppEnvironment.shared.eraseRemovedAccount()
        }
        access.onPaused = { [weak self] in
            Task { await self?.pushNotificationDispatcher.removeShownMail() }
        }
        access.onLifted = { NotificationCenter.default.post(name: .kyPostPaired, object: nil) }
        return access
    }()
    lazy var nativeRegistrationClient = NativeRegistrationClient(httpClient: httpClient)
    lazy var pushNotificationClient = PushNotificationClient(httpClient: httpClient)
    lazy var mfaResponseClient = MfaResponseClient(httpClient: httpClient)
    lazy var deregisterClient = DeregisterClient(httpClient: httpClient)
    lazy var contactSyncClient = ContactSyncClient(httpClient: httpClient)
    lazy var pgpQrClient = PgpQrClient(httpClient: httpClient)
    lazy var pgpSendClient = PgpSendClient(httpClient: httpClient)

    // MARK: - Repositories & Use Cases

    lazy var enrollmentVault = EnrollmentVault(
        keychain: keychain, keyTag: enrollmentKeyTag,
        xwingKeys: isDemo ? nil : XWingKeyStore(service: enrollmentKeyTag)
    )

    /// The OpenPGP implementation. One instance, because it is stateless and
    /// every call site must reach the library through this seam.
    lazy var pgpCrypto = GopenPGPCrypto()

    /// Builds a reader for one client-protected message, or nil when unpaired.
    ///
    /// Rebuilt per message rather than cached, for the same reason the
    /// enrollment ceremony is: a re-pair between reads must not be able to
    /// reuse stale credentials.
    func makeEncryptedMessageReader() -> EncryptedMessageReader? {
        guard let pairing = try? securePairingStore.loadPairing() else { return nil }
        return EncryptedMessageReader(
            opener: DeviceVaultOpener(vault: enrollmentVault, inspector: pgpCrypto),
            payloads: PgpPayloadClient(
                httpClient: httpClient,
                serverUrl: pairing.srv,
                auth: RelayAuth(pairing: pairing)
            ),
            crypto: pgpCrypto,
            pins: { [recipientPinStore, pgpCrypto] in recipientPinStore.snapshot(revocation: pgpCrypto) },
            history: recipientPinStore
        )
    }

    /// Builds a client-encrypted sender, or nil when `account` is not the
    /// paired one.
    ///
    /// Per send rather than cached, for the same reason as the reader: a
    /// re-pair between attempts must not reuse stale credentials.
    func makeClientEncryptedSender(accountAddress: String, as account: MailAccount?) -> ClientEncryptedSender? {
        guard let pairing = try? securePairingStore.loadActivePairing(), MailAccount(pairing) == account
        else { return nil }
        let auth = RelayAuth(pairing: pairing)
        return ClientEncryptedSender(
            opener: DeviceVaultOpener(vault: enrollmentVault, inspector: pgpCrypto),
            resolver: RecipientResolveClient(
                httpClient: httpClient, serverUrl: pairing.srv, auth: auth
            ),
            transport: ClientEncryptedSendClient(
                httpClient: httpClient, serverUrl: pairing.srv, auth: auth
            ),
            crypto: pgpCrypto,
            pins: { [recipientPinStore, pgpCrypto] in recipientPinStore.snapshot(revocation: pgpCrypto) },
            accountAddress: accountAddress,
            accountFingerprint: accountFingerprint(of: pairing)
        )
    }

    /// The account's key fingerprint as the server has it now, asked with this
    /// pairing's own credentials. Fetched per send, not read from
    /// `pgpSendService`'s cache: after a key change and a new enrollment the
    /// cache would refuse the right key. The same answer enrollment commits to.
    private func accountFingerprint(of pairing: Pairing) -> @Sendable () async -> String? {
        let client = EnrollmentClient(
            httpClient: httpClient,
            bootstrapClient: pgpSendClient,
            serverUrl: pairing.srv,
            auth: RelayAuth(pairing: pairing)
        )
        return { await client.identityFingerprint() }
    }

    /// Builds a client-encrypted draft saver, or nil when `account` is not the
    /// paired one. Per save, like the sender.
    func makeClientEncryptedDraftSaver(accountAddress: String, as account: MailAccount?) -> ClientEncryptedDraftSaver? {
        guard let pairing = try? securePairingStore.loadActivePairing(), MailAccount(pairing) == account
        else { return nil }
        return ClientEncryptedDraftSaver(
            opener: DeviceVaultOpener(vault: enrollmentVault, inspector: pgpCrypto),
            transport: ClientEncryptedDraftClient(
                httpClient: httpClient, serverUrl: pairing.srv, auth: RelayAuth(pairing: pairing)
            ),
            crypto: pgpCrypto,
            accountAddress: accountAddress,
            accountFingerprint: accountFingerprint(of: pairing)
        )
    }

    /// Builds a ceremony against the current pairing, or nil when unpaired.
    /// Rebuilt per attempt so a re-pair between attempts cannot reuse stale
    /// credentials.
    func makeEnrollmentCeremony(
        onState: @escaping @Sendable (EnrollmentState) -> Void
    ) -> EnrollmentCeremony? {
        guard let pairing = try? securePairingStore.loadPairing(),
              let deviceId = pairing.lastDeviceId, !deviceId.isEmpty
        else { return nil }
        let auth = RelayAuth(pairing: pairing)
        let vault = enrollmentVault
        let hostileStore = hostileLocationProtectionStore
        return EnrollmentCeremony(
            transport: EnrollmentClient(
                httpClient: httpClient,
                bootstrapClient: pgpSendClient,
                serverUrl: pairing.srv,
                auth: auth
            ),
            sealer: makeVaultSealer(for: pairing, deviceId: deviceId),
            deviceId: deviceId,
            hostileLocationEnabled: { hostileStore.enabled },
            hasDeviceCredential: { vault.hasDeviceCredential },
            deferReport: { vault.markReportPending() },
            reportSettled: { vault.clearReportPending() },
            removalWon: {
                Task { @MainActor in
                    // The current graph: Hostile Location Protection rebuilt it.
                    SingletonGraph.shared.oweRemovalReport(for: pairing)
                    PushLifecycle.runEnrollmentReporter()
                }
            },
            onState: onState
        )
    }

    /// Marks "not enrolled" as owed to the server, for the reporter. With the
    /// pairing gone there is no device row to correct. A new enrollment clears
    /// the marker when it stores its key.
    func oweRemovalReport(for pairing: Pairing) {
        guard (try? securePairingStore.loadActiveAccount()) == MailAccount(pairing) else { return }
        enrollmentVault.markTeardownReport()
    }

    /// Stores for `pairing`'s account only while that is the account stored.
    func makeVaultSealer(for pairing: Pairing, deviceId: String) -> VaultSealer {
        let pairingStore = securePairingStore
        return VaultSealer(vault: enrollmentVault, deviceId: deviceId, inspector: pgpCrypto) {
            // Without the device secret, which a lock withholds.
            guard let stored = try? pairingStore.loadAccount() else { return false }
            return stored.sub == pairing.sub && stored.srv == pairing.srv
        }
    }

    /// Restates enrollment to the server when an acknowledgement did not land
    /// or a teardown has not been reported; nil when unpaired, because with no
    /// pairing there is no device row to correct.
    func makeEnrollmentStateReporter() -> EnrollmentStateReporter? {
        guard let pairing = try? securePairingStore.loadPairing() else { return nil }
        let client = EnrollmentClient(
            httpClient: httpClient,
            bootstrapClient: pgpSendClient,
            serverUrl: pairing.srv,
            auth: RelayAuth(pairing: pairing)
        )
        return EnrollmentStateReporter(store: enrollmentVault, refreshCapabilities: true) { report in
            await client.report(report)
        }
    }
    lazy var mailCursorStore = MailCursorStore(
        defaults: userDefaults,
        hostileLocation: hostileLocationProtectionStore
    )
    lazy var mailRepository = MailRepository(
        securePairingStore: securePairingStore,
        emailDAO: emailDAO,
        httpClient: httpClient,
        cursorStore: mailCursorStore,
        overrideSource: demoMailSource
    )

    /// The screenshot build's stand-in relay; nil in every other build.
    private var demoMailSource: (any MailSource)? {
#if DEBUG
        isDemo ? DemoMailSource() : nil
#else
        nil
#endif
    }

    /// What the screenshot build's Settings → Connection shows: a paired
    /// account, as display text only. The demo graph stores no pairing, so
    /// registration, pulls and mail requests still read "not paired"; nil in
    /// every other build.
    var pairingDisplayOverride: PairingDisplay? {
#if DEBUG
        isDemo ? DemoContent.pairingDisplay : nil
#else
        nil
#endif
    }

    /// True only when the DEBUG process was launched with `-KyPostDemo`.
    /// The launch default for `init(isDemo:)`; read `isDemo` on a graph.
    nonisolated static var launchIsDemo: Bool {
#if DEBUG
        DemoContent.isEnabled
#else
        false
#endif
    }

    /// The defaults domain app-level state outside the graph (the theme)
    /// reads, so a demo launch leaves the real one untouched too.
    static var launchUserDefaults: UserDefaults {
#if DEBUG
        launchIsDemo ? DemoContent.isolatedDefaults : .standard
#else
        .standard
#endif
    }

    /// True only for the DEBUG screenshot build's graph. One switch read by
    /// the stores, the database, the mail source, the Contacts adapter, the
    /// push wiring and the startup seed. Never true in a Release build.
    let isDemo: Bool
    private let enrollmentKeyTag: String
    private let gatedCredentialStore: any GatedCredentialStoring
    private let systemContactStoreOverride: (any SystemContactStoring)?
    lazy var keywordRepository = KeywordRepository(settingsStore: keywordSettingsStore)
    lazy var mailSignatureStore = MailSignatureStore(defaults: userDefaults)
    lazy var sendEmailUseCase = SendEmailUseCase(repository: mailRepository)
    lazy var pgpSendService = PgpSendService(
        client: pgpSendClient,
        securePairingStore: securePairingStore
    )
    let contactPhotoCache: ContactPhotoCache
    lazy var systemContactGroupLinkStore = SystemContactGroupLinkStore(defaults: userDefaults)
    lazy var systemContactsExporter: SystemContactsExporter = {
        // The demo graph never reaches the real address book, whatever was
        // injected: its contacts are fabricated and its links are not the
        // app's.
        let store: any SystemContactStoring = isDemo
            ? NoopSystemContactStore()
            : (systemContactStoreOverride ?? LiveSystemContactStore())
        return SystemContactsExporter(
            store: store,
            linkStore: systemContactsLinkStore,
            baselineStore: systemContactsBaselineStore,
            settings: contactsSettingsStore,
            currentRelay: { [securePairingStore] in
                (try? securePairingStore.loadPairing()).map { ContactSyncRelay(srv: $0.srv) }
            },
            contactDAO: contactDAO,
            photoCache: contactPhotoCache,
            groupLinker: SystemContactGroupLinker(
                store: store,
                linkStore: systemContactGroupLinkStore
            ),
            groupDAO: groupDAO
        )
    }()
    lazy var systemContactsChangeMonitor = SystemContactsChangeMonitor(
        exporter: systemContactsExporter,
        repository: contactSyncRepository
    )
    lazy var contactSyncRepository = ContactSyncRepository(
        client: contactSyncClient,
        contactDAO: contactDAO,
        cursorStore: contactCursorStore,
        pendingDeletesStore: contactPendingDeletesStore,
        securePairingStore: securePairingStore,
        systemContactsExporter: systemContactsExporter,
        photoCache: contactPhotoCache,
        verifiedKeyStore: verifiedPgpKeyStore,
        groupsClient: groupsSyncClient,
        groupDAO: groupDAO,
        recipientPins: recipientPinStore,
        keyRevocation: pgpCrypto
    )
    lazy var recipientPinStore = RecipientPinStore(
        defaults: userDefaults,
        hostileLocation: hostileLocationProtectionStore
    )
    lazy var groupsSyncClient = GroupsSyncClient(httpClient: httpClient)
    lazy var groupDAO = GroupDAO(modelContainer: database.container)
    lazy var pushRepository = PushRepository(
        dao: pushNotificationDAO,
        cursorStore: notificationCursorStore,
        client: pushNotificationClient,
        securePairingStore: securePairingStore,
        pushSettingsStore: pushSettingsStore
    )
    lazy var approveMfaChallengeUseCase = ApproveMfaChallengeUseCase(
        client: mfaResponseClient,
        securePairingStore: securePairingStore
    )
    lazy var deregisterDeviceUseCase = DeregisterDeviceUseCase(
        client: deregisterClient,
        securePairingStore: securePairingStore
    )
    lazy var deviceRegistrationService: DeviceRegistrationService = {
        let service = DeviceRegistrationService(
            client: nativeRegistrationClient,
            securePairingStore: securePairingStore,
            pushSettingsStore: pushSettingsStore,
            // Each pairing gets its own session and delegate; its pin never
            // reaches `relaySession`.
            makePairingConnection: { host, pin in RelayPairingConnection(host: host, pin: pin) }
        )
        // A pairing from before the heartbeat's registration stamp: record
        // the banners it already delivered before the heartbeat can re-pull.
        service.reconcileExistingPairingPushes = { [weak self] in
            await self?.pullPollingScheduler.reconcileDeliveredPushesForExistingPairing()
        }
        // Pairing another account over this one erases what the previous
        // account left here, exactly as an unpair does. Weak: the graph owns
        // the service.
        service.onAccountReplaced = { [weak self] next in
            // The kept contacts are the account being left's; the next sync
            // asks before uploading them to the new one (owner Q1).
            self?.contactSyncRepository.recordAccountIfUnknown()
            return await self?.replaceAccount(with: next) ?? false
        }
        service.willSaveAgain = { [mailSignatureStore] in mailSignatureStore.keptFor = $0 }
        // An erase still owed would run at the next launch, over the new account: finish it first.
        service.previousKeyRemains = { [weak self] in
            guard let self else { return true }
            // So does what a sign-in that stopped halfway kept for its person, and data nobody is named for.
            if enrollmentVault.mayHoldKey || securityWipe.owedErase != nil || mailSignatureStore.keptFor != nil { return true }
            return (try? await holdsUnownedData()) ?? true
        }
        service.whileNoKeyRemains = { [weak self] save in
            try self?.enrollmentVault.whileNoKeyRemains(save) ?? false
        }
        return service
    }()

    // MARK: - Notifications

    lazy var pushNotificationDispatcher = PushNotificationDispatcher(
        pushRepository: pushRepository,
        approveMfaChallenge: approveMfaChallengeUseCase,
        pushSettingsStore: pushSettingsStore,
        mayShowMail: { [weak self] in
            guard let self, accountAccess.pause == nil else { return false }
            return ((try? securePairingStore.loadActiveAccount()) ?? nil) != nil
        },
        isSignedInPhone: { [securePairingStore] in securePairingStore.signedInPhone != nil }
    )
    lazy var pullPollingScheduler: PullPollingScheduler = {
        let dispatcher = pushNotificationDispatcher
        return PullPollingScheduler(
            pushRepository: pushRepository,
            pushSettingsStore: pushSettingsStore,
            dispatcher: dispatcher,
            deliveredPushes: { await dispatcher.deliveredRemotePushes() }
        )
    }()

    // MARK: - View Models (shared so menu commands and views stay in sync)

    lazy var inboxViewModel = InboxViewModel(
        mailRepository: mailRepository,
        keywordRepository: keywordRepository,
        windowGate: { MailAccessGate.isOpen() }
    )
    lazy var contactsViewModel = ContactsViewModel(repository: contactSyncRepository, settingsStore: contactsSettingsStore)

    // MARK: - Security

    lazy var wipeStateStore = WipeStateStore(defaults: userDefaults, keychain: keychain)
    lazy var securityWipe = SecurityWipe(state: wipeStateStore)
    lazy var phoneRemoval = PhoneRemoval(
        store: PhoneRemovalStore(items: keychain.sibling("phoneRemoval", accessible: .whenUnlocked)),
        gated: gatedCredentialStore,
        transport: HTTPClient.streamTransport(session: relaySession)
    )

    lazy var appLockManager = AppLockManager(store: appLockStore)
    lazy var credentialGateService = CredentialGateService(
        appLockStore: appLockStore,
        securePairingStore: securePairingStore,
        gatedStore: gatedCredentialStore,
        lockManager: appLockManager,
        isNeededToRemove: { [weak self] in self?.phoneRemoval.needsGatedSecret($0) ?? false }
    )

    /// The account teardown over this graph's stores, for a pairing that
    /// replaces the account (unpair builds the same list from its own).
    /// Set by `AppEnvironment` when this graph runs in memory over a store
    /// file it kept but could not open: that file. Leaving the account then
    /// erases it too, or it would reopen with the left account's data.
    var preservedStoreURL: URL?

    /// The `AccountTeardown` step for `preservedStoreURL`, nil without one.
    /// Every teardown takes it — the replacement path here and Settings →
    /// unpair (`SettingsViewModel`) — and it is a required argument there,
    /// so a new call site cannot leave it out silently.
    var erasePreservedStoreStep: (() -> Bool)? {
        guard let url = preservedStoreURL else { return nil }
        let defaults = userDefaults
        return { AppDatabase.erasePreservedStore(defaults: defaults, at: url) }
    }

    func makeAccountTeardown() -> AccountTeardown {
        AccountTeardown(
            erasePreservedStore: erasePreservedStoreStep,
            enrollmentVault: enrollmentVault,
            pushRepository: pushRepository,
            recipientPinStore: recipientPinStore,
            mailSignatureStore: mailSignatureStore,
            mailRepository: mailRepository,
            pgpSendService: pgpSendService,
            forgetInbox: { [weak self] in self?.inboxViewModel.forgetAccount() }
        )
    }

    func makeAccountExit() -> AccountExit {
        AccountExit(
            securityWipe: securityWipe,
            phoneRemoval: phoneRemoval,
            securePairingStore: securePairingStore,
            desktopSessionStore: desktopSessionStore,
            teardown: makeAccountTeardown(),
            contactSyncRepository: contactSyncRepository,
            deregister: { [deregisterDeviceUseCase] in _ = await deregisterDeviceUseCase() }
        )
    }

    func makeSignInCommit() -> SignInCommit {
        SignInCommit(
            wipeState: wipeStateStore,
            phoneRemoval: phoneRemoval,
            securePairingStore: securePairingStore,
            enrollmentVault: enrollmentVault,
            gated: gatedCredentialStore,
            signature: mailSignatureStore,
            recipientPins: recipientPinStore,
            isGateOn: { [credentialGateService] in credentialGateService.isEnabled },
            exit: makeAccountExit,
            holdsUnownedData: { [weak self] in try await self?.holdsUnownedData() ?? true }
        )
    }

    /// Set once this build has seen to what an earlier one left. Every erase of this build has a marker, so from then
    /// on a signature or a verified key on an unpaired device was put there by the person using it.
    static let ownersCheckedKey = "account.ownersChecked"

    /// Whether an account's data is here with no pairing to say whose it is. An older build's unpair cleared the pairing
    /// first and had no marker, so one that was cut off left this. Not the contacts: they have an owner of their own
    /// (`ContactSyncRepository`), and what `MailSignatureStore.keptFor` names waits for that person.
    /// Throws when the Keychain does not answer; a store that cannot be read counts as data. The launch check passes
    /// `countingKeptStore: false`: a store it could not open may hold the contacts the person kept, so that one goes
    /// only when somebody is about to be paired or signed in.
    func holdsUnownedData(countingKeptStore: Bool = true) async throws -> Bool {
        guard !isDemo, try securePairingStore.storedSignIn() == .none else { return false }
        // A store this session could not open would come back under the next account.
        if countingKeptStore && preservedStoreURL != nil || enrollmentVault.mayHoldKey { return true }
        if (try? await emailDAO.hasAnyRows()) ?? true { return true }
        if (try? await pushNotificationDAO.hasAnyRows()) ?? true { return true }
        guard !userDefaults.bool(forKey: Self.ownersCheckedKey), mailSignatureStore.keptFor == nil else { return false }
        return !mailSignatureStore.signature.isEmpty || recipientPinStore.holdsAnything
    }

    /// The teardown before another account's pairing is saved over this one, under the marker an unpair uses. A
    /// signed-in phone's pairing goes too, once the record for the server is written; one paired by QR stays
    /// until the new one replaces it, so a failed pairing can be tried again.
    /// What is kept here for the very person now pairing stays.
    private func replaceAccount(with next: MailAccount) async -> Bool {
        let isTheirs = mailSignatureStore.keptFor == next
        var teardown = makeAccountTeardown()
        teardown.keepsWhatOnlyThisPhoneHas = isTheirs
        let record = AccountExit.removalRecord(securePairingStore)
        var steps = [
            WipeStep("phoneRemoval") { [phoneRemoval] in
                if let record { phoneRemoval.remember(record) }
            },
            WipeStep(AccountExit.Step.account) { [teardown] in
                guard await teardown.run() else {
                    throw WipeStepFailure("some of the account's data is still here")
                }
            },
        ]
        if record != nil {
            steps.append(WipeStep(AccountExit.Step.pairing) { [securePairingStore] in try securePairingStore.clear() })
        }
        let result = await securityWipe.run(steps: steps, owed: isTheirs ? .signIn : .unpair)
        if record != nil { Task { [phoneRemoval] in await phoneRemoval.run() } }
        return result == .complete
    }

    // MARK: - Lifecycle

    /// Stops every long-lived task this graph owns, so a superseded graph
    /// can't keep polling or writing to its database after
    /// AppEnvironment.rebuild swaps it out. Touching the lazy vars may
    /// construct them first — harmless, a freshly built scheduler/monitor
    /// stops as a no-op.
    func shutdown() {
        pullPollingScheduler.shutdown()
        systemContactsChangeMonitor.stop()
        inboxViewModel.stopAutoRefresh()
        phoneRemoval.stop()
        // A pending grace-period lock owns a timer; a superseded graph's must
        // not fire into the replacement's session.
        appLockManager.shutdown()
        // Dropped, not sent: the session below is about to be cancelled, and
        // the rebuild is a Hostile Location Protection switch or a wipe — in
        // neither should a superseded graph act on the account. The mail stays
        // where it was, which is the safe direction.
        inboxViewModel.forgetAccount()
        // Drops in-flight requests, the connection pool, and the session's
        // strong reference to its delegate. Not `finishTasksAndInvalidate`:
        // a superseded graph's requests write to a database that is going
        // away, and the Hostile Location Protection case wants them gone now.
        relaySession.invalidateAndCancel()
        // Pairing attempts have their own sessions, which the line above does
        // not reach; a superseded graph must not store a pairing.
        deviceRegistrationService.cancelAll()
    }

    // MARK: - Startup migrations

    private static let legacyContactFieldsMigratedKey = "contacts.legacyFieldsMigrated"
    private static let reconciliationRepairKey = "contacts.reconciliationRepair.v1"
    static let systemImportDupeRepairKey = "contacts.systemImportDupeRepair.v1"
    private static let legacyImportStampKey = "contacts.legacyImportStamp.v1"
    /// Exposed so the security wipe can sweep the same domain the
    /// UserDefaults-backed stores were built against — the app's in production,
    /// a scratch suite in tests.
    let userDefaults: UserDefaults

    /// Where the account-describing stores keep their values under Hostile
    /// Location Protection (nil when the mode is off). The graph is rebuilt
    /// when the mode flips, so this is fixed for a graph's lifetime.
    let hostileMemoryDefaults: MemoryOnlyDefaults?

    /// One-time data backfills after schema migrations (the V1→V2 legacy
    /// email/phone → arrays copy, the V9 email sort-date backfill, and the
    /// cleanup of rows duplicated by the old order-based reconciler). Safe to
    /// call every launch.
    func runStartupMigrationsIfNeeded() async {
#if DEBUG
        if isDemo {
            await DemoContent.seedContacts(into: contactDAO)
            // Settings → Contacts reading "On", for its screenshot: the
            // demo's Contacts store refuses access, so Agree cannot get
            // there. The demo graph holds no pairing, so the exporter never
            // finds consent for it and nothing syncs.
            if DemoContent.requestedScreen == "contacts-sync-on" {
                contactsSettingsStore.exportToSystemContactsEnabled = true
                contactsSettingsStore.recordSyncConsent(
                    for: ContactSyncRelay(srv: "https://\(DemoContent.pairingDisplay.serverHost)")
                )
            }
            // Compose asks the relay who holds the account's key before it
            // offers Encrypt/Sign. The demo account is server-custody.
            pgpSendService.preload(
                hasIdentity: true,
                protection: pgpProtectionServer,
                accountAddress: DemoContent.accountAddress
            )
            // The repairs below are for real stores; marking them done
            // against demo data would skip them on the real database.
            return
        }
#endif
        do {
            try await emailDAO.backfillSortDates()
        } catch {
            Log.sync.error("Email sort-date backfill failed: \(error.localizedDescription)")
        }
        if !userDefaults.bool(forKey: Self.legacyContactFieldsMigratedKey) {
            do {
                try await contactDAO.migrateLegacyFields()
                userDefaults.set(true, forKey: Self.legacyContactFieldsMigratedKey)
            } catch {
                Log.sync.error("Contact legacy-field backfill failed: \(error.localizedDescription)")
            }
        }
        if !userDefaults.bool(forKey: Self.reconciliationRepairKey) {
            do {
                try await contactDAO.repairReconciliationArtifacts()
                userDefaults.set(true, forKey: Self.reconciliationRepairKey)
            } catch {
                Log.sync.error("Contact reconciliation repair failed: \(error.localizedDescription)")
            }
        }
        // Before the repair below, which forgets every link: they are the
        // only record of which unsent contacts were imports.
        if !userDefaults.bool(forKey: Self.legacyImportStampKey) {
            do {
                try await systemContactsExporter.stampLegacyImports()
                userDefaults.set(true, forKey: Self.legacyImportStampKey)
            } catch {
                Log.sync.error("Legacy import stamp failed: \(error.localizedDescription)")
            }
        }
        if !userDefaults.bool(forKey: Self.systemImportDupeRepairKey) {
            do {
                let removed = try await contactDAO.repairImportedDuplicates()
                // The links and baseline reference drifted card identifiers;
                // forgetting both makes the next reconcile recapture the
                // baseline and re-adopt cards by identity instead of
                // re-importing or deleting anything.
                systemContactsLinkStore.clear()
                systemContactsBaselineStore.clear()
                userDefaults.set(true, forKey: Self.systemImportDupeRepairKey)
                if removed > 0 {
                    Log.sync.info("Removed \(removed) duplicate imported contacts")
                }
            } catch {
                Log.sync.error("Contact import-dupe repair failed: \(error.localizedDescription)")
            }
        }
        // Every launch, not once: the cap applies to history written before
        // it existed, and to a store that has received nothing since.
        do {
            try await pushRepository.pruneHistory()
        } catch {
            Log.push.error("Notification history prune failed: \(error.localizedDescription)")
        }
    }

    /// `isDemo` replaces `userDefaults`, `keychain`, the gated credential,
    /// the device key and the Contacts adapter with isolated stand-ins
    /// (DemoContent), ignoring what was passed: the demo build must never
    /// read or modify the real pairing, settings or credentials. Release
    /// builds ignore `isDemo` entirely.
    init(
        userDefaults: UserDefaults = .standard,
        keychain: KeychainStorage = KeychainStorage(),
        database: AppDatabase? = nil,
        isDemo: Bool = SingletonGraph.launchIsDemo,
        systemContactStore: (any SystemContactStoring)? = nil,
        gatedStore: any GatedCredentialStoring = GatedCredentialStore()
    ) throws {
        var userDefaults = userDefaults
        var keychain = keychain
        var gatedStore = gatedStore
        var keyTag = EnrollmentVault.defaultKeyTag
#if DEBUG
        self.isDemo = isDemo
        if isDemo {
            userDefaults = DemoContent.isolatedDefaults
            keychain = DemoContent.isolatedKeychain
            gatedStore = DemoContent.isolatedGatedStore
            keyTag = DemoContent.isolatedVaultKeyTag
        }
#else
        self.isDemo = false
#endif
        gatedCredentialStore = gatedStore
        enrollmentKeyTag = keyTag
        systemContactStoreOverride = systemContactStore

        self.userDefaults = userDefaults
        hostileLocationProtectionStore = HostileLocationProtectionStore(defaults: userDefaults)
        let hostileLocation = hostileLocationProtectionStore.enabled

        // Hostile Location Protection keeps the whole cache in memory; the
        // screenshot build does too, so a demo mailbox never lands on disk
        // beside — or on top of — real mail.
        let inMemory = hostileLocation || self.isDemo
        self.database = try database ?? AppDatabase(inMemory: inMemory)
        contactPhotoCache = ContactPhotoCache(inMemory: inMemory)
        if !self.database.isInMemory {
            do {
                try AppDatabase.excludeStoreFromBackup()
            } catch {
                Log.storage.error("Could not exclude the store from backup: \(error.localizedDescription)")
            }
        }
        self.keychain = keychain
        appLockStore = AppLockStore(keychain: keychain, defaults: userDefaults)
        securePairingStore = SecurePairingStore(keychain: keychain)
        // What these stores hold describes the user's mail and contacts —
        // labels, which contacts exist and which keys were verified, cursor
        // positions, the cards exported to Contacts — so under Hostile Location
        // Protection they write nowhere but memory. Their persisted copies are
        // erased by `AppEnvironment.eraseHostileLocationDefaults`.
        hostileMemoryDefaults = hostileLocation ? MemoryOnlyDefaults() : nil
        let accountDefaults: UserDefaults = hostileMemoryDefaults ?? userDefaults
        keywordSettingsStore = KeywordSettingsStore(defaults: accountDefaults)
        notificationCursorStore = NotificationCursorStore(defaults: accountDefaults)
        contactCursorStore = ContactCursorStore(defaults: accountDefaults)
        contactPendingDeletesStore = ContactPendingDeletesStore(defaults: accountDefaults)
        verifiedPgpKeyStore = VerifiedPgpKeyStore(defaults: accountDefaults)
        contactsSettingsStore = ContactsSettingsStore(defaults: userDefaults)
        systemContactsLinkStore = SystemContactsLinkStore(defaults: accountDefaults)
        systemContactsBaselineStore = SystemContactsBaselineStore(defaults: userDefaults)
        pushSettingsStore = PushSettingsStore(defaults: userDefaults)
        desktopSessionStore = DesktopSessionStore(keychain: keychain)
    }
}
