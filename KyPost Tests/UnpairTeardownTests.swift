//
//  UnpairTeardownTests.swift
//  KyPost Tests
//
//  Unpairing is a session boundary for the OpenPGP key, not only for the
//  pairing credential.
//

import Foundation
import LocalAuthentication
import Observation
import SwiftData
import Testing
@testable import KyPost

@MainActor
@Suite struct UnpairTeardownTests {
    private func makeGraph() throws -> SingletonGraph {
        try SingletonGraph(
            userDefaults: UserDefaults(suiteName: "tests.\(UUID().uuidString)")!,
            keychain: KeychainStorage(service: "org.kysecurity.mail.tests.\(UUID().uuidString)"),
            database: AppDatabase(inMemory: true)
        )
    }

    /// Storing seals to the device key, which a test host has none of: the
    /// graph's vault gets the fake one, on the graph's own Keychain and a
    /// throwaway tag (destroy deletes the key by tag).
    private func useFakeDeviceKey(_ graph: SingletonGraph, keychain: (any SecureItemStoring)? = nil) {
        graph.enrollmentVault = EnrollmentVault(
            keychain: keychain ?? graph.keychain,
            keyTag: "org.kysecurity.mail.tests.\(UUID().uuidString)",
            sealing: FakeKeySealing(),
            presence: PresenceContext()
        )
    }

    /// Built on a mock contact store rather than `graph.systemContactsExporter`,
    /// whose live store reads the real Contacts database of whoever runs the
    /// suite.
    private func makeViewModel(
        _ graph: SingletonGraph,
        legacyHTTPCache: URLCache = .shared
    ) -> SettingsViewModel {
        let store = MockSystemContactStore()
        let exporter = SystemContactsExporter(
            store: store,
            linkStore: graph.systemContactsLinkStore,
            baselineStore: graph.systemContactsBaselineStore,
            settings: graph.contactsSettingsStore,
            currentRelay: {
                (try? graph.securePairingStore.loadPairing()).map { ContactSyncRelay(srv: $0.srv) }
            },
            contactDAO: graph.contactDAO,
            photoCache: graph.contactPhotoCache,
            groupLinker: SystemContactGroupLinker(
                store: store,
                linkStore: graph.systemContactGroupLinkStore
            ),
            groupDAO: graph.groupDAO
        )
        return SettingsViewModel(
            securePairingStore: graph.securePairingStore,
            pushSettingsStore: graph.pushSettingsStore,
            desktopSessionStore: graph.desktopSessionStore,
            mailRepository: graph.mailRepository,
            keywordRepository: graph.keywordRepository,
            contactsSettingsStore: graph.contactsSettingsStore,
            systemContactsExporter: exporter,
            deviceRegistrationService: graph.deviceRegistrationService,
            deregisterDeviceUseCase: graph.deregisterDeviceUseCase,
            pushNotificationDispatcher: graph.pushNotificationDispatcher,
            erasePreservedStore: graph.erasePreservedStoreStep,
            securityWipe: graph.securityWipe,
            phoneRemoval: graph.phoneRemoval,
            enrollmentVault: graph.enrollmentVault,
            pushRepository: graph.pushRepository,
            mailSignatureStore: graph.mailSignatureStore,
            pgpSendService: graph.pgpSendService,
            legacyHTTPCache: legacyHTTPCache
        )
    }

    /// A session running in memory over a store it kept (a recoverable open
    /// failure) clears only the in-memory copy on unpair. The kept file holds
    /// the account's mail and must not reopen under the next pairing.
    @Test func unpairingErasesAStoreKeptUnderAnInMemorySession() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "kypost-unpair-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "store.sqlite")
        _ = try {
            let kept = try AppDatabase(url: url)
            let context = ModelContext(kept.container)
            context.insert(EmailEntity(from: Email(
                serverId: "a-1", folder: "INBOX", senderName: "A", senderEmail: "a@x",
                subject: "Account A's mail", body: "A's body", keywords: [],
                receivedAt: Date(), read: false, starred: false
            )))
            try context.save()
        }()

