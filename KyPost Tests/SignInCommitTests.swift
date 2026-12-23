//
//  SignInCommitTests.swift
//  KyPost Tests
//
//  Saving a Krotri Account sign-in, stopped after every single write and with
//  every single write refused. Whatever happens, the next launch finds the old
//  state, the new one or a clean phone, and the server hears of every phone
//  that is not the one in use.
//

import Foundation
import Testing
@testable import KyPost

@MainActor
@Suite struct SignInCommitTests {
    /// How the phone stands before the sign-in.
    enum Before: CaseIterable { case empty, signedIn, signedInBehindUnlock }

    enum Stands: Equatable { case old, clean, new }

    private struct Disk {
        var keychain: [String: Data]
        var vault: [String: Data]
        var removals: [String: Data]
        var gated: [String: String]
        var defaults: [String: Any]
    }

    private let suite = "tests.\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let keychain = MemoryItemStore()
    private let vault = MemoryItemStore()
    private let removals = MemoryItemStore()
    private let gated = StubGatedStore()
    private let database: AppDatabase
    private var mail: EmailDAO { EmailDAO(modelContainer: database.container) }
    private let sent = Box<[String: String]>([:])
    private let online = Box(true)
    private let ring: PgpKeyring

    private static let account = SignInAccount(issuer: "https://id.krotri.app", orgId: "o", userId: "u", clientId: "kypost")
    private static let oldKey = "AABBCCDDEEFF00112233445566778899AABBCCDD"
    private static let phone = CreatedPhone(
        deviceId: "new", deviceSecret: "s-new", endsAt: Date(timeIntervalSince1970: 1_900_000_000)
    )

    init() throws {
        defaults = UserDefaults(suiteName: suite)!
        database = try AppDatabase(inMemory: true)
        ring = try #require(reopenPgpKeyring(V3Fixtures.ringBytes, inspector: GopenPGPCrypto()))
    }

    // MARK: Helpers

