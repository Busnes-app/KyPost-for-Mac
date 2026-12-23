//
//  AccountExitTests.swift
//  KyPost Tests
//
//  An erase that is cut off anywhere must finish at the next launch, and the
//  server must be told about the phone. A "launch" here is a new graph and
//  environment over the same Keychain, defaults, database and vault.
//

import Foundation
import Testing
import UserNotifications
@testable import KyPost

@MainActor
@Suite struct AccountExitTests {
    private let suite = "tests.\(UUID().uuidString)"
    private let keychain = KeychainStorage(service: "org.kysecurity.mail.tests.\(UUID().uuidString)")
    private let database: AppDatabase
    private let vaultItems = MemoryItemStore()
    private let removals = MemoryItemStore()
    private let gated = StubGatedStore()
    private let sent = Box<[String]>([])
    private let online = Box(true)

    private static let account = SignInAccount(issuer: "https://id.krotri.app", orgId: "o", userId: "u", clientId: "kypost")

    init() throws { database = try AppDatabase(inMemory: true) }

    private func makeGraph() throws -> SingletonGraph {
        let graph = try SingletonGraph(
            userDefaults: UserDefaults(suiteName: suite)!, keychain: keychain, database: database,
            systemContactStore: MockSystemContactStore(), gatedStore: gated
        )
        graph.enrollmentVault = EnrollmentVault(
            keychain: vaultItems, keyTag: "org.kysecurity.mail.tests.\(suite)", sealing: FakeKeySealing(), presence: PresenceContext()
        )
        graph.phoneRemoval = PhoneRemoval(store: PhoneRemovalStore(items: removals), gated: gated, transport: { [sent, online] request, _ in
            guard online.value else { throw URLError(.notConnectedToInternet) }
            sent.mutate { $0.append(request.value(forHTTPHeaderField: "X-Kypost-Device-Id") ?? "") }
            return (Data(#"{"ok":true}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        return graph
    }

    /// The real wipe, with a `database` step that clears this test's store instead of the app's files.
    private func launch() throws -> AppEnvironment {
        let environment = AppEnvironment(graph: try makeGraph())
        environment.makeWipeSteps = { [suite] graph in
            [WipeStep("database") {
                try await graph.emailDAO.forgetAccount()
                try await graph.contactDAO.clearAll()
            }] + SecurityWipeSteps.build(graph: graph, defaultsDomain: suite)
                .filter { ["enrollmentVault", "credentialGate", "pairing", "userDefaults"].contains($0.name) }
        }
        environment.makeGraphAfterWipe = { try makeGraph() }
        return environment
    }

    private func signedIn(_ id: String = "phone-1", daysLeft: Double = 30) -> Pairing {
        Pairing(
            sub: "u1", deviceSecret: "s-\(id)", srv: HostedMail.current.origin, registrationUrl: nil,
            pairingToken: "krotri", lastDeviceId: id, pairedAt: Date(timeIntervalSince1970: 1_800_000_000),
            signIn: PairedSignIn(account: Self.account, deviceId: id, endsAt: Date(timeIntervalSince1970: 1_900_000_000))
        )
    }

    /// One account's pairing, key, mail and a contact.
    private func fill(_ graph: SingletonGraph, pairing: Pairing? = nil) async throws {
        try graph.securePairingStore.savePairing(pairing ?? signedIn())
        try graph.enrollmentVault.store(
            privateKey: Data("-----BEGIN PGP PRIVATE KEY BLOCK-----".utf8), identityFingerprint: "AABBCCDDEEFF00112233445566778899AABBCCDD"
        )
        try await graph.emailDAO.replaceFolderSnapshot(folder: "INBOX", emails: [Email(
            serverId: "m1", folder: "INBOX", senderName: "A", senderEmail: "a@x", subject: "s", body: "b",
            keywords: [], receivedAt: Date(), read: false, starred: false
        )])
        try await graph.contactDAO.upsert(contacts: [Contact(uid: "c1", name: "Ada", createdAt: Date(), updatedAt: Date())])
    }

    private func expectErased(_ graph: SingletonGraph, contacts: Int, _ label: Comment = "") async throws {
        #expect(try graph.securePairingStore.loadPairing() == nil, label)
        #expect(try graph.securePairingStore.removalRecord() == nil, label)
        #expect(!graph.enrollmentVault.mayHoldKey, label)
        #expect(try await graph.emailDAO.getFolder(folder: "INBOX").isEmpty, label)
        #expect(try await graph.contactDAO.listAll().count == contacts, label)
        #expect(graph.securityWipe.owedErase == nil, label)
    }

    // MARK: Cut off

    /// Dying after the marker and any number of steps: everything is erased at the next launch, offline, and
    /// the contacts are kept or removed as the person chose.
    @Test(arguments: [false, true])
    func anUnpairCutOffAnywhereFinishesAtTheNextLaunch(removingContacts: Bool) async throws {
        online.value = false
        var count = 1
        var done = 0
        while done <= count {
            let before = try makeGraph()
            try await fill(before)
            before.wipeStateStore.begin(hostileLocationEnabled: false, owed: removingContacts ? .unpairAndContacts : .unpair)
            let steps = before.makeAccountExit().steps(removingContacts ? .unpairAndContacts : .unpair, resuming: false) { _ in }
            count = steps.count
            for step in steps.prefix(done) { try await step.run() }

            let environment = try launch()
            await environment.enforceWipeAtStartupOnce()
            #expect(environment.startupWipeVerdict == .settled(.complete), "after \(done) steps")
            try await expectErased(environment.graph, contacts: removingContacts ? 0 : 1, "after \(done) steps")
            #expect(removals.keys == ["phone-1"], "after \(done) steps")
            done += 1
        }
        #expect(count == (removingContacts ? 4 : 3))
        // The network is back, and one more launch.
        online.value = true
        let environment = try launch()
        await environment.enforceWipeAtStartupOnce()
        #expect(environment.startupWipeVerdict == .settled(nil))
        await environment.graph.phoneRemoval.run()
        #expect(sent.value == ["phone-1"] && removals.keys.isEmpty)
    }

    /// Without the marker, the record alone says an erase began, for as long as anything of the pairing is
    /// left. It does not say which, so everything goes.
    @Test func aRecordForThePhoneStillHereIsAFullWipe() async throws {
        online.value = false
        for removed in 0...8 {
            let before = try makeGraph()
            try await fill(before)
            before.phoneRemoval.remember(try #require(try before.securePairingStore.removalRecord()))
            // As far as `clear()` got, in its order.
            for key in ["sub", "deviceSecret", "srv", "registrationUrl", "pairingToken", "lastDeviceId", "pairedAtTimestamp", "pinnedSpkiHash"]
                .prefix(removed) { try keychain.remove(key) }

            let environment = try launch()
            await environment.enforceWipeAtStartupOnce()
            #expect(environment.startupWipeVerdict == .settled(.complete), "after \(removed) keys")
            try await expectErased(environment.graph, contacts: 0, "after \(removed) keys")
            #expect(removals.keys == ["phone-1"])
        }
    }

    @Test func aRecordForAnotherPhoneErasesNothing() async throws {
        online.value = false
        let before = try makeGraph()
        try await fill(before)
        before.phoneRemoval.remember(PhoneRemovalRecord(
            deviceId: "old", deviceSecret: "s", origin: HostedMail.current.origin, endsAt: .distantFuture
        ))
        let environment = try launch()
        await environment.enforceWipeAtStartupOnce()
        #expect(environment.startupWipeVerdict == .settled(nil))
        #expect(environment.graph.enrollmentVault.isEnrolled)
        #expect(try environment.graph.securePairingStore.loadPairing() == signedIn())
    }

    /// Before the first unlock the Keychain is closed. That is not an answer.
    @Test func aClosedKeychainOpensAndErasesNothing() async throws {
        let before = try makeGraph()
        try await fill(before)
        before.phoneRemoval.remember(try #require(try before.securePairingStore.removalRecord()))
        removals.failReads = true
        let environment = try launch()
        await environment.enforceWipeAtStartupOnce()
        #expect(environment.startupWipeVerdict == .pending)
        #expect(await !environment.mayWork())
        #expect(environment.graph.enrollmentVault.isEnrolled)

        removals.failReads = false
        #expect(await environment.mayWork())
        #expect(environment.startupWipeVerdict == .settled(.complete))
        try await expectErased(environment.graph, contacts: 0)
    }

    @Test func callersAtOnceShareOneCheck() async throws {
        let before = try makeGraph()
        try await fill(before)
        before.wipeStateStore.begin(hostileLocationEnabled: false)
        let environment = try launch()
        async let one = environment.mayWork()
        async let two = environment.mayWork()
        #expect(await (one, two) == (true, true))
        #expect(environment.generation == 1)
    }

    /// Everything in flight is stopped, and the record written, before anything is deleted.
    @Test func nothingIsDeletedBeforeTheRecordIsWritten() async throws {
        let environment = try launch()
        let order = Box<[String]>([])
        let observation = NotificationObservation(center: .default, name: .kyPostSessionReset) { [removals] in
            order.mutate { $0.append("reset, \(removals.keys.count) records") }
        }
        defer { withExtendedLifetime(observation) {} }
        environment.makeWipeSteps = { [removals] _ in
            [WipeStep("first") { order.mutate { $0.append("erase, \(removals.keys.count) records") } }]
        }
        try await fill(environment.graph)
        online.value = false
        #expect(await environment.performSecurityWipe() == .complete)
        #expect(order.value == ["reset, 0 records", "erase, 1 records"])

        order.value = []
        _ = await environment.graph.makeAccountExit().run(removingContacts: false)
        #expect(order.value == ["reset, 1 records"])
    }

    /// The pairing is readable until its own step; work for the account must not use it meanwhile.
    @Test func thePairingBeingLeftIsRetiredFirst() async throws {
        let graph = try makeGraph()
        try await fill(graph)
        try await graph.makeAccountExit().steps(.unpair, resuming: false) { _ in }[0].run()
        #expect(try graph.securePairingStore.loadPairing() != nil)
        #expect(try graph.securePairingStore.loadActivePairing() == nil)
    }

    // MARK: Behind "Require unlock for notifications"

    /// A signed-in phone with the gate on. `launch()` comes up locked, as the failed-unlock reset finds it.
    private func gate(_ graph: SingletonGraph) throws {
        try graph.appLockStore.setLockEnabled(true)
        #expect(graph.credentialGateService.enable())
        #expect(gated.items == ["phone-1": "s-phone-1"])
    }

    @Test func aLockedSecretOutlivesTheWipeUntilThePersonUnlocks() async throws {
        let before = try makeGraph()
        try await fill(before)
        try gate(before)
        let environment = try launch()
        environment.graph.credentialGateService.wireAtLaunch()
        #expect(environment.graph.appLockManager.isLocked)

        #expect(await environment.performSecurityWipe() == .complete)
        try await expectErased(environment.graph, contacts: 0)
        #expect(!environment.graph.appLockStore.credentialGateEnabled)
        #expect(sent.value.isEmpty && gated.items == ["phone-1": "s-phone-1"])

        // A new sign-in with the gate on has an item of its own.
        try environment.graph.securePairingStore.savePairing(signedIn("phone-2"))
        try environment.graph.appLockStore.setLockEnabled(true)
        #expect(environment.graph.credentialGateService.enable())
        await environment.graph.phoneRemoval.run()
        #expect(environment.graph.phoneRemoval.needingUnlock == ["phone-1"])
        await environment.graph.phoneRemoval.finishBehindUnlock()
        #expect(sent.value == ["phone-1"] && removals.keys.isEmpty)
        #expect(gated.items == ["phone-2": "s-phone-2"])
    }

    /// Cut off anywhere, the locked secret is still there to finish with.
    @Test func aLockedSecretSurvivesAWipeCutOffAnywhere() async throws {
        for done in 0...5 {
            gated.items = [:]
            let before = try makeGraph()
            try await fill(before)
            try gate(before)
            let first = try launch()
            first.graph.credentialGateService.wireAtLaunch()
            first.graph.wipeStateStore.begin(hostileLocationEnabled: false)
            let record = try #require(try first.graph.securePairingStore.removalRecord())
            #expect(record.deviceSecret == nil)
            if done > 0 { first.graph.phoneRemoval.remember(record) }
            for step in first.makeWipeSteps(first.graph).prefix(max(0, done - 1)) { try await step.run() }

            let environment = try launch()
            environment.graph.credentialGateService.wireAtLaunch()
            await environment.enforceWipeAtStartupOnce()
            #expect(environment.startupWipeVerdict == .settled(.complete), "after \(done) steps")
            #expect(gated.items == ["phone-1": "s-phone-1"], "after \(done) steps")
            await environment.graph.phoneRemoval.run()
            await environment.graph.phoneRemoval.finishBehindUnlock()
            #expect(gated.items.isEmpty && removals.keys.isEmpty, "after \(done) steps")
            try environment.graph.appLockStore.clearLockEnabled()
        }
    }

    @Test func anUnlockedSecretGoesWithTheErase() async throws {
        online.value = false
        let graph = try makeGraph()
        try await fill(graph)
        try gate(graph)
        #expect(await graph.makeAccountExit().run(removingContacts: false).result == .complete)
        #expect(gated.items.isEmpty)
        #expect(try PhoneRemovalStore(items: removals).record(for: "phone-1")?.deviceSecret == "s-phone-1")
    }

    @Test func aSignInWithTheGateOnGetsItsOwnItem() async throws {
        let graph = try makeGraph()
        try await fill(graph)
        try gate(graph)
        try graph.securePairingStore.savePairing(signedIn("phone-2"))
        #expect(gated.items["phone-2"] == "s-phone-2" && gated.items["phone-1"] == "s-phone-1")
        #expect(try keychain.string(forKey: "deviceSecret") == "")
    }

    /// With no record to finish it, keeping the secret would help nobody.
    @Test func aLockedSecretWithoutARecordGoes() async throws {
        let before = try makeGraph()
        try await fill(before)
        try gate(before)
        removals.failWrites = true
        let environment = try launch()
        environment.graph.credentialGateService.wireAtLaunch()
        #expect(await environment.performSecurityWipe() == .complete)
        #expect(gated.items.isEmpty && environment.graph.phoneRemoval.leftToThePerson == ["phone-1"])
    }

    // MARK: Refusals

    @Test(arguments: [(false, OwedErase.unpair), (true, .unpairAndContacts)])
    func anUnfinishedUnpairOwesWhatWasChosen(removingContacts: Bool, owed: OwedErase) async throws {
        let graph = try makeGraph()
        try await fill(graph)
        vaultItems.failRemoves = true
        _ = await graph.makeAccountExit().run(removingContacts: removingContacts)
        #expect(graph.securityWipe.owedErase == owed)
    }

    @Test func aRecordThatCannotBeWrittenNeverStopsTheErase() async throws {
        for (network, left) in [(true, Set<String>()), (false, ["phone-1"])] {
            sent.value = []
            online.value = network
            let graph = try makeGraph()
            try await fill(graph)
            removals.failWrites = true
            let exit = graph.makeAccountExit()
            #expect(await exit.run(removingContacts: false).result == .complete)
            await graph.phoneRemoval.run()
            try await expectErased(graph, contacts: 1)
            #expect(sent.value == (network ? ["phone-1"] : []))
            #expect(graph.phoneRemoval.leftToThePerson == left && graph.phoneRemoval.pending.isEmpty)
        }
    }

    @Test func anEraseThatNeverSucceedsBlocksTheApp() async throws {
        let graph = try makeGraph()
        try await fill(graph)
        vaultItems.failRemoves = true
        #expect(await graph.makeAccountExit().run(removingContacts: false).result
            == .incomplete(failedSteps: ["account"], willRetry: true))
        for willRetry in [true, false] {
            let environment = try launch()
            await environment.enforceWipeAtStartupOnce()
            #expect(environment.startupWipeVerdict == .settled(.incomplete(failedSteps: ["account"], willRetry: willRetry)))
            #expect(await environment.mayWork() == willRetry)
        }
        // And stays blocked, without running again.
        let environment = try launch()
        await environment.enforceWipeAtStartupOnce()
        #expect(environment.graph.securityWipe.blockedByAbandonedWipe)
        #expect(await !environment.mayWork())
    }

    /// Pairing another account finishes an erase still owed. Left owed, the next launch would run it over the
    /// new account.
    @Test func anotherAccountFinishesTheOwedEraseFirst() async throws {
        let graph = try makeGraph()
        try await fill(graph)
        graph.wipeStateStore.begin(hostileLocationEnabled: false, owed: .unpair)
        try graph.securePairingStore.clear()
        graph.enrollmentVault.destroy()
        #expect(await pairByLink(graph))
        #expect(graph.securityWipe.owedErase == nil)
        #expect(try await graph.emailDAO.getFolder(folder: "INBOX").isEmpty)

        let environment = try launch()
        await environment.enforceWipeAtStartupOnce()
        #expect(try environment.graph.securePairingStore.loadPairing()?.sub == "u2")
    }

    // MARK: Data nobody is named for

    /// As an older build left it when it died in an unpair: the pairing and the key gone, no marker, the rest here.
    private func leftByAnOlderBuild(withMail: Bool = true, withSignature: Bool = true) async throws -> SingletonGraph {
        let graph = try makeGraph()
        try await fill(graph)
        if !withMail { try await graph.emailDAO.forgetAccount() }
        if withSignature {
            graph.mailSignatureStore.save(MailSignatureSettings(isOn: true, text: "A"))
            #expect(graph.recipientPinStore.pin(addresses: ["a@x"], publicKey: TestPgpFixtures.armoredPublic))
        }
        try graph.securePairingStore.clear()
        graph.enrollmentVault.destroy()
        #expect(graph.securityWipe.owedErase == nil && removals.keys.isEmpty)
        return graph
    }

    private func expectNothingOfA(_ graph: SingletonGraph) async throws {
        #expect(try await graph.emailDAO.getFolder(folder: "INBOX").isEmpty)
        #expect(graph.mailSignatureStore.signature.isEmpty && graph.recipientPinStore.all().isEmpty)
        #expect(graph.securityWipe.owedErase == nil)
    }

    @Test(arguments: [(true, true), (true, false), (false, true)])
    func dataWithoutAnOwnerGoesAtLaunch(withMail: Bool, withSignature: Bool) async throws {
        _ = try await leftByAnOlderBuild(withMail: withMail, withSignature: withSignature)
        let first = try launch()
        await first.enforceWipeAtStartupOnce()
        #expect(first.startupWipeVerdict == .settled(.complete))
        try await expectNothingOfA(first.graph)
        // The contacts have an owner of their own.
        #expect(try await first.graph.contactDAO.listAll().count == 1)

        // From then on what is written on an unpaired phone is the person's own.
        first.graph.mailSignatureStore.save(MailSignatureSettings(isOn: true, text: "mine"))
        let second = try launch()
        await second.enforceWipeAtStartupOnce()
        #expect(second.startupWipeVerdict == .settled(nil) && second.graph.mailSignatureStore.signature == "mine")
    }

    /// The erase has a marker: one that fails is owed, and the next launch finishes it.
    @Test func anEraseOfUnownedDataThatFailsIsOwed() async throws {
        let before = try await leftByAnOlderBuild()
        try before.enrollmentVault.store(privateKey: Data("k".utf8), identityFingerprint: "AABBCCDDEEFF00112233445566778899AABBCCDD")
        vaultItems.failRemoves = true
        let first = try launch()
        await first.enforceWipeAtStartupOnce()
        #expect(first.graph.securityWipe.owedErase == .signIn)
        vaultItems.failRemoves = false
        let second = try launch()
        await second.enforceWipeAtStartupOnce()
        #expect(second.startupWipeVerdict == .settled(.complete))
        try await expectNothingOfA(second.graph)
    }

    @Test(arguments: [(true, true), (true, false), (false, true)])
    func dataWithoutAnOwnerGoesBeforeAnotherPairing(withMail: Bool, withSignature: Bool) async throws {
        let graph = try await leftByAnOlderBuild(withMail: withMail, withSignature: withSignature)
        #expect(await pairByLink(graph))
        try await expectNothingOfA(graph)
        #expect(try graph.securePairingStore.loadPairing()?.sub == "u2")
    }

    /// A store that did not open may hold the contacts the person kept: only the next account's arrival ends it.
    @Test func aStoreThatDidNotOpenIsLeftAtLaunch() async throws {
        let environment = try launch()
        environment.graph.preservedStoreURL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).store")
        await environment.enforceWipeAtStartupOnce()
        #expect(environment.startupWipeVerdict == .settled(nil))
        #expect(try await environment.graph.holdsUnownedData())
        #expect(!environment.graph.userDefaults.bool(forKey: SingletonGraph.ownersCheckedKey))
    }

    // MARK: Notifications

    @Test func anExitTakesTheNotificationsWithIt() async throws {
        let graph = try makeGraph()
        try await fill(graph)
        let removed = Box(0)
        graph.pushRepository.removeShownNotifications = { removed.mutate { $0 += 1 } }
        _ = await graph.makeAccountExit().run(removingContacts: false)
        #expect(removed.value == 1)
        #expect(graph.pushNotificationDispatcher.presentation(category: PushNotificationDispatcher.mailCategoryId).isEmpty)
    }

    @Test func aPauseTakesTheMailOffTheScreen() async throws {
        let graph = try makeGraph()
        try await fill(graph)
        let removed = Box<[String]>([])
        let dispatcher = graph.pushNotificationDispatcher
        dispatcher.shownNotifications = { [
            ("mail", PushNotificationDispatcher.mailCategoryId), ("other", ""), ("mfa", PushNotificationDispatcher.mfaCategoryId),
        ] }
        dispatcher.removeNotifications = { ids in removed.mutate { $0 += ids } }
        #expect(dispatcher.presentation(category: PushNotificationDispatcher.mailCategoryId) == .banner)
        // The graph's own, except that it asks no server.
        let access = AccountAccess(
            defaults: graph.userDefaults, phone: { graph.securePairingStore.signedInPhone }, credentials: { nil },
            transport: { _ in throw URLError(.notConnectedToInternet) }
        )
        access.onPaused = graph.accountAccess.onPaused
        graph.accountAccess = access
        var request = URLRequest(url: URL(string: HostedMail.current.origin + "/api/mail")!)
        request.setValue("phone-1", forHTTPHeaderField: "X-Kypost-Device-Id")
        graph.accountAccess.saw(
            Data(#"{"code":"session_expired"}"#.utf8),
            HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!, for: request
        )
        #expect(graph.accountAccess.pause != nil)
        for _ in 0..<200 where removed.value.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(removed.value == ["mail", "other"])
        #expect(dispatcher.presentation(category: PushNotificationDispatcher.mailCategoryId).isEmpty)
        #expect(dispatcher.presentation(category: PushNotificationDispatcher.mfaCategoryId) == [.banner, .sound])
    }

    // MARK: Another account

    private func pairByLink(_ graph: SingletonGraph) async -> Bool {
        let connections = StubPairingConnections(client: stubClient(
            json: #"{"ok": true, "deviceId": "dev-2", "deviceSecret": "s-2"}"#
        ))
        graph.deviceRegistrationService.makePairingConnection = { connections.make(host: $0, pin: $1) }
        let outcome = await graph.deviceRegistrationService.pair(
            params: PairingParams(sub: "u2", srv: server, pt: "pt-b"), deviceToken: "apns"
        )
        if case .success = outcome { return true } else { return false }
    }

    @Test func anotherAccountRemovesTheSignedInPhone() async throws {
        online.value = false
        let graph = try makeGraph()
        try await fill(graph)
        #expect(await pairByLink(graph))
        #expect(try graph.securePairingStore.loadPairing()?.sub == "u2")
        #expect(try graph.securePairingStore.loadPairing()?.signIn == nil)
        #expect(removals.keys == ["phone-1"] && graph.securityWipe.owedErase == nil)
        #expect(!graph.enrollmentVault.mayHoldKey)

        // The old phone's record does not touch the new account.
        online.value = true
        let environment = try launch()
        await environment.enforceWipeAtStartupOnce()
        await environment.graph.phoneRemoval.run()
        #expect(try environment.graph.securePairingStore.loadPairing()?.sub == "u2")
        #expect(sent.value == ["phone-1"])
    }

    /// Erased for another account whose pairing was never saved.
    @Test func aReplacementCutOffLeavesNoOldPairing() async throws {
        let graph = try makeGraph()
        try await fill(graph)
        #expect(await graph.deviceRegistrationService.onAccountReplaced?(MailAccount(sub: "someone else", srv: server)) == true)
        let environment = try launch()
        await environment.enforceWipeAtStartupOnce()
        #expect(environment.startupWipeVerdict == .settled(nil))
        try await expectErased(environment.graph, contacts: 1)
    }

    // MARK: A full wipe

    @Test func aWipeRecordsThePhoneFirstAndKeepsTheRecord() async throws {
        online.value = false
        let environment = try launch()
        try await fill(environment.graph)
        #expect(await environment.performSecurityWipe() == .complete)
        try await expectErased(environment.graph, contacts: 0)
        #expect(removals.keys == ["phone-1"])

        // A second wipe and a new sign-in leave it alone.
        #expect(await environment.performSecurityWipe() == .complete)
        try await fill(environment.graph, pairing: signedIn("phone-2"))
        #expect(removals.keys == ["phone-1"])
        online.value = true
        #expect(await environment.performSecurityWipe() == .complete)
        #expect(sent.value == ["phone-1", "phone-2"] && removals.keys.isEmpty)
    }

    @Test func aWipeThatCannotRecordSaysWhoMustRemoveThePhone() async throws {
        online.value = false
        removals.failWrites = true
        let environment = try launch()
        try await fill(environment.graph)
        #expect(await environment.performSecurityWipe() == .complete)
        #expect(environment.graph.phoneRemoval.leftToThePerson == ["phone-1"])
    }

    // MARK: A phone paired by link

    @Test func aPhonePairedByLinkIsToldOnceAndLeavesNoRecord() async throws {
        let graph = try makeGraph()
        var pairing = signedIn()
        pairing.signIn = nil
        try await fill(graph, pairing: pairing)
        let told = Box(0)
        func exit() -> AccountExit {
            AccountExit(
                securityWipe: graph.securityWipe, phoneRemoval: graph.phoneRemoval, securePairingStore: graph.securePairingStore,
                desktopSessionStore: graph.desktopSessionStore, teardown: graph.makeAccountTeardown(), contactSyncRepository: nil,
                // While the pairing can still authenticate it.
                deregister: {
                    // And no longer usable for anything else while this waits.
                    #expect(((try? graph.securePairingStore.loadActivePairing()) ?? nil) == nil)
                    if ((try? graph.securePairingStore.loadPairing()) ?? nil) != nil { told.mutate { $0 += 1 } }
                }
            )
        }
        #expect(await exit().run(removingContacts: false).result == .complete)
        #expect(told.value == 1 && removals.keys.isEmpty)
        try await fill(graph, pairing: pairing)
        #expect(await exit().run(removingContacts: false, resuming: true).result == .complete)
        #expect(told.value == 1)
    }

    /// The next launch does not hold the app closed for a server that may not answer.
    @Test func aResumedUnpairSendsNothing() async throws {
        let before = try makeGraph()
        var pairing = signedIn()
        pairing.signIn = nil
        try await fill(before, pairing: pairing)
        before.wipeStateStore.begin(hostileLocationEnabled: false, owed: .unpair)
        let environment = try launch()
        let calls = Box(0)
        environment.graph.httpClient = stubClient { _ in calls.mutate { $0 += 1 } }
        await environment.enforceWipeAtStartupOnce()
        try await expectErased(environment.graph, contacts: 1)
        #expect(calls.value == 0)
    }

    // MARK: What the pairing knows

    @Test func thePairingKeepsItsSignIn() throws {
        let store = SecurePairingStore(keychain: keychain)
        try store.savePairing(signedIn())
        #expect(try store.loadPairing() == signedIn())
        #expect(try store.removalRecord() == PhoneRemovalRecord(
            deviceId: "phone-1", deviceSecret: "s-phone-1", origin: HostedMail.current.origin,
            endsAt: Date(timeIntervalSince1970: 1_900_000_000)
        ))
        var byLink = signedIn()
        byLink.signIn = nil
        try store.savePairing(byLink)
        #expect(try store.loadPairing() == byLink)
        #expect(try store.removalRecord() == nil)
    }

    @Test func aDamagedSignInStillNamesThePhone() throws {
        let store = SecurePairingStore(keychain: keychain)
        try store.savePairing(signedIn())
        try keychain.set("{", forKey: "signIn")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(try store.removalRecord(now: now) == PhoneRemovalRecord(
            deviceId: "phone-1", deviceSecret: "s-phone-1", origin: HostedMail.current.origin, endsAt: now + 30 * 86_400
        ))
    }

    @Test func aPairingThatLostItsServerNamesTheHostedOne() throws {
        let store = SecurePairingStore(keychain: keychain)
        try store.savePairing(signedIn())
        try keychain.remove("srv")
        #expect(try store.removalRecord()?.origin == HostedMail.current.origin)
    }

    // MARK: Which erase is owed

    private func markers() -> (WipeStateStore, UserDefaults) {
        let defaults = UserDefaults(suiteName: suite)!
        return (WipeStateStore(defaults: defaults, keychain: keychain), defaults)
    }

    @Test func aSmallerEraseNeedsBothCopiesToAgree() throws {
        for damage: (UserDefaults) throws -> Void in [
            { $0.removeObject(forKey: "wipe.owed") }, { $0.set("other", forKey: "wipe.owed") },
            { $0.set("unpairAndContacts", forKey: "wipe.owed") },
            { _ in try keychain.remove("wipe.owed") }, { _ in try keychain.set("other", forKey: "wipe.owed") },
        ] {
            let (state, defaults) = markers()
            state.begin(hostileLocationEnabled: false, owed: .unpair)
            #expect(state.owed == .unpair)
            try damage(defaults)
            #expect(state.owed == .wipe)
        }
    }

    @Test func aFinishedEraseForgetsWhichItWas() throws {
        let (state, defaults) = markers()
        state.begin(hostileLocationEnabled: false, owed: .unpair)
        state.clear()
        #expect(defaults.string(forKey: "wipe.owed") == nil)
        #expect(try keychain.string(forKey: "wipe.owed") == nil)
        state.begin(hostileLocationEnabled: false)
        #expect(state.owed == .wipe)
    }

    /// A marker the Keychain will not give up still owes the unpair it named.
    @Test func aMarkerThatStaysKeepsItsErase() {
        let items = MemoryItemStore()
        let state = WipeStateStore(defaults: UserDefaults(suiteName: suite)!, keychain: KeychainStorage(items: items))
        state.begin(hostileLocationEnabled: false, owed: .unpair)
        items.failRemovesOf = ["wipe.inProgress"]
        state.clear()
        #expect(state.inProgress && state.owed == .unpair)
        items.failRemovesOf = []
        state.clear()
        #expect(!state.inProgress && items.keys.isEmpty)
    }

    @Test func anUnpairDoesNotSettleAFullWipe() async {
        let (state, _) = markers()
        let wipe = SecurityWipe(state: state)
        state.begin(hostileLocationEnabled: true)
        #expect(await wipe.run(steps: [WipeStep("a") {}], owed: .unpair) == .complete)
        #expect(wipe.owedErase == .wipe && state.attempts == 1 && state.hostileLocationWasEnabled)
        #expect(await wipe.run(steps: [WipeStep("a") { throw WipeStepFailure("x") }], owed: .unpair)
            == .incomplete(failedSteps: ["a"], willRetry: true))
        #expect(wipe.owedErase == .wipe && state.failedSteps.isEmpty)
    }

    /// A wipe asked for while an unpair is unfinished is a new erase, with its own three tries.
    @Test func aWipeAfterAnUnfinishedUnpairStartsItsOwnCount() {
        let (state, _) = markers()
        state.begin(hostileLocationEnabled: false, owed: .unpair)
        state.begin(hostileLocationEnabled: false, owed: .unpair)
        #expect(state.attempts == 2)
        state.begin(hostileLocationEnabled: false)
        #expect(state.attempts == 1 && state.owed == .wipe)
    }
}