        let graph = try makeGraph()
        graph.preservedStoreURL = url
        await makeViewModel(graph).unpair()

        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(AppDatabase.storeMayOpen(defaults: graph.userDefaults, at: url))
        let reopened = try AppDatabase(url: url)
        #expect(try ModelContext(reopened.container).fetch(FetchDescriptor<EmailEntity>()).isEmpty)
    }

    /// Bootstrap's custody is the account's: left cached, the next account's
    /// drafts would take the save path chosen for this one.
    @Test func unpairingForgetsTheCachedKeyCustody() async throws {
        let graph = try makeGraph()
        graph.pgpSendService.preload(hasIdentity: true, protection: "server", accountAddress: "a@x")
        #expect(graph.pgpSendService.custody != nil)

        await makeViewModel(graph).unpair()

        #expect(graph.pgpSendService.custody == nil)
        #expect(graph.pgpSendService.accountAddresses.isEmpty)
    }

    /// The envelope is the account's private key sealed to *this* Mac. Left
    /// behind, it outlives the pairing that authorised putting it here — on a
    /// machine the account no longer knows about, so no revocation reaches it.
    @Test func unpairingDestroysTheSealedEnvelope() async throws {
        let graph = try makeGraph()
        useFakeDeviceKey(graph)
        try graph.enrollmentVault.store(
            privateKey: Data("-----BEGIN PGP PRIVATE KEY BLOCK-----".utf8),
            identityFingerprint: "AABBCCDDEEFF00112233445566778899AABBCCDD"
        )
        #expect(graph.enrollmentVault.isEnrolled)

        await makeViewModel(graph).unpair()
        #expect(!graph.enrollmentVault.isEnrolled)
    }

    /// Desktop pairing is gone, but a session token an older build stored is
    /// still this account's credential and goes with the pairing — as do the
    /// pin and any relay response an older `.default` session cached. The
    /// response goes in a cache of the test's own: one stored in
    /// `URLCache.shared` from this process can outlast the purge.
    @Test func unpairingErasesLegacyDesktopSessionPinAndCache() async throws {
        let graph = try makeGraph()
        // No device secret: the deregister call skips the network.
        try graph.securePairingStore.savePairing(Pairing(
            sub: "u1", deviceSecret: "", srv: server, registrationUrl: nil,
            pairingToken: "pt", lastDeviceId: nil, pairedAt: Date()
        ), pinnedSpkiHash: "hash-a")
        for key in DesktopSessionStore.legacyKeys {
            try graph.keychain.set("old", forKey: key)
        }
        let url = URL(string: "\(server)/api/inbox")!
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        let cache = URLCache(memoryCapacity: 1 << 20, diskCapacity: 0, directory: nil)
        cache.storeCachedResponse(
            CachedURLResponse(response: response, data: Data("mail".utf8)),
            for: URLRequest(url: url)
        )
        #expect(cache.cachedResponse(for: URLRequest(url: url)) != nil)

        await makeViewModel(graph, legacyHTTPCache: cache).unpair()

        for key in DesktopSessionStore.legacyKeys {
            #expect(try graph.keychain.string(forKey: key) == nil)
        }
        #expect(try graph.securePairingStore.pinnedSpkiHash(forHost: "relay.example.com") == nil)
        #expect(cache.cachedResponse(for: URLRequest(url: url)) == nil)
    }

    /// Destroying the sealed blob while an unsealed copy sits in this process
    /// would be theatre — the plaintext key is the thing that matters.
    @Test func unpairingDropsTheUnsealedCopyToo() async throws {
        let graph = try makeGraph()
        EnrollmentSession.shared.put(armoredKey: "-----BEGIN PGP PRIVATE KEY BLOCK-----")
        #expect(EnrollmentSession.shared.isHeld)

        await makeViewModel(graph).unpair()
        #expect(!EnrollmentSession.shared.isHeld)
    }

    /// Notification history is the account's sender and subject lines; the
    /// pull cursor is a position in that account's queue.
    @Test func unpairingClearsNotificationHistoryAndTheCursor() async throws {
        let graph = try makeGraph()
        try await graph.pushRepository.recordPushArrival(
            MailPushPayload(messageId: "m-1", senderName: "Ada", emailSubject: "Hi", keywords: [])
        )
        graph.notificationCursorStore.advance(to: 9)

        await makeViewModel(graph).unpair()
        #expect(try await graph.pushRepository.history().isEmpty)
        #expect(graph.notificationCursorStore.lastCursor == 0)
    }

    /// The signature is the unpaired account's. Cleared through the injected
    /// store, so an isolated graph's teardown never reaches another graph's
    /// defaults (here, a second graph standing in for the shared one).
    @Test func unpairingClearsOnlyTheInjectedSignature() async throws {
        let graph = try makeGraph()
        let other = try makeGraph()
        graph.mailSignatureStore.save(MailSignatureSettings(isOn: true, text: "Ada"))
        other.mailSignatureStore.save(MailSignatureSettings(isOn: true, text: "Grace"))

        await makeViewModel(graph).unpair()
        #expect(graph.mailSignatureStore.signature.isEmpty)
        #expect(other.mailSignatureStore.signature == "Grace")
    }

    /// The account's mail: window rows, mail paged in from before the window
    /// (which no refresh prunes), cached bodies, and the cursors.
    @Test func unpairingErasesCachedMailAndCursors() async throws {
        let graph = try makeGraph()
        try await seedMail(graph)

        await makeViewModel(graph).unpair()

        #expect(try await graph.emailDAO.getFolder(folder: "INBOX").isEmpty)
        #expect(graph.mailCursorStore.cursor(pairingId: "u1", folder: "INBOX") == "")
    }

    /// Pairing another account without an unpair erases the same.
    @Test func pairingAnotherAccountErasesCachedMail() async throws {
        let graph = try makeGraph()
        try await seedMail(graph)

        #expect(await graph.deviceRegistrationService.onAccountReplaced?(MailAccount(sub: "someone else", srv: server)) == true)

        #expect(try await graph.emailDAO.getFolder(folder: "INBOX").isEmpty)
        #expect(graph.mailCursorStore.cursor(pairingId: "u1", folder: "INBOX") == "")
    }

    /// Pairing again after an unpair redraws Settings. The pairing is in the
    /// Keychain, which Observation cannot see, so Settings showed "Not paired"
    /// and Pair Device until a relaunch.
    @Test func aNewPairingRedrawsSettings() async throws {
        let graph = try makeGraph()
        let viewModel = makeViewModel(graph)
        #expect(viewModel.pairingDisplay == nil)

        nonisolated(unsafe) var redrawn = false
        withObservationTracking {
            _ = viewModel.pairingDisplay
            _ = viewModel.isPaired
        } onChange: {
            redrawn = true
        }
        try graph.securePairingStore.savePairing(Pairing(
            sub: "u1", deviceSecret: "", srv: server, registrationUrl: nil,
            pairingToken: "pt", lastDeviceId: "d1", pairedAt: Date()
        ), pinnedSpkiHash: "hash-a")
        viewModel.pairingDidChange()

        #expect(redrawn)
        #expect(viewModel.pairingDisplay?.serverHost == "relay.example.com")
        #expect(viewModel.pairingDisplay?.signedIn == false)
        #expect(viewModel.isPaired)

        try graph.securePairingStore.savePairing(Pairing(
            sub: "u1", deviceSecret: "", srv: server, registrationUrl: nil, pairingToken: "pt", lastDeviceId: "d2",
            pairedAt: Date(), signIn: PairedSignIn(
                account: SignInAccount(issuer: "i", orgId: "o", userId: "u", clientId: "kypost"), deviceId: "d2",
                endsAt: Date(timeIntervalSinceNow: 3600)
            )
        ), pinnedSpkiHash: nil)
        #expect(viewModel.pairingDisplay?.signedIn == true)
    }

    /// Pairing account B over A, with no unpair in between, runs the same
    /// teardown as an unpair before B's pairing is stored: none of A's state
    /// is left for B.
    @Test func pairingAnotherAccountOverThisOneLeavesNoneOfItsState() async throws {
        let graph = try makeGraph()
        useFakeDeviceKey(graph)
        try graph.securePairingStore.savePairing(Pairing(
            sub: "u1", deviceSecret: "s1", srv: server, registrationUrl: nil,
            pairingToken: "pt", lastDeviceId: "dev-1", pairedAt: Date()
        ))
        // Account A's state, one item per teardown step.
        try graph.enrollmentVault.store(
            privateKey: Data("-----BEGIN PGP PRIVATE KEY BLOCK-----".utf8),
            identityFingerprint: "AABBCCDDEEFF00112233445566778899AABBCCDD"
        )
        #expect(graph.enrollmentVault.markReportPending())
        EnrollmentSession.shared.put(armoredKey: "-----BEGIN PGP PRIVATE KEY BLOCK-----")
        try await graph.pushRepository.recordPushArrival(
            MailPushPayload(messageId: "m-1", senderName: "Ada", emailSubject: "Hi", keywords: [])
        )
        graph.notificationCursorStore.advance(to: 9)
        #expect(graph.recipientPinStore.pin(addresses: ["alice@example.invalid"], publicKey: PinnedKeyFixtures.alicePinned))
        graph.mailSignatureStore.save(MailSignatureSettings(isOn: true, text: "Ada, account A"))
        try await seedMail(graph)
        graph.inboxViewModel.delete(serverIds: ["w1"])
        #expect(graph.inboxViewModel.undoMessage != nil)

        // Account B's registration, against a stub relay: the graph's wiring
        // with the pairing connection swapped for one that never dials out.
        let connections = StubPairingConnections(client: stubClient(
            json: #"{"ok": true, "deviceId": "dev-2", "deviceSecret": "s-2"}"#
        ))
        let service = graph.deviceRegistrationService
        service.makePairingConnection = { connections.make(host: $0, pin: $1) }
        let outcome = await service.pair(
            params: PairingParams(sub: "u2", srv: server, pt: "pt-b"), deviceToken: "apns"
        )
        guard case .success = outcome else {
            Issue.record("Expected success, got \(outcome)")
            return
        }

        #expect(try graph.securePairingStore.loadPairing()?.sub == "u2")
        #expect(!graph.enrollmentVault.isEnrolled)
        #expect(graph.enrollmentVault.pendingReportAttempts == nil)
        #expect(!EnrollmentSession.shared.isHeld)
        #expect(try await graph.pushRepository.history().isEmpty)
        #expect(graph.notificationCursorStore.lastCursor == 0)
        #expect(graph.recipientPinStore.all().isEmpty)
        #expect(graph.mailSignatureStore.signature.isEmpty)
        #expect(try await graph.emailDAO.getFolder(folder: "INBOX").isEmpty)
        #expect(graph.mailCursorStore.cursor(pairingId: "u1", folder: "INBOX") == "")
        #expect(graph.inboxViewModel.undoMessage == nil)
        #expect(graph.inboxViewModel.emails.isEmpty)
    }

    private func pairAnotherAccount(_ graph: SingletonGraph) async -> RegistrationOutcome {
        let connections = StubPairingConnections(client: stubClient(
            json: #"{"ok": true, "deviceId": "dev-2", "deviceSecret": "s-2"}"#
        ))
        graph.deviceRegistrationService.makePairingConnection = { connections.make(host: $0, pin: $1) }
        return await graph.deviceRegistrationService.pair(
            params: PairingParams(sub: "u2", srv: server, pt: "pt-b"), deviceToken: "apns"
        )
    }

    /// An encryption key that cannot be erased stops the next account from
    /// being paired, whether it is paired over this one or after an unpair,
    /// until a retry has erased it.
    @Test(arguments: [false, true])
    func noAccountIsPairedWhileTheLastOnesKeyIsStillHere(unpairFirst: Bool) async throws {
        let graph = try makeGraph()
        let items = MemoryItemStore()
        useFakeDeviceKey(graph, keychain: items)
        try graph.securePairingStore.savePairing(Pairing(
            sub: "u1", deviceSecret: "", srv: server, registrationUrl: nil,
            pairingToken: "pt", lastDeviceId: nil, pairedAt: Date()
        ))
        try graph.enrollmentVault.store(
            privateKey: Data("-----BEGIN PGP PRIVATE KEY BLOCK-----".utf8),
            identityFingerprint: "AABBCCDDEEFF00112233445566778899AABBCCDD"
        )
        items.failRemoves = true

        if unpairFirst {
            let viewModel = makeViewModel(graph)
            await viewModel.unpair()
            #expect(viewModel.statusMessage?.contains("encryption key could not be erased") == true)
        }
        guard case .failure(let message) = await pairAnotherAccount(graph) else {
            Issue.record("Expected a refusal")
            return
        }
        #expect(message.contains("Try again"))
        #expect(try graph.securePairingStore.loadPairing()?.sub == (unpairFirst ? nil : "u1"))
        #expect(graph.enrollmentVault.isEnrolled)

        items.failRemoves = false
        guard case .success = await pairAnotherAccount(graph) else {
            Issue.record("Expected the retry to pair")
            return
        }
        #expect(try graph.securePairingStore.loadPairing()?.sub == "u2")
        #expect(!graph.enrollmentVault.mayHoldRecord)
    }

    /// Which of the vault's keys refuses to go.
    enum StuckKey: CaseIterable { case device, xwing, legacy }

    /// A key that would not go is remembered even though the record went, the
    /// pairing is gone and the app was relaunched.
    @Test(arguments: StuckKey.allCases)
    func aStuckKeyIsRememberedAcrossAnUnpairAndARelaunch(stuck: StuckKey) async throws {
        let items = MemoryItemStore()
        let xwing = FakeXWingKeys()
        let legacy = FakeKeySealing()
        func launch() throws -> SingletonGraph {
            let graph = try makeGraph()
            graph.enrollmentVault = EnrollmentVault(
                keychain: items, sealing: FakeKeySealing(), legacyKey: legacy,
                xwingKeys: xwing, presence: PresenceContext()
            )
            return graph
        }
        func setStuck(_ isStuck: Bool) {
            switch stuck {
            case .device: items.failRemovesOf = isStuck ? ["enrollment.deviceKey"] : []
            case .xwing: xwing.isStuck = isStuck
            case .legacy: legacy.failDeletes = isStuck
            }
        }
        let graph = try launch()
        try graph.securePairingStore.savePairing(Pairing(
            sub: "u1", deviceSecret: "", srv: server, registrationUrl: nil,
            pairingToken: "pt", lastDeviceId: nil, pairedAt: Date()
        ))
        try graph.enrollmentVault.store(
            privateKey: Data("-----BEGIN PGP PRIVATE KEY BLOCK-----".utf8),
            identityFingerprint: "AABBCCDDEEFF00112233445566778899AABBCCDD"
        )
        setStuck(true)
        let viewModel = makeViewModel(graph)
        await viewModel.unpair()
        #expect(!graph.enrollmentVault.isEnrolled, "the record itself went")
        #expect(viewModel.statusMessage?.contains("encryption key could not be erased") == true)

        let relaunched = try launch()
        guard case .failure = await pairAnotherAccount(relaunched) else {
            Issue.record("Expected a refusal")
            return
        }
        #expect(try relaunched.securePairingStore.loadPairing() == nil)

        setStuck(false)
        guard case .success = await pairAnotherAccount(relaunched) else {
            Issue.record("Expected the retry to pair")
            return
        }
        #expect(try relaunched.securePairingStore.loadPairing()?.sub == "u2")
        #expect(!relaunched.enrollmentVault.mayHoldKey)
    }

    /// While an account is being replaced its pairing is still readable, so an
    /// enrollment can begin and finish behind the teardown. The key it stored
    /// stops the new pairing until the retry has erased it.
    @Test func aKeyStoredBehindTheTeardownStopsTheNewPairing() async throws {
        let graph = try makeGraph()
        useFakeDeviceKey(graph)
        try graph.securePairingStore.savePairing(Pairing(
            sub: "u1", deviceSecret: "s1", srv: server, registrationUrl: nil,
            pairingToken: "pt", lastDeviceId: "dev-1", pairedAt: Date()
        ))
        let service = graph.deviceRegistrationService
        let teardown = try #require(service.onAccountReplaced)
        let vault = graph.enrollmentVault
        service.onAccountReplaced = { _ in
            let erased = await teardown(MailAccount(sub: "someone else", srv: server))
            try? vault.store(
                privateKey: Data("-----BEGIN PGP PRIVATE KEY BLOCK-----".utf8),
                identityFingerprint: "AABBCCDDEEFF00112233445566778899AABBCCDD"
            )
            return erased
        }
        guard case .failure = await pairAnotherAccount(graph) else {
            Issue.record("Expected a refusal")
            return
        }
        #expect(try graph.securePairingStore.loadPairing()?.sub == "u1")

        service.onAccountReplaced = teardown
        guard case .success = await pairAnotherAccount(graph) else {
            Issue.record("Expected the retry to pair")
            return
        }
        #expect(!vault.isEnrolled)
    }

    /// The enrollment for the account being left begins after the erase, so
    /// neither the erase count nor its own pairing stops it.
    private func lateEnrollment(_ graph: SingletonGraph) -> @Sendable () -> EnrollmentSealerError? {
        let left = Pairing(
            sub: "u1", deviceSecret: "s1", srv: server, registrationUrl: nil,
            pairingToken: "pt", lastDeviceId: "dev-1", pairedAt: Date()
        )
        let session = EnrollmentSession.shared
        let sealer = graph.makeVaultSealer(for: left, deviceId: "dev-1")
        var delivery = V3Fixtures.delivery
        delivery.version = 5
        return { [delivery] in
            do {
                _ = try sealer.importOpened(
                    version: 5, plaintext: V3Fixtures.ringBytes, identityFingerprint: V3Fixtures.active,
                    delivery: delivery, epoch: session.epoch
                )
                return nil
            } catch {
                return error as? EnrollmentSealerError ?? .envelopeMalformed
            }
        }
    }

    /// An enrollment for the old account that begins after the erase either
    /// stores before the new pairing is checked and stored, and stops it...
    @Test func anEnrollmentBegunAfterTheEraseStopsTheNewPairingIfItStoredFirst() async throws {
        defer { EnrollmentSession.shared.clear() }
        let graph = try makeGraph()
        useFakeDeviceKey(graph, keychain: MemoryItemStore())
        try graph.securePairingStore.savePairing(Pairing(
            sub: "u1", deviceSecret: "s1", srv: server, registrationUrl: nil,
            pairingToken: "pt", lastDeviceId: "dev-1", pairedAt: Date()
        ))
        let service = graph.deviceRegistrationService
        let teardown = try #require(service.onAccountReplaced)
        let stored = Box(false)
        service.onAccountReplaced = { [unowned graph] _ in
            let erased = await teardown(MailAccount(sub: "someone else", srv: server))
            stored.value = self.lateEnrollment(graph)() == nil
            return erased
        }
        guard case .failure = await pairAnotherAccount(graph) else {
            Issue.record("Expected a refusal")
            return
        }
        #expect(stored.value)
        #expect(try graph.securePairingStore.loadPairing()?.sub == "u1")

        service.onAccountReplaced = teardown
        guard case .success = await pairAnotherAccount(graph) else {
            Issue.record("Expected the retry to pair")
            return
        }
        #expect(!graph.enrollmentVault.mayHoldKey)
    }

    /// ...or waits for that, finds the new pairing and stores nothing. The
    /// check and the pairing are one step: there is no moment between them.
    @Test func anEnrollmentBegunAfterTheEraseStoresNothingOnceTheNewPairingIsChecked() async throws {
        defer { EnrollmentSession.shared.clear() }
        let graph = try makeGraph()
        let items = MemoryItemStore()
        useFakeDeviceKey(graph, keychain: items)
        try graph.securePairingStore.savePairing(Pairing(
            sub: "u1", deviceSecret: "s1", srv: server, registrationUrl: nil,
            pairingToken: "pt", lastDeviceId: "dev-1", pairedAt: Date()
        ))
        let service = graph.deviceRegistrationService
        let teardown = try #require(service.onAccountReplaced)
        let outcome = Box<EnrollmentSealerError?>(nil)
        let done = DispatchSemaphore(value: 0)
        service.onAccountReplaced = { [unowned graph] _ in
            let erased = await teardown(MailAccount(sub: "someone else", srv: server))
            let enroll = self.lateEnrollment(graph)
            // The last item the check reads: the record was already absent.
            items.beforeRead = { key in
                guard key == DeviceKeyStore.item else { return }
                items.beforeRead = nil
                Thread.detachNewThread {
                    outcome.value = enroll()
                    done.signal()
                }
                // Time to get in between, if anything lets it.
                Thread.sleep(forTimeInterval: 0.5)
            }
            return erased
        }
        guard case .success = await pairAnotherAccount(graph) else {
            Issue.record("Expected the pairing to be stored")
            return
        }
        #expect(items.beforeRead == nil, "the check ran")
        #expect(await Task.detached { done.wait(timeout: .now() + 20) }.value == .success)
        #expect(outcome.value == .pairingEnded)
        #expect(try graph.securePairingStore.loadPairing()?.sub == "u2")
        #expect(!graph.enrollmentVault.mayHoldKey)
    }

    /// A device key without a record is a leftover too: it is erased before
    /// the first pairing, and does not refuse it. A device that never had an
    /// account has none, so nothing is erased there.
    @Test(arguments: [false, true])
    func aLeftoverDeviceKeyIsErasedBeforeTheNextPairing(leftover: Bool) async throws {
        let graph = try makeGraph()
        let xwing = FakeXWingKeys(seed: leftover ? Data(repeating: 7, count: 32) : nil)
        graph.enrollmentVault = EnrollmentVault(
            keychain: MemoryItemStore(), keyTag: "org.kysecurity.mail.tests.\(UUID().uuidString)",
            xwingKeys: xwing, presence: PresenceContext()
        )
        let service = graph.deviceRegistrationService
        let teardown = try #require(service.onAccountReplaced)
        let erased = Box(false)
        service.onAccountReplaced = { _ in erased.value = true; return await teardown(MailAccount(sub: "someone else", srv: server)) }
        guard case .success = await pairAnotherAccount(graph) else {
            Issue.record("Expected the pairing to be stored")
            return
        }
        #expect(erased.value == leftover)
        #expect(!xwing.mayExist)
    }

    /// The sealer the graph hands an enrollment writes only while the account
    /// it began under is the stored one.
    @Test func anEnrollmentWritesOnlyForTheAccountItBeganUnder() async throws {
        let graph = try makeGraph()
        let items = MemoryItemStore()
        graph.enrollmentVault = EnrollmentVault(
            keychain: items, sealing: FakeKeySealing(), legacyKey: FakeKeySealing(),
            keyMinting: SoftwareKeyMinting(), presence: PresenceContext()
        )
        _ = try DeviceKeyStore(keychain: items, minting: SoftwareKeyMinting()).loadOrCreate()
        func pairing(_ sub: String, token: String = "pt") -> Pairing {
            Pairing(sub: sub, deviceSecret: "s", srv: server, registrationUrl: nil,
                    pairingToken: token, lastDeviceId: "dev-1", pairedAt: Date())
        }
        try graph.securePairingStore.savePairing(pairing("u1"))
        let sealer = graph.makeVaultSealer(for: pairing("u1"), deviceId: "dev-1")
        #expect(throws: Never.self) { try sealer.deviceRawPublicKey() }
        // The foreground re-registration of the same account is not a change.
        try graph.securePairingStore.savePairing(pairing("u1", token: "pt-2"))
        #expect(throws: Never.self) { try sealer.deviceRawPublicKey() }

        try graph.securePairingStore.savePairing(pairing("u2"))
        #expect(throws: EnrollmentSealerError.pairingEnded) { try sealer.deviceRawPublicKey() }
        try graph.securePairingStore.clear()
        #expect(throws: EnrollmentSealerError.pairingEnded) { try sealer.deviceRawPublicKey() }
    }

    /// What was erased after the account's key was stored counts as a removal,
    /// although the pairing stayed.
    @Test func anEnrollmentIsNotCurrentAfterARemoval() throws {
        let graph = try makeGraph()
        useFakeDeviceKey(graph)
        try pairAccount("u1", in: graph.securePairingStore)
        let pairing = try #require(try graph.securePairingStore.loadPairing())
        let sealer = graph.makeVaultSealer(for: pairing, deviceId: "dev-1")
        #expect(sealer.isCurrent())
        graph.enrollmentVault.destroy()
        #expect(!sealer.isCurrent())
        let next = graph.makeVaultSealer(for: pairing, deviceId: "dev-1")
        #expect(next.isCurrent())
        try pairAccount("u2", in: graph.securePairingStore)
        #expect(!next.isCurrent())
    }

    /// "Not enrolled" is owed again only while the account is still paired.
    @Test func aRemovalDuringTheReportIsOwedToTheServerAgain() throws {
        let graph = try makeGraph()
        useFakeDeviceKey(graph)
        try pairAccount("u1", in: graph.securePairingStore)
        let pairing = try #require(try graph.securePairingStore.loadPairing())
        graph.oweRemovalReport(for: pairing)
        #expect(graph.enrollmentVault.teardownReportPending)

        graph.enrollmentVault.clearTeardownReport()
        try pairAccount("u2", in: graph.securePairingStore)
        graph.oweRemovalReport(for: pairing)
        #expect(!graph.enrollmentVault.teardownReportPending)
    }

    /// Compose gets no encrypted sender or draft saver for another account.
    @Test func encryptedMailIsBuiltOnlyForThePairedAccount() throws {
        let graph = try makeGraph()
        try pairAccount("u1", in: graph.securePairingStore)
        #expect(graph.makeClientEncryptedSender(accountAddress: "me@example.com", as: pairedAccount) != nil)
        #expect(graph.makeClientEncryptedDraftSaver(accountAddress: "me@example.com", as: pairedAccount) != nil)
        for other in [MailAccount(sub: "u2", srv: server), nil] {
            #expect(graph.makeClientEncryptedSender(accountAddress: "me@example.com", as: other) == nil)
            #expect(graph.makeClientEncryptedDraftSaver(accountAddress: "me@example.com", as: other) == nil)
        }
    }

    /// What the graph hands compose asks the server for the account's key,
    /// with this pairing's credentials, and refuses any other held key.
    @Test(arguments: [true, false])
    func composeOnlyUsesTheAccountsOwnKey(isTheAccounts: Bool) async throws {
        let graph = try makeGraph()
        useFakeDeviceKey(graph)
        try graph.securePairingStore.savePairing(Pairing(
            sub: "u1", deviceSecret: "s1", srv: server, registrationUrl: nil,
            pairingToken: "pt", lastDeviceId: "dev-1", pairedAt: Date()
        ))
        try graph.enrollmentVault.store(
            privateKey: Data(V3Fixtures.memberArmor(0).utf8), identityFingerprint: V3Fixtures.active
        )
        let account = try GopenPGPCrypto().ownPublicKey(
            privateKey: Data(V3Fixtures.memberArmor(isTheAccounts ? 0 : 1).utf8)
        )
        let bootstrap = try JSONSerialization.data(withJSONObject: ["hasIdentity": true, "publicKey": account])
        let asked = Box<[String?]>([])
        graph.httpClient = HTTPClient { request in
            let isBootstrap = request.url!.path == "/api/pgp/bootstrap"
            if isBootstrap {
                asked.mutate { $0.append(request.value(forHTTPHeaderField: "X-Kypost-Device-Id")) }
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (isBootstrap ? bootstrap : Data(#"{"ok": true}"#.utf8), response)
        }
        EnrollmentSession.shared.clear()
        defer { EnrollmentSession.shared.clear() }

        let saver = try #require(graph.makeClientEncryptedDraftSaver(accountAddress: "me@example.com", as: pairedAccount))
        let outcome = await saver.save(draft: ClientSendDraft(to: "a@example.com", subject: "Hi", body: "Text"))

        #expect(outcome == (isTheAccounts ? .saved : .keyNotTheAccounts))
        // Before the prompt, and again after it.
        #expect(asked.value == ["dev-1", "dev-1"])
    }

    private func seedMail(_ graph: SingletonGraph) async throws {
        func email(_ id: String, _ body: String) -> Email {
            Email(
                serverId: id, folder: "INBOX", senderName: "A", senderEmail: "a@x",
                subject: id, body: body, keywords: [], receivedAt: Date(),
                read: false, starred: false
            )
        }
        try await graph.emailDAO.replaceFolderSnapshot(folder: "INBOX", emails: [email("w1", "window text")])
        try await graph.emailDAO.storeOlderMail(folder: "INBOX", emails: [email("p1", "")])
        try await graph.emailDAO.updateBody(folder: "INBOX", serverId: "w1", body: "cached", bodyMode: "plain")
        graph.mailCursorStore.saveCursor(pairingId: "u1", folder: "INBOX", cursor: "12")
        #expect(try await graph.emailDAO.getFolder(folder: "INBOX").count == 2)
    }
}