    private func makeGraph() throws -> SingletonGraph {
        let graph = try SingletonGraph(
            userDefaults: defaults, keychain: KeychainStorage(items: keychain), database: database,
            systemContactStore: MockSystemContactStore(), gatedStore: gated
        )
        graph.enrollmentVault = EnrollmentVault(
            keychain: vault, keyTag: "org.kysecurity.mail.tests.\(suite)", sealing: FakeKeySealing(), presence: PresenceContext()
        )
        graph.phoneRemoval = PhoneRemoval(store: PhoneRemovalStore(items: removals), gated: gated, transport: { [sent, online] request, _ in
            guard online.value else { throw URLError(.notConnectedToInternet) }
            sent.mutate {
                $0[request.value(forHTTPHeaderField: "X-Kypost-Device-Id") ?? ""] =
                    request.value(forHTTPHeaderField: "X-Kypost-Device-Secret") ?? ""
            }
            return (Data(#"{"ok":true}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        graph.credentialGateService.wireAtLaunch()
        return graph
    }

    private func pairing(_ id: String, account: SignInAccount? = account) -> Pairing {
        Pairing(
            sub: "u1", deviceSecret: "s-\(id)", srv: HostedMail.current.origin, registrationUrl: nil,
            pairingToken: "krotri", lastDeviceId: id, pairedAt: Date(timeIntervalSince1970: 1_800_000_000),
            signIn: account.map { PairedSignIn(account: $0, deviceId: id, endsAt: Date(timeIntervalSince1970: 1_900_000_000)) }
        )
    }

    private var newKeys: SignInCommit.Keys {
        .new(SignInKeys(
            account: Self.account, keyringVersion: "0b0c6a4e-7f1e-4d55-9a3c-2f5d1c1f0a11", keyVersion: 1,
            appKey: Data(0..<32), mailKeyring: V3Fixtures.ringBytes
        ), ring: ring, proof: "proof")
    }

    private func fillMail() async throws {
        try await mail.replaceFolderSnapshot(folder: "INBOX", emails: [Email(
            serverId: "m1", folder: "INBOX", senderName: "A", senderEmail: "a@x", subject: "s", body: "b",
            keywords: [], receivedAt: Date(), read: false, starred: false
        )])
    }

    /// A graph in the state `before` names, unlocked.
    private func prepare(_ before: Before, account: SignInAccount? = account) async throws -> SingletonGraph {
        // This build has started here before, so a signature on an unpaired phone is the person's own.
        write(Disk(keychain: [:], vault: [:], removals: [:], gated: [:], defaults: [SingletonGraph.ownersCheckedKey: true]))
        sent.value = [:]
        let graph = try makeGraph()
        guard before != .empty else { return graph }
        try graph.securePairingStore.savePairing(pairing("old", account: account))
        try graph.enrollmentVault.store(
            privateKey: Data("-----BEGIN PGP PRIVATE KEY BLOCK-----".utf8), identityFingerprint: Self.oldKey
        )
        if before == .signedInBehindUnlock {
            try graph.appLockStore.setLockEnabled(true)
            #expect(graph.credentialGateService.enable())
        }
        return graph
    }

    /// What exists only on this phone: the signature, a key verified by QR and a contact change not sent yet.
    private func writeByHand(_ graph: SingletonGraph) async throws {
        graph.mailSignatureStore.save(MailSignatureSettings(isOn: true, text: "Kind regards"))
        #expect(graph.recipientPinStore.pin(addresses: ["a@x"], publicKey: TestPgpFixtures.armoredPublic))
        try await graph.contactSyncRepository.saveContact(Contact(name: "Unsent", createdAt: Date(), updatedAt: Date()))
        graph.contactPendingDeletesStore.add("deleted-here")
    }

    private func isKept(_ graph: SingletonGraph) -> Bool {
        graph.mailSignatureStore.signature == "Kind regards" && graph.recipientPinStore.pin(for: "a@x") != nil
    }

    private func read() -> Disk {
        Disk(
            keychain: keychain.contents, vault: vault.contents, removals: removals.contents, gated: gated.items,
            defaults: defaults.persistentDomain(forName: suite) ?? [:]
        )
    }

    private func write(_ disk: Disk) {
        keychain.contents = disk.keychain
        vault.contents = disk.vault
        removals.contents = disk.removals
        gated.items = disk.gated
        defaults.removePersistentDomain(forName: suite)
        for (key, value) in disk.defaults { defaults.set(value, forKey: key) }
    }

    private func onEachWrite(_ change: (() -> Void)?) { for store in [keychain, vault, removals] { store.afterChange = change } }
    private func refuse(_ rule: ((String) -> Bool)?) { for store in [keychain, vault, removals] { store.refuses = rule } }

    private func stands(_ graph: SingletonGraph, _ label: Comment) throws -> Stands? {
        let key = try graph.enrollmentVault.storedHeader()?.identityFingerprint
        switch (graph.securePairingStore.signedInPhone, key) {
        case ("old", Self.oldKey): return .old
        case ("new", ring.activeFingerprint): return .new
        case (nil, nil):
            #expect(try graph.securePairingStore.storedSignIn() == .none && !graph.enrollmentVault.mayHoldKey, label)
            return .clean
        case (let phone, let key):
            Issue.record("phone \(phone ?? "none") with key \(key ?? "none"), \(label)")
            return nil
        }
    }

    /// The next launch, then the network, then the person unlocking (`left` was already left to the person): how the phone stands, and which phones
    /// the server was told to forget with their own secret.
    private func relaunch(_ label: Comment, left: Set<String> = []) async throws -> (stands: Stands?, told: Set<String>) {
        sent.value = [:]
        let environment = AppEnvironment(graph: try makeGraph())
        environment.makeWipeSteps = { _ in
            Issue.record("a full wipe, \(label)")
            return []
        }
        await environment.enforceWipeAtStartupOnce()
        #expect(environment.graph.securityWipe.owedErase == nil, label)
        let result = try stands(environment.graph, label)
        await environment.graph.phoneRemoval.run()
        await environment.graph.phoneRemoval.finishBehindUnlock()
        #expect(removals.keys.isEmpty, label)
        #expect(environment.graph.phoneRemoval.leftToThePerson.isSubset(of: left), label)
        #expect(sent.value.allSatisfy { $0.value == "s-\($0.key)" }, label)
        // What is left behind Face ID belongs to the phone in use.
        #expect(Set(gated.items.keys).isSubset(of: result == .new ? ["new"] : result == .old ? ["old"] : []), label)
        return (result, Set(sent.value.keys))
    }

    // MARK: Cut off

    /// The server's limit is 30 days; the record goes a little later, and not before.
    @Test func aPhoneWithoutAReadableEndIsNotOwedForever() async throws {
        let graph = try await prepare(.empty)
        online.value = false
        let start = Date()
        let phone = CreatedPhone(deviceId: "new", deviceSecret: "s-new", endsAt: nil)
        try graph.makeSignInCommit().began(phone, origin: HostedMail.current.origin)
        await graph.makeSignInCommit().gaveUp(phone, origin: HostedMail.current.origin)
        let end = try #require(try PhoneRemovalStore(items: removals).record(for: "new")).endsAt.timeIntervalSince(start)
        #expect(end > 31 * 86_400 && end < 33 * 86_400)
    }

    /// The app dies after any single write, from the exchange to the end.
    @Test(arguments: Before.allCases)
    func aSignInCutOffAnywhereIsOldCleanOrNew(before: Before) async throws {
        let graph = try await prepare(before)
        try await writeByHand(graph)
        var disks: [Disk] = []
        onEachWrite { disks.append(read()) }
        let commit = graph.makeSignInCommit()
        try commit.began(Self.phone, origin: HostedMail.current.origin)
        let recorded = disks.count
        try await commit.save(pairing("new"), keys: newKeys) { true }
        onEachWrite(nil)
        disks.append(read())
        #expect(recorded == 1 && disks.count > 12)

        var seen: [Stands] = []
        for (index, disk) in disks.enumerated() {
            let label: Comment = "after write \(index + 1) of \(disks.count)"
            write(disk)
            if before != .empty { try await fillMail() }
            let (stands, told) = try await relaunch(label)
            #expect(isKept(try makeGraph()), label)
            guard let stands else { continue }
            if seen.last != stands { seen.append(stands) }
            let old: Set<String> = before == .empty ? [] : ["old"]
            switch stands {
            case .old: #expect(told == ["new"], label)
            case .new: #expect(told == old, label)
            case .clean: #expect(told == old.union(["new"]), label)
            }
            // Mail stays exactly while the account does.
            let kept = try await mail.getFolder(folder: "INBOX")
            #expect(kept.count == (stands == .clean || before == .empty ? 0 : 1), label)
        }
        #expect(seen == (before == .empty ? [.clean, .new] : [.old, .clean, .new]))
    }

    // MARK: Refused writes

    /// Every write refused in turn: only that one, and that one with everything after it.
    @Test(arguments: Before.allCases, [false, true])
    func aRefusedWriteIsOldCleanOrNew(before: Before, andAllAfter: Bool) async throws {
        var outcomes: Set<String> = []
        var refused = 1
        while true {
            let label: Comment = "write \(refused) refused\(andAllAfter ? " and all after" : "")"
            let graph = try await prepare(before)
            graph.mailSignatureStore.save(MailSignatureSettings(isOn: true, text: "Kind regards"))
            let commit = graph.makeSignInCommit()
            try commit.began(Self.phone, origin: HostedMail.current.origin)
            var count = 0
            refuse { _ in
                count += 1
                return andAllAfter ? count >= refused : count == refused
            }
            online.value = false
            var failure: SignInCommit.Failure?
            do { try await commit.save(pairing("new"), keys: newKeys) { true } } catch { failure = error }
            refuse(nil)
            let reached = count >= refused
            if failure == .couldNotStart {
                online.value = true
                await commit.gaveUp(Self.phone, origin: HostedMail.current.origin)
                #expect(sent.value == ["new": "s-new"], label)
            }
            // One refusal alone never leaves the erase for later.
            if failure == .couldNotSave, !andAllAfter {
                #expect(try graph.securityWipe.owedErase == nil && stands(graph, label) == .clean, label)
            }
            // The one try of a phone that could not be recorded was made offline: the person is asked to.
            let left = graph.phoneRemoval.leftToThePerson
            online.value = true
            let (stands, told) = try await relaunch(label, left: left)
            #expect(try makeGraph().mailSignatureStore.signature == "Kind regards", label)
            let old: Set<String> = before == .empty ? [] : ["old"]
            switch failure {
            case nil:
                #expect(stands == .new && told == old, label)
                outcomes.insert("saved")
            case .couldNotStart:
                #expect(stands == (before == .empty ? .clean : .old), label)
                outcomes.insert("not started")
            case .couldNotSave:
                #expect(stands == .clean && told.union(left) == old.union(["new"]), label)
                outcomes.insert("not saved")
            default: Issue.record("\(String(describing: failure)), \(label)")
            }
            guard reached else { break }
            refused += 1
        }
        #expect(refused > 12 && outcomes == ["saved", "not started", "not saved"])
    }

    // MARK: Saved

    @Test func aSavedSignInRemovesTheOldPhoneAndKeepsTheMail() async throws {
        let graph = try await prepare(.signedIn)
        try await fillMail()
        let commit = graph.makeSignInCommit()
        try commit.began(Self.phone, origin: HostedMail.current.origin)
        // While the attempt goes on nobody removes its phone.
        await graph.phoneRemoval.run()
        #expect(sent.value.isEmpty && removals.keys == ["new"])
        try await commit.save(pairing("new"), keys: newKeys) { true }
        #expect(try graph.securePairingStore.loadPairing() == pairing("new"))
        #expect(graph.enrollmentVault.signInProof == "proof" && graph.enrollmentVault.pendingReport != nil)
        #expect(!graph.wipeStateStore.inProgress && removals.keys == ["old"])
        await graph.phoneRemoval.run()
        #expect(sent.value == ["old": "s-old"])
        #expect(try await mail.getFolder(folder: "INBOX").count == 1)
        // The hold is over: a later removal of this phone is sent.
        _ = await graph.makeAccountExit().run(removingContacts: false)
        await graph.phoneRemoval.run()
        #expect(sent.value == ["old": "s-old", "new": "s-new"])
    }

    @Test func aKeyThatFailedTheChecksGoes() async throws {
        let graph = try await prepare(.signedIn)
        let commit = graph.makeSignInCommit()
        try commit.began(Self.phone, origin: HostedMail.current.origin)
        graph.enrollmentVault.markTeardownReport()
        EnrollmentSession.shared.put(armoredKey: "k")
        try await commit.save(pairing("new"), keys: .none) { true }
        #expect(!EnrollmentSession.shared.isHeld)
        #expect(graph.securePairingStore.signedInPhone == "new" && !graph.enrollmentVault.mayHoldKey)
        #expect(graph.enrollmentVault.pendingReport == nil && graph.enrollmentVault.teardownReport == nil)
    }

    @Test func theNewSecretWaitsBehindTheSameLock() async throws {
        let graph = try await prepare(.signedInBehindUnlock)
        let commit = graph.makeSignInCommit()
        try commit.began(Self.phone, origin: HostedMail.current.origin)
        #expect(try PhoneRemovalStore(items: removals).record(for: "new")?.deviceSecret == nil)
        #expect(gated.items == ["old": "s-old", "new": "s-new"])
        try await commit.save(pairing("new"), keys: newKeys) { true }
        #expect(gated.items["new"] == "s-new")
        #expect(try KeychainStorage(items: keychain).string(forKey: "deviceSecret") == "")
    }

    // MARK: Not saved

    @Test(arguments: [false, true])
    func anAttemptGivenUpRemovesItsPhone(wasRecorded: Bool) async throws {
        let graph = try await prepare(.signedInBehindUnlock)
        let commit = graph.makeSignInCommit()
        if !wasRecorded { refuse { _ in true } }
        let began = (try? commit.began(Self.phone, origin: HostedMail.current.origin)) != nil
        #expect(began == wasRecorded)
        await commit.gaveUp(Self.phone, origin: HostedMail.current.origin)
        refuse(nil)
        #expect(sent.value == ["new": "s-new"])
        #expect(graph.phoneRemoval.leftToThePerson.isEmpty)
        #expect(graph.securePairingStore.signedInPhone == "old")
        if wasRecorded { #expect(gated.items == ["old": "s-old"] && removals.keys.isEmpty) }
    }

    @Test func aFailedSaveRemovesBothPhonesAtOnce() async throws {
        let graph = try await prepare(.signedIn)
        let commit = graph.makeSignInCommit()
        try commit.began(Self.phone, origin: HostedMail.current.origin)
        vault.failWrites = true
        await #expect(throws: SignInCommit.Failure.couldNotSave) {
            try await commit.save(pairing("new"), keys: newKeys) { true }
        }
        #expect(sent.value == ["old": "s-old", "new": "s-new"] && removals.keys.isEmpty)
        #expect(graph.securityWipe.owedErase == nil)
    }

    /// A signed-out phone with what the person wrote still on it.
    private func stoppedHalfway() async throws -> SingletonGraph {
        let graph = try await prepare(.signedIn)
        try await writeByHand(graph)
        let commit = graph.makeSignInCommit()
        try commit.began(Self.phone, origin: HostedMail.current.origin)
        vault.failWrites = true
        await #expect(throws: SignInCommit.Failure.couldNotSave) {
            try await commit.save(pairing("new"), keys: newKeys) { true }
        }
        vault.failWrites = false
        #expect(try graph.securePairingStore.storedSignIn() == .none && isKept(graph))
        return graph
    }

    private func signIn(_ next: Pairing, on graph: SingletonGraph) async throws {
        let commit = graph.makeSignInCommit()
        try commit.began(Self.phone, origin: HostedMail.current.origin)
        try await commit.save(next, keys: .none) { true }
    }

    @Test func whatOnlyThisPhoneHasWaitsForTheSamePerson() async throws {
        let graph = try await stoppedHalfway()
        try await signIn(pairing("new"), on: graph)
        #expect(isKept(graph))
        #expect(await graph.contactSyncRepository.unsyncedChangeCount() == 2)
        // Leaving on purpose still takes it.
        _ = await graph.makeAccountExit().run(removingContacts: false)
        #expect(!isKept(graph) && graph.mailSignatureStore.signature.isEmpty && graph.recipientPinStore.all().isEmpty)
        #expect(graph.mailSignatureStore.keptFor == nil)
    }

    @Test func anotherPersonNeverFindsIt() async throws {
        let graph = try await stoppedHalfway()
        var other = pairing("new")
        other.sub = "u2"
        try await signIn(other, on: graph)
        #expect(graph.mailSignatureStore.signature.isEmpty && graph.recipientPinStore.all().isEmpty)
        #expect(graph.mailSignatureStore.keptFor == MailAccount(other))

        // Paired by QR instead: that erases it first.
        let byLink = try await stoppedHalfway()
        #expect(await byLink.deviceRegistrationService.previousKeyRemains())
        #expect(await byLink.deviceRegistrationService.onAccountReplaced?(MailAccount(sub: "someone else", srv: server)) == true)
        #expect(byLink.mailSignatureStore.signature.isEmpty && byLink.recipientPinStore.all().isEmpty)
        #expect(await !byLink.deviceRegistrationService.previousKeyRemains())
    }

    @Test func whatNobodyIsNamedForGoes() async throws {
        let graph = try await prepare(.signedIn)
        try await writeByHand(graph)
        graph.wipeStateStore.begin(hostileLocationEnabled: false, owed: .signIn)
        _ = try await relaunch("no owner")
        let after = try makeGraph()
        #expect(after.mailSignatureStore.signature.isEmpty && after.recipientPinStore.all().isEmpty)
    }

    /// A phone paired by QR refreshes its registration, and the Keychain refuses one write: it is unpaired, but
    /// what only it has still names its owner.
    private func lostWhileRefreshing() async throws -> SingletonGraph {
        let graph = try await prepare(.signedIn, account: nil)
        try await writeByHand(graph)
        try await fillMail()
        graph.httpClient = stubClient(json: #"{"ok": true, "deviceId": "old", "deviceSecret": "s-2"}"#)
        var refused = false
        refuse { key in
            guard key == "srv", !refused else { return false }
            refused = true
            return true
        }
        _ = await graph.deviceRegistrationService.reregisterIfPaired(deviceToken: "apns")
        refuse(nil)
        #expect(try refused && graph.securePairingStore.storedSignIn() == .none)
        return graph
    }

    /// The paired server, written another way.
    nonisolated static let sameServer = ["HTTPS://" + host.uppercased(), "https://\(host):443", "https://\(host)/"]
    nonisolated static let otherServers = [
        "https://\(host):8443", "https://\(host)/other", "http://\(host)", "https://other.example",
    ]
    nonisolated private static let host = String(HostedMail.current.origin.dropFirst("https://".count))

    private func pairByLink(
        _ sub: String, srv: String = HostedMail.current.origin, on graph: SingletonGraph
    ) async {
        let connections = StubPairingConnections(client: stubClient(json: #"{"ok": true, "deviceId": "d", "deviceSecret": "s"}"#))
        graph.deviceRegistrationService.makePairingConnection = { connections.make(host: $0, pin: $1) }
        _ = await graph.deviceRegistrationService.pair(
            params: PairingParams(sub: sub, srv: srv, pt: "pt"), deviceToken: "apns"
        )
        let stored = (try? graph.securePairingStore.loadPairing()) ?? nil
        #expect(stored?.sub == sub && stored?.srv == srv)
    }

    @Test(arguments: [false, true])
    func aRefusedRefreshKeepsWhatOnlyThisPhoneHas(relaunched: Bool) async throws {
        var graph = try await lostWhileRefreshing()
        if relaunched {
            let environment = AppEnvironment(graph: try makeGraph())
            await environment.enforceWipeAtStartupOnce()
            #expect(environment.startupWipeVerdict == .settled(.complete))
            #expect(try await mail.getFolder(folder: "INBOX").isEmpty)
            graph = environment.graph
        }
        #expect(isKept(graph))
        await pairByLink("u1", on: graph)
        #expect(isKept(graph) && graph.securityWipe.owedErase == nil && !graph.enrollmentVault.mayHoldKey)
        // Leaving on purpose still takes it.
        _ = await graph.makeAccountExit().run(removingContacts: false)
        #expect(graph.mailSignatureStore.signature.isEmpty && graph.recipientPinStore.all().isEmpty)
    }

    @Test(arguments: sameServer)
    func aRefusedRefreshKeepsThemHoweverTheServerIsWritten(srv: String) async throws {
        let graph = try await lostWhileRefreshing()
        await pairByLink("u1", srv: srv, on: graph)
        #expect(isKept(graph))
    }

    @Test(arguments: otherServers)
    func aRefusedRefreshLeavesNothingToTheSameNameElsewhere(srv: String) async throws {
        let graph = try await lostWhileRefreshing()
        await pairByLink("u1", srv: srv, on: graph)
        #expect(graph.mailSignatureStore.signature.isEmpty && graph.recipientPinStore.all().isEmpty)
    }

    /// Pairing over a pairing that is still here.
    @Test(arguments: sameServer + otherServers)
    func onlyAnotherServerReplacesTheAccount(srv: String) async throws {
        let graph = try await prepare(.signedIn, account: nil)
        try await writeByHand(graph)
        try await fillMail()
        graph.pushSettingsStore.lastRegisteredAt = Date()
        await pairByLink("u1", srv: srv, on: graph)
        let isSame = Self.sameServer.contains(srv)
        #expect(isKept(graph) == isSame && graph.enrollmentVault.mayHoldKey == isSame)
        #expect(try await mail.getFolder(folder: "INBOX").isEmpty == !isSame)
    }

    /// The erase before the same person's pairing is cut off: the next launch keeps their things too.
    @Test func aCutOffReplacementStillKeepsThem() async throws {
        let graph = try await lostWhileRefreshing()
        vault.failRemoves = true
        let me = MailAccount(sub: "u1", srv: HostedMail.current.origin)
        #expect(await graph.deviceRegistrationService.onAccountReplaced?(me) == false)
        #expect(graph.securityWipe.owedErase == .signIn)
        vault.failRemoves = false
        let environment = AppEnvironment(graph: try makeGraph())
        await environment.enforceWipeAtStartupOnce()
        #expect(environment.startupWipeVerdict == .settled(.complete) && isKept(environment.graph))
    }

    @Test func aRefusedRefreshLeavesNothingToSomeoneElse() async throws {
        let graph = try await lostWhileRefreshing()
        await pairByLink("u2", on: graph)
        #expect(graph.mailSignatureStore.signature.isEmpty && graph.recipientPinStore.all().isEmpty)
        #expect(graph.mailSignatureStore.keptFor == nil)
        #expect(try await mail.getFolder(folder: "INBOX").isEmpty)
    }

    /// Any error, not only a Keychain that is not open yet, leaves everything closed until it answers.
    @Test(arguments: [errSecInteractionNotAllowed, errSecIO, errSecAuthFailed], [false, true])
    func anUnreadableKeychainNeverSaysNothingIsOwed(status: OSStatus, onlyTheRecords: Bool) async throws {
        let before = try await prepare(.signedIn)
        before.phoneRemoval.remember(try #require(try before.securePairingStore.removalRecord()))
        let environment = AppEnvironment(graph: try makeGraph())
        environment.makeWipeSteps = { _ in [] }
        let environmentGraph = environment.graph
        environment.makeGraphAfterWipe = { environmentGraph }
        let store = onlyTheRecords ? removals : keychain
        store.readStatus = status
        store.failReads = true
        for _ in 0..<2 {
            await environment.enforceWipeAtStartupOnce()
            #expect(environment.startupWipeVerdict == .pending)
            #expect(await !environment.mayWork())
        }
        store.failReads = false
        #expect(await environment.mayWork())
        #expect(environment.startupWipeVerdict == .settled(.complete))
    }

    /// The marker's copy in the defaults is lost and the one in the Keychain does not answer.
    @Test func anUnreadableMarkerIsNotNoMarker() async throws {
        let before = try await prepare(.signedIn)
        before.wipeStateStore.begin(hostileLocationEnabled: false, owed: .unpair)
        let marker = "wipe.inProgress"
        defaults.removeObject(forKey: marker)
        keychain.failReadsOf = [marker]
        let environment = AppEnvironment(graph: try makeGraph())
        environment.makeWipeSteps = { _ in [] }
        let graph = environment.graph
        environment.makeGraphAfterWipe = { graph }
        await environment.enforceWipeAtStartupOnce()
        #expect(environment.startupWipeVerdict == .pending)
        keychain.failReadsOf = []
        #expect(await environment.mayWork())
        #expect(environment.startupWipeVerdict == .settled(.complete))
    }

    @Test func anEndedAttemptChangesNothing() async throws {
        let graph = try await prepare(.signedIn)
        let before = keychain.contents
        await #expect(throws: SignInCommit.Failure.stopped) {
            try await graph.makeSignInCommit().save(pairing("new"), keys: newKeys) { false }
        }
        #expect(keychain.contents == before && removals.keys.isEmpty && !graph.wipeStateStore.inProgress)
    }

    @Test func onlyTheSameAccountOrAnEmptyPhoneIsAccepted() async throws {
        let empty = try await prepare(.empty)
        #expect(empty.makeSignInCommit().accepts(nil) && empty.makeSignInCommit().accepts(Self.account))
        // A key whose pairing is gone may be anyone's.
        try empty.enrollmentVault.store(privateKey: Data("k".utf8), identityFingerprint: Self.oldKey)
        #expect(!empty.makeSignInCommit().accepts(Self.account))

        var other = Self.account
        other.userId = "someone else"
        let signedIn = try await prepare(.signedIn, account: other)
        #expect(signedIn.makeSignInCommit().accepts(nil) && signedIn.makeSignInCommit().accepts(other))
        let before = keychain.contents
        await #expect(throws: SignInCommit.Failure.anotherAccount) {
            try await signedIn.makeSignInCommit().save(pairing("new"), keys: newKeys) { true }
        }
        #expect(keychain.contents == before && removals.keys.isEmpty)

        let byLink = try await prepare(.signedIn, account: nil)
        #expect(!byLink.makeSignInCommit().accepts(nil) && !byLink.makeSignInCommit().accepts(Self.account))

        let owed = try await prepare(.signedIn)
        #expect(owed.makeSignInCommit().accepts(Self.account))
        owed.wipeStateStore.begin(hostileLocationEnabled: false, owed: .unpair)
        #expect(!owed.makeSignInCommit().accepts(Self.account))
        owed.wipeStateStore.clear()
        keychain.failReads = true
        #expect(!owed.makeSignInCommit().accepts(nil))
        keychain.failReads = false
        try KeychainStorage(items: keychain).set("{", forKey: "signIn")
        #expect(!owed.makeSignInCommit().accepts(nil))
    }
}
