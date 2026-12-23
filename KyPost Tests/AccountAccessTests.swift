//
//  AccountAccessTests.swift
//  KyPost Tests
//
//  What a refused, signed-in phone does: which answers pause it, the only one that
//  erases it, and what a message being written goes through meanwhile.
//

import Foundation
import Testing
@testable import KyPost

@MainActor
@Suite struct AccountAccessTests {
    typealias Reply = (status: Int, body: String)

    private static let expired: Reply = (401, #"{"error":"x","code":"session_expired"}"#)
    private static let revoked: Reply = (401, #"{"error":"x","code":"device_revoked"}"#)
    private static let organization: Reply = (403, #"{"error":"x","code":"org_not_active"}"#)
    private static let plain: Reply = (401, #"{"error":"unauthorized"}"#)
    private static let pull = "/api/notifications/native/pull"
    private static let settings = "/api/settings/mail"
    private static let valid: [String: Reply] = [pull: (200, #"{"cursor":7,"notifications":[]}"#), settings: (200, #"{"conversations":true}"#)]

    private let defaults = UserDefaults(suiteName: "tests.\(UUID().uuidString)")!
    private let store = SecurePairingStore(keychain: KeychainStorage(items: MemoryItemStore()))
    private let replies = Box<[String: Reply]>(valid)
    private let sent = Box<[URLRequest]>([])
    private let erased = Box(0)
    private let lifted = Box(0)
    private let locked = Box(false)
    private let clock = Box(Date())
    private let duringProbe = Box<(@Sendable () async -> Void)?>(nil)

    private func pair(_ id: String, user: String = "u1", signedIn: Bool = true, srv: String = server) throws {
        let account = SignInAccount(issuer: "https://id.krotri.app", orgId: "o", userId: user, clientId: "kypost")
        try store.savePairing(Pairing(
            sub: user, deviceSecret: "s-\(id)", srv: srv, registrationUrl: nil, pairingToken: "krotri", lastDeviceId: id,
            pairedAt: Date(), signIn: signedIn ? PairedSignIn(account: account, deviceId: id, endsAt: Date().addingTimeInterval(9_000)) : nil
        ))
    }

    private var transport: HTTPClient.Transport {
        { [sent, replies, duringProbe] request in
            sent.mutate { $0.append(request) }
            await duringProbe.value?()
            guard let reply = replies.value[request.url!.path()] else { throw URLError(.timedOut) }
            return (Data(reply.body.utf8), HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func makeAccess() -> AccountAccess {
        let access = AccountAccess(
            defaults: defaults, phone: { [store] in store.signedInPhone },
            credentials: { [store, locked] in locked.value ? nil : (try? store.loadActivePairing()) ?? nil },
            transport: transport, now: { [clock] in clock.value }
        )
        access.erase = { [erased] in erased.mutate { $0 += 1 } }
        access.onLifted = { [lifted] in lifted.mutate { $0 += 1 } }
        return access
    }

    private func answer(_ first: Reply?, _ second: Reply?) {
        replies.mutate {
            $0[Self.pull] = first
            $0[Self.settings] = second
        }
    }

    private func request(_ path: String, device: String = "one") -> URLRequest {
        var request = URLRequest(url: URL(string: server + path)!)
        request.setValue(device, forHTTPHeaderField: "X-Kypost-Device-Id")
        request.setValue("s-\(device)", forHTTPHeaderField: "X-Kypost-Device-Secret")
        return request
    }

    private func refuse(_ access: AccountAccess, _ reply: Reply, device: String = "one") {
        let request = request("/api/mail", device: device)
        access.saw(Data(reply.body.utf8), HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: nil)!, for: request)
    }

    // MARK: The check

    /// Every pair of answers. Erasing takes two `device_revoked`, lifting two answers only the server gives.
    @Test func whatEachPairOfAnswersMeans() async throws {
        let answers: [(name: String, reply: Reply?, valid: (first: Reply, second: Reply)?)] = [
            ("valid", nil, (Self.valid[Self.pull]!, Self.valid[Self.settings]!)), ("expired", Self.expired, nil),
            ("revoked", Self.revoked, nil), ("organization", Self.organization, nil), ("plain", Self.plain, nil),
            ("offline", nil, nil), ("html", (200, "<html>Sign in to Wi-Fi</html>"), nil), ("empty", (200, "{}"), nil),
            ("busy", (503, "{}"), nil), ("slow down", (429, "{}"), nil), ("not found", (404, "{}"), nil),
            ("code without its status", (403, Self.revoked.body), nil), ("code on success", (200, Self.revoked.body), nil),
        ]
        for before in [nil, AccountAccess.Pause.signIn, .organization] {
            for first in answers {
                for second in answers {
                    try pair("one")
                    defaults.removeObject(forKey: AccountAccess.key)
                    erased.value = 0
                    lifted.value = 0
                    let access = makeAccess()
                    if let before {
                        answer(before == .signIn ? Self.expired : Self.organization, nil)
                        await access.check()
                        #expect(access.pause == before)
                    }
                    answer(first.valid?.first ?? first.reply, second.valid?.second ?? second.reply)
                    await access.check()

                    let names = [first.name, second.name]
                    let expected: AccountAccess.Pause? = if names.contains("revoked") || names.contains("expired") || names == ["plain", "plain"] {
                        .signIn
                    } else if names.contains("organization") {
                        .organization
                    } else if names == ["valid", "valid"] {
                        nil
                    } else {
                        before
                    }
                    let label: Comment = "\(names), paused before: \(String(describing: before))"
                    #expect(access.pause == expected, label)
                    #expect(erased.value == (names == ["revoked", "revoked"] ? 1 : 0), label)
                    #expect(lifted.value == (before != nil && names == ["valid", "valid"] ? 1 : 0), label)
                    #expect(store.signedInPhone == "one", label)
                }
            }
        }
    }

    @Test func aSignInDuringTheCheckIsNotJudgedByItsAnswers() async throws {
        try pair("one")
        let access = makeAccess()
        answer(Self.revoked, Self.revoked)
        duringProbe.value = { @MainActor in try? pair("two") }
        await access.check()
        #expect(erased.value == 0 && access.pause == nil)
    }

    @Test func aLockedAppAsksAndErasesNothing() async throws {
        try pair("one")
        let access = makeAccess()
        answer(Self.revoked, Self.revoked)
        locked.value = true
        await access.check()
        #expect(sent.value.isEmpty && erased.value == 0)
        // Locked while the answers were on their way.
        locked.value = false
        duringProbe.value = { [locked] in locked.value = true }
        await access.check()
        #expect(sent.value.count == 2 && erased.value == 0)
    }

    // MARK: The app's own requests

    @Test func aRefusalWithAReasonPausesAtOnceAndOutlivesTheApp() async throws {
        for (reply, pause) in [(Self.expired, AccountAccess.Pause.signIn), (Self.revoked, .signIn), (Self.organization, .organization)] {
            try pair("one")
            defaults.removeObject(forKey: AccountAccess.key)
            answer(nil, nil)
            let access = makeAccess()
            var paused = 0
            access.onPaused = { paused += 1 }
            refuse(access, reply)
            #expect(access.pause == pause && paused == 1)
            await access.check()
            #expect(access.pause == pause && makeAccess().pause == pause)
            #expect(erased.value == 0)
            // Another phone, which is what a new sign-in makes, is not paused.
            try pair("two")
            #expect(access.pause == nil && makeAccess().pause == nil)
        }
    }

    @Test func aRefusalWithoutAReasonOnlyAsksAndNotTooOften() async throws {
        try pair("one")
        let access = makeAccess()
        refuse(access, Self.plain)
        #expect(access.pause == nil)
        await access.check()
        let asked = sent.value.count
        #expect(asked >= 2 && access.pause == nil)
        refuse(access, Self.plain)
        try await Task.sleep(for: .milliseconds(50))
        #expect(sent.value.count == asked)
        clock.mutate { $0 += AccountAccess.askAgain }
        refuse(access, Self.plain)
        for _ in 0..<200 where sent.value.count == asked { try await Task.sleep(for: .milliseconds(5)) }
        #expect(sent.value.count > asked)
    }

    @Test func whatIsNotThisSignedInPhoneIsNotJudged() async throws {
        try pair("one")
        let access = makeAccess()
        refuse(access, Self.revoked, device: "earlier")
        #expect(access.pause == nil)
        try pair("one", signedIn: false)
        refuse(access, Self.revoked)
        #expect(access.pause == nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(sent.value.isEmpty)
    }

    /// A refusal that arrives while a check runs is newer than its answers.
    @Test func aNewerRefusalIsNotOverruled() async throws {
        try pair("one")
        let access = makeAccess()
        refuse(access, Self.expired)
        let first = Box(true)
        let stillPaused = Box(true)
        duringProbe.value = { @MainActor [replies] in
            stillPaused.mutate { $0 = $0 && access.pause == .signIn }
            guard first.value else { return }
            first.value = false
            // The answers on their way are the good ones; what is asked next is refused.
            let old = replies.value
            refuse(access, Self.expired)
            replies.value = old
        }
        await access.check()
        // Asked once more, and that answer counts.
        #expect(sent.value.count == 4 && stillPaused.value && access.pause == nil && lifted.value == 1)
    }

    @Test func aPausedPhoneSendsNothingButGoodbyesAndApprovals() async throws {
        try pair("one")
        let access = makeAccess()
        let client = HTTPClient(transport: transport).watched(by: access)
        replies.mutate { for path in ["/api/mail", "/api/mfa/approve", "/api/notifications/native/deregister"] { $0[path] = (200, "{}") } }
        func get(_ path: String, device: String = "one") async throws {
            _ = try await client.get([String: String].self, url: URL(string: server + path)!, headers: RelayAuth(deviceId: device, deviceSecret: "s").headerFields)
        }
        func download(_ path: String) async throws {
            _ = try await client.getData(url: URL(string: server + path)!, headers: RelayAuth(deviceId: "one", deviceSecret: "s").headerFields)
        }
        try await get("/api/mail")
        try await download("/api/mail")
        answer(nil, nil)
        refuse(access, Self.organization)
        await access.check()
        sent.value = []
        await #expect(throws: NetworkError.unauthorized) { try await get("/api/mail") }
        await #expect(throws: NetworkError.unauthorized) { try await download("/api/mail") }
        #expect(sent.value.isEmpty)
        try await get("/api/mfa/approve")
        try await get("/api/notifications/native/deregister")
        // Another phone's request is not held.
        try await get("/api/mail", device: "two")
        #expect(sent.value.count == 3)
    }

    /// A download is judged like any other request.
    @Test func aRefusedDownloadPauses() async throws {
        try pair("one")
        let access = makeAccess()
        answer(nil, nil)
        replies.mutate { $0["/api/mail"] = Self.organization }
        let client = HTTPClient(transport: transport).watched(by: access)
        _ = try? await client.getData(url: URL(string: server + "/api/mail")!, headers: RelayAuth(deviceId: "one", deviceSecret: "s").headerFields)
        #expect(access.pause == .organization)
    }

    // MARK: A message being written

    private func makeCompose(_ client: HTTPClient) throws -> ComposeViewModel {
        let database = try AppDatabase(inMemory: true)
        let contacts = ContactsViewModel(repository: ContactSyncRepository(
            client: ContactSyncClient(httpClient: stubClient()), contactDAO: ContactDAO(modelContainer: database.container),
            cursorStore: ContactCursorStore(defaults: defaults), pendingDeletesStore: ContactPendingDeletesStore(defaults: defaults),
            securePairingStore: store
        ), settingsStore: ContactsSettingsStore(defaults: defaults))
        let compose = ComposeViewModel(
            sendEmail: SendEmailUseCase(repository: MailRepository(
                securePairingStore: store, emailDAO: EmailDAO(modelContainer: database.container), httpClient: client
            )),
            contacts: contacts, pgp: PgpSendService(client: PgpSendClient(httpClient: stubClient()), securePairingStore: store),
            isLocked: { false }, debounceInterval: .zero
        )
        compose.to = [RecipientToken(address: "grace@example.com")]
        compose.subject = "Not sent yet"
        compose.body = AttributedString("Dear Grace")
        return compose
    }

    /// Unsent mail survives the pause and the same person's new sign-in, and no one else's sign-in sends it.
    @Test(arguments: ["u1", "u2"])
    func unsentMailWaitsForTheSamePerson(next: String) async throws {
        try pair("one")
        let access = makeAccess()
        let answering = transport
        let client = HTTPClient { request in
            if request.value(forHTTPHeaderField: "X-Kypost-Device-Id") == "one" {
                _ = try? await answering(request)
                return (Data(Self.expired.body.utf8), HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
            }
            _ = try? await answering(request)
            return (Data(#"{"ok":true}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }.watched(by: access)
        answer(Self.expired, Self.expired)
        let compose = try makeCompose(client)
        let noTraits: RichTextHTML.FontTraits = { _ in (false, false) }

        await compose.send(fontTraits: noTraits)
        await access.check()
        #expect(access.pause == .signIn && erased.value == 0)
        #expect(!compose.didSend && !compose.sendOutcomeUnknown)
        #expect(compose.subject == "Not sent yet" && String(compose.body.characters) == "Dear Grace")

        try pair("two", user: next)
        access.signedIn()
        compose.refreshAccount()
        sent.value = []
        #expect(access.pause == nil && compose.subject == "Not sent yet")
        await compose.send(fontTraits: noTraits)
        #expect(compose.didSend == (next == "u1") && compose.accountLeft == (next != "u1"))
        #expect(sent.value.isEmpty == (next != "u1"))
    }

    // MARK: A removed account

    @Test func aRemovedAccountLeavesNothingAndSaysSo() async throws {
        let (suite, items, removals, vault) = ("tests.\(UUID().uuidString)", MemoryItemStore(), MemoryItemStore(), MemoryItemStore())
        let database = try AppDatabase(inMemory: true)
        let told = Box(0)
        @MainActor func makeGraph() throws -> SingletonGraph {
            let gated = StubGatedStore()
            let graph = try SingletonGraph(
                userDefaults: UserDefaults(suiteName: suite)!, keychain: KeychainStorage(items: items), database: database,
                systemContactStore: MockSystemContactStore(), gatedStore: gated
            )
            graph.enrollmentVault = EnrollmentVault(
                keychain: vault, keyTag: "org.kysecurity.mail.tests.\(suite)", sealing: FakeKeySealing(), presence: PresenceContext()
            )
            graph.phoneRemoval = PhoneRemoval(store: PhoneRemovalStore(items: removals), gated: gated, transport: { request, _ in
                told.mutate { $0 += 1 }
                return (Data(Self.revoked.body.utf8), HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
            })
            return graph
        }
        let environment = AppEnvironment(graph: try makeGraph())
        environment.makeGraphAfterWipe = { try makeGraph() }
        let old = environment.graph
        try pair("one", srv: HostedMail.current.origin)
        try old.securePairingStore.savePairing(try #require(try store.loadPairing()))
        try old.enrollmentVault.store(privateKey: Data("key".utf8), identityFingerprint: "AABB")
        old.mailSignatureStore.save(MailSignatureSettings(isOn: true, text: "Kind regards"))
        let mail = EmailDAO(modelContainer: database.container)
        try await mail.replaceFolderSnapshot(folder: "INBOX", emails: [Email(
            serverId: "m1", folder: "INBOX", senderName: "A", senderEmail: "a@x", subject: "s", body: "b",
            keywords: [], receivedAt: Date(), read: false, starred: false
        )])
        try await old.contactSyncRepository.saveContact(Contact(name: "Ada", createdAt: Date(), updatedAt: Date()))

        await environment.eraseRemovedAccount()

        let new = environment.graph
        #expect(new !== old && environment.wipeNotice == nil)
        #expect(new.securePairingStore.signedInPhone == nil && !new.enrollmentVault.mayHoldKey)
        #expect(new.mailSignatureStore.signature.isEmpty && !new.wipeStateStore.inProgress)
        #expect(try await mail.getFolder(folder: "INBOX").isEmpty)
        #expect(try await ContactDAO(modelContainer: database.container).listAll().isEmpty)
        #expect(environment.removedNotice?.contains("was removed from your") == true)
        #expect(told.value > 0 && removals.keys.isEmpty)
    }
}
