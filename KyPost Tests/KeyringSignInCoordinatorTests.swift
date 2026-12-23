//
//  KeyringSignInCoordinatorTests.swift
//  KyPost Tests
//
//  A whole Krotri Account sign-in against a server that seals as the real one
//  does, and everything that can happen in the middle of it.
//

import CryptoKit
import Foundation
import Testing
@testable import KyPost

@MainActor
@Suite struct KeyringSignInCoordinatorTests {
    /// Every place an attempt waits.
    enum Point: String, CaseIterable {
        case start = "/api/auth/native/oidc/start"
        case browser
        case exchange = "/api/auth/native/oidc/exchange"
        case binding = "/api/auth/sso/keyring-binding"
        case keys = "/api/pgp/bootstrap"
    }

    private enum Refusal: Error { case offline }

    /// The hosted server and the sign-in page.
    @MainActor
    private final class Server {
        let mail = HostedMail.current
        let appKey = Data(repeating: 9, count: 32)
        let keyringVersion = "26142ca4-a93c-4dc3-b314-dad35b7fb82f"
        var user = "usr-1"
        var bindingUser: String?
        var sendsKey = true
        /// What the server says about it, when not the truth.
        var delivered: Bool?
        var saysDelivered = true
        /// Replaces fields of the exchange's reply; nil leaves one out.
        var exchangeChanges: [String: Any?] = [:]
        var expectsHandoff = true
        var damagesKey = false
        var device = "new"
        var wrapped = Data()
        var fingerprint = ""
        var v6 = "v6"
        var hasIdentity = true
        /// Runs before the answer to a call.
        var before: [Point: @MainActor () async -> Void] = [:]
        var status: [Point: Int] = [:]
        var offline = false
        private(set) var seen: [Point] = []
        private(set) var made: Set<String> = []
        private(set) var gone: [String: String] = [:]
        private var publicKey = ""

        func answer(_ request: URLRequest) async throws -> (Int, Data) {
            let path = request.url!.path()
            if path == "/api/notifications/native/deregister" {
                guard !offline else { throw Refusal.offline }
                gone[request.value(forHTTPHeaderField: "X-Kypost-Device-Id")!] = request.value(forHTTPHeaderField: "X-Kypost-Device-Secret")
                return (200, Data(#"{"ok":true}"#.utf8))
            }
            let point = Point(rawValue: path)!
            seen.append(point)
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] } ?? [:]
            if point == .exchange, status[point] == nil { made.insert(device) }
            let now = device
            await before[point]?()
            if let status = status[point] {
                if status == 0 { throw Refusal.offline }
                return (status, Data("{}".utf8))
            }
            switch point {
            case .browser: fatalError()
            case .start:
                publicKey = body["keyring_pk"]!
                var url = URLComponents(string: mail.issuer + "/oauth/authorize")!
                url.queryItems = [
                    "client_id": "kypost", "redirect_uri": mail.redirectURI, "state": "st", "nonce": "no",
                    "code_challenge": body["code_challenge"]!, "code_challenge_method": "S256", "keyring_pk": publicKey,
                ].map { URLQueryItem(name: $0.key, value: $0.value) }
                return json(["authorize_url": url.string!, "state": "st"])
            case .exchange:
                var reply: [String: Any] = [
                    "deviceId": now, "subscriberId": "sub-\(user)", "deviceSecret": "s-\(now)", "setupToken": "kyp_setup_x",
                    "hardExpiresAt": "2036-01-01T00:00:00Z", "keyringDelivered": delivered ?? sendsKey,
                ]
                if !saysDelivered { reply["keyringDelivered"] = nil }
                for (name, value) in exchangeChanges { reply[name] = value }
                return json(reply)
            case .binding: return json(binding(bindingUser ?? user))
            case .keys:
                #expect(request.value(forHTTPHeaderField: "X-Kypost-Device-Secret") == "s-\(now)")
                return json([
                    "hasIdentity": hasIdentity, "fingerprint": fingerprint, "publicKeyV6": v6,
                    "wrappedPrivateKey": "keyring/1:" + wrapped.base64EncodedString(),
                ])
            }
        }

        private func binding(_ user: String) -> [String: Any] {
            [
                "handoff_expected": expectsHandoff, "issuer": mail.issuer, "org_id": "org-1", "user_id": user, "client_id": "kypost",
                "redirect_uri": mail.redirectURI, "code": "code-1", "nonce": "no", "keyring_pk": publicKey,
            ]
        }

        func callback(_ query: String = "code=code-1&state=st") throws -> URL {
            var address = mail.redirectURI + "?" + query
            if sendsKey {
                let transcript = KeyringHandoff.transcript([
                    .text("ky-keyring/1"), .text("handoff-xwing/2"), .text(mail.issuer), .text("org-1"), .text(user),
                    .text(keyringVersion), .text("kypost"), .number(1), .text("code-1"), .text(mail.redirectURI),
                    .text(publicKey), .text("no"),
                ])
                let standard = publicKey.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                let raw = try #require(Data(base64Encoded: standard + String(repeating: "=", count: (4 - standard.count % 4) % 4)))
                var sender = try HPKE.Sender(
                    recipientKey: XWingMLKEM768X25519.PublicKey(rawRepresentation: raw),
                    ciphersuite: .XWingMLKEM768X25519_SHA256_AES_GCM_256,
                    info: Data("kyidentity/keyring-handoff/2\0".utf8) + transcript
                )
                var packet = try Data([1]) + sender.encapsulatedKey + sender.seal(appKey, authenticating: transcript)
                if damagesKey { packet[packet.count - 1] ^= 1 }
                address += "#kh=\(SignOnHandoff.base64url(packet))&kh_pk=xwing%3A1&kh_kv=1&kh_rv=\(keyringVersion)"
            }
            return try #require(URL(string: address))
        }

        /// As the browser seals the mail keyring under the app key.
        func wrap(_ plaintext: Data, user: String = "usr-1", version: UInt32 = 1) throws {
            let info = Data(["kypost/keyring-wrap/v1", "org-1", user, "mail-keyring", String(version)].joined(separator: "\0").utf8)
            let key = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: appKey), salt: Data(count: 32), info: info, outputByteCount: 32
            )
            let sealed = try #require(try AES.GCM.seal(plaintext, using: key, authenticating: info).combined)
            wrapped = Data([1]) + withUnsafeBytes(of: version.bigEndian) { Data($0) } + sealed
        }

        private func json(_ object: [String: Any]) -> (Int, Data) {
            (200, (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
        }
    }

    private let suite = "tests.\(UUID().uuidString)"
    private let keychain = MemoryItemStore()
    private let vaultItems = MemoryItemStore()
    private let removals = MemoryItemStore()
    private let gated = StubGatedStore()
    private let database: AppDatabase
    private let server = Server()
    private let environment: AppEnvironment
    private let coordinator = KeyringSignInCoordinator()
    private let locked = Box(false)
    private let clock = Box(Date())
    private let saved = Box(0)
    private let closed = Box(0)
    private let ring: PgpKeyring

    init() throws {
        database = try AppDatabase(inMemory: true)
        let crypto = GopenPGPCrypto()
        let found = try [PqcFixtures.v4Private, PqcFixtures.pqPrivate].map {
            (armor: $0, key: try #require(crypto.inspectPrivateKey(armored: Data($0.utf8))))
        }
        let plaintext = try Self.ringBytes(found.map { ($0.armor, $0.key.primaryFingerprint, $0.key.keyFingerprints) }, generation: 3)
        ring = try #require(reopenPgpKeyring(plaintext, inspector: crypto))
        server.fingerprint = ring.activeFingerprint
        try server.wrap(plaintext)

        let (suite, keychain, vaultItems, removals, gated, database, server) = (suite, keychain, vaultItems, removals, gated, database, server)
        let sealing = FakeKeySealing()
        @MainActor func makeGraph() throws -> SingletonGraph {
            let graph = try SingletonGraph(
                userDefaults: UserDefaults(suiteName: suite)!, keychain: KeychainStorage(items: keychain), database: database,
                systemContactStore: MockSystemContactStore(), gatedStore: gated
            )
            graph.enrollmentVault = EnrollmentVault(
                keychain: vaultItems, keyTag: "org.kysecurity.mail.tests.\(suite)", sealing: sealing, presence: PresenceContext()
            )
            graph.phoneRemoval = PhoneRemoval(store: PhoneRemovalStore(items: removals), gated: gated, transport: { request, _ in
                let (status, data) = try await server.answer(request)
                return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            })
            return graph
        }
        let environment = AppEnvironment(graph: try makeGraph())
        environment.makeWipeSteps = { graph in
            SecurityWipeSteps.build(graph: graph, defaultsDomain: suite)
                .filter { ["enrollmentVault", "credentialGate", "pairing", "userDefaults"].contains($0.name) }
        }
        environment.makeGraphAfterWipe = { try makeGraph() }
        self.environment = environment

        let (locked, clock, saved, closed) = (locked, clock, saved, closed)
        coordinator.makeClient = { mail in KeyringSignInClient(mail: mail) { request, _ in try await server.answer(request) } }
        coordinator.makeCommit = { environment.graph.makeSignInCommit() }
        coordinator.vault = { environment.graph.enrollmentVault }
        coordinator.isHostileLocation = { false }
        coordinator.hasPasscode = { true }
        coordinator.isGated = { locked.value }
        coordinator.openSheet = { _, _ in
            await server.before[.browser]?()
            return try server.callback()
        }
        coordinator.closeSheet = { closed.mutate { $0 += 1 } }
        coordinator.onSaved = {
            saved.mutate { $0 += 1 }
            Task { await environment.graph.phoneRemoval.run() }
        }
        coordinator.now = { clock.value }
    }

    private static func ringBytes(_ keys: [(String, String, [String])], generation: Int) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "format": "kypost-pgp-keyring-v2", "materialGeneration": generation,
            "active": ["v4": keys[0].1, "v6": keys[1].1], "keyFingerprints": keys.flatMap(\.2),
            "keys": keys.map { ["fingerprint": $0.1, "privateKey": $0.0] },
        ] as [String: Any])
    }

    // MARK: Helpers

    private var graph: SingletonGraph { environment.graph }
    private var phone: String? { graph.securePairingStore.signedInPhone }

    /// Until this attempt, and every removal it caused, is over.
    private func settle() async {
        for _ in 0..<300 where coordinator.isWorking || removalsWaiting { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(!coordinator.isWorking)
    }

    private var removalsWaiting: Bool { !server.offline && !removals.keys.isEmpty }

    private func signIn() async {
        coordinator.start()
        await settle()
    }

    /// Signed in as "old" with a key, by the same flow.
    private func signInFirst() async throws {
        server.device = "old"
        await signIn()
        #expect(coordinator.outcome == .signedIn && phone == "old")
        server.device = "new"
        coordinator.outcome = nil
    }

    private func storedKeys() throws -> SignInKeys? {
        try graph.enrollmentVault.openRecord().flatMap { SignInKeys.decode($0.material) }
    }

    // MARK: Signed in

    @Test func aSignInSavesThePhoneAndItsKeys() async throws {
        await signIn()
        #expect(coordinator.outcome == .signedIn && coordinator.status == nil && saved.value == 1)
        let pairing = try #require(try graph.securePairingStore.loadPairing())
        let account = SignInAccount(issuer: HostedMail.current.issuer, orgId: "org-1", userId: "usr-1", clientId: "kypost")
        #expect(pairing.sub == "sub-usr-1" && pairing.deviceSecret == "s-new" && pairing.srv == HostedMail.current.origin)
        #expect(pairing.signIn?.account == account && pairing.lastDeviceId == "new")
        #expect(pairing.signIn?.endsAt == (try Date("2036-01-01T00:00:00Z", strategy: .iso8601)))
        let keys = try #require(try storedKeys())
        #expect(keys.account == account && keys.appKey == server.appKey && keys.keyVersion == 1)
        #expect(keys.keyringVersion == server.keyringVersion && keys.mailKeyring == ring.original)
        let message = signInKeysMessage(deviceID: "new", materialGeneration: 3, fingerprint: ring.activeFingerprint)
        #expect(GopenPGPCrypto().verifyDetached(
            signedBytes: message, armoredSignature: try #require(graph.enrollmentVault.signInProof), signerKeys: [PqcFixtures.pqPublic]
        ).valid)
        #expect(server.gone.isEmpty && removals.keys.isEmpty && !graph.wipeStateStore.inProgress)
        #expect(server.seen == [.start, .exchange, .binding, .keys])
    }

    @Test func signingInAgainWithoutAKeyKeepsTheOneHere() async throws {
        try await signInFirst()
        server.sendsKey = false
        await signIn()
        #expect(coordinator.outcome == .signedIn && phone == "new")
        #expect(try storedKeys()?.appKey == server.appKey)
        // The proof names the new phone.
        let message = signInKeysMessage(deviceID: "new", materialGeneration: 3, fingerprint: ring.activeFingerprint)
        #expect(GopenPGPCrypto().verifyDetached(
            signedBytes: message, armoredSignature: try #require(graph.enrollmentVault.signInProof), signerKeys: [PqcFixtures.pqPublic]
        ).valid)
        #expect(server.gone == ["old": "s-old"])
    }

    /// Each check of a key that is already here, alone.
    @Test(arguments: ["another key version", "another fingerprint", "damaged"])
    func aKeyHereThatIsNotTheCurrentOneGoes(why: String) async throws {
        try await signInFirst()
        server.sendsKey = false
        switch why {
        case "another key version": try server.wrap(ring.original, version: 2)
        case "another fingerprint": server.fingerprint = String(repeating: "A", count: 40)
        default: server.wrapped[40] ^= 1
        }
        await signIn()
        #expect(coordinator.outcome == .signedInWithoutKey(.notGiven) && phone == "new")
        #expect(!graph.enrollmentVault.mayHoldKey)
    }

    @Test func noKeyIsKeptWhereNoneMayBe() async throws {
        coordinator.isHostileLocation = { true }
        await signIn()
        #expect(coordinator.outcome == .signedInWithoutKey(.hostileLocationProtection) && !graph.enrollmentVault.mayHoldKey)
        coordinator.isHostileLocation = { false }
        coordinator.hasPasscode = { false }
        server.device = "second"
        await signIn()
        #expect(coordinator.outcome == .signedInWithoutKey(.noPasscode) && !graph.enrollmentVault.mayHoldKey)
        #expect(!server.seen.contains(.keys))
    }

    @Test func anAccountWithoutFinishedKeysSignsInLocked() async throws {
        for change in [{ server.v6 = "" }, { server.v6 = "v6"; server.hasIdentity = false }] {
            change()
            await signIn()
            #expect(coordinator.outcome == .signedInWithoutKey(.setupUnfinished) && phone == "new")
        }
    }

    @Test func aFirstSignInWithoutAKeyIsLocked() async throws {
        server.sendsKey = false
        await signIn()
        #expect(coordinator.outcome == .signedInWithoutKey(.notGiven) && phone == "new")
    }

    // MARK: Refused

    private func expectNothingSaved(_ message: String?, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(coordinator.status == message && coordinator.outcome == nil, sourceLocation: sourceLocation)
        #expect(phone == nil && !graph.enrollmentVault.mayHoldKey && saved.value == 0, sourceLocation: sourceLocation)
        #expect(Set(server.gone.keys) == server.made && removals.keys.isEmpty, sourceLocation: sourceLocation)
    }

    /// A key that came and does not fit never becomes "signed in without a key".
    @Test func aKeyThatDoesNotFitEndsTheAttempt() async throws {
        server.damagesKey = true
        await signIn()
        expectNothingSaved(KeyringSignInError.unfinished.message)
        server.damagesKey = false
        try server.wrap(ring.original, user: "someone else")
        await signIn()
        expectNothingSaved(KeyringSignInError.unfinished.message)
    }

    @Test func aBindingOfSomeoneElsesAttemptEndsIt() async throws {
        server.sendsKey = false
        server.before[.binding] = { server.bindingUser = "" }
        await signIn()
        expectNothingSaved(KeyringSignInError.unfinished.message)
    }

    /// An older build died in an unpair: person A's mail and signature are here, and nothing says whose they are.
    @Test func whatNobodyIsNamedForGoesBeforeAnyoneSignsIn() async throws {
        graph.mailSignatureStore.save(MailSignatureSettings(isOn: true, text: "A"))
        #expect(graph.recipientPinStore.pin(addresses: ["a@x"], publicKey: TestPgpFixtures.armoredPublic))
        try await graph.emailDAO.replaceFolderSnapshot(folder: "INBOX", emails: [Email(
            serverId: "m1", folder: "INBOX", senderName: "A", senderEmail: "a@x", subject: "s", body: "b",
            keywords: [], receivedAt: Date(), read: false, starred: false
        )])
        await signIn()
        #expect(coordinator.outcome == .signedIn && phone == "new")
        #expect(try await graph.emailDAO.getFolder(folder: "INBOX").isEmpty)
        #expect(graph.mailSignatureStore.signature.isEmpty && graph.recipientPinStore.all().isEmpty)
    }

    @Test func nobodySignsInBesideWhatCouldNotBeErased() async throws {
        coordinator.start()
        // Whether there is anything cannot be read.
        keychain.failReads = true
        await settle()
        keychain.failReads = false
        #expect(coordinator.status == KeyringSignInCoordinator.couldNotErase && phone == nil && server.seen.isEmpty)
    }

    /// A key that was sent and did not arrive is not "no key", and one nobody handed over is not a key.
    @Test func aKeyThatWentMissingEndsIt() async throws {
        server.sendsKey = false
        server.delivered = true
        await signIn()
        expectNothingSaved(KeyringSignInError.unfinished.message)
        #expect(server.gone == ["new": "s-new"])

        server.sendsKey = true
        server.expectsHandoff = false
        await signIn()
        expectNothingSaved(KeyringSignInError.unfinished.message)
    }

    /// The server made the phone before the app could tell that it is too old: the phone goes, now or later.
    @Test(arguments: [false, true])
    func aServerThatDoesNotSaySignsNobodyIn(offlineAfterwards: Bool) async throws {
        server.saysDelivered = false
        server.offline = offlineAfterwards
        await signIn()
        #expect(coordinator.status == KeyringSignInCoordinator.serverTooOld && coordinator.outcome == nil && phone == nil)
        #expect(!server.seen.contains(.binding) && !graph.enrollmentVault.mayHoldKey && saved.value == 0)
        #expect(offlineAfterwards ? removals.keys == ["new"] : server.gone == ["new": "s-new"])
    }

    /// The server made the phone, and the rest of its answer cannot be used: the phone goes, now or later.
    @Test(arguments: ["hardExpiresAt", "subscriberId", "setupToken"], [false, true])
    func anUnreadableAnswerLeavesARemovalRecord(field: String, offlineAfterwards: Bool) async throws {
        for (id, value) in [("new-1", ""), ("new-2", nil)] as [(String, String?)] {
            server.device = id
            server.exchangeChanges = [field: value]
            server.offline = offlineAfterwards
            await signIn()
            #expect(coordinator.status == KeyringSignInError.unfinished.message && coordinator.outcome == nil && phone == nil)
            #expect(!server.seen.contains(.binding) && !graph.enrollmentVault.mayHoldKey && saved.value == 0)
            #expect(offlineAfterwards ? removals.keys == [id] : server.gone[id] == "s-\(id)")
            guard offlineAfterwards else { continue }
            // It is removed as soon as the server answers.
            server.offline = false
            await graph.phoneRemoval.run(networkReturned: true)
            #expect(server.gone[id] == "s-\(id)" && removals.keys.isEmpty)
        }
    }

    @Test func anEndWithFractionsOfASecondSignsIn() async throws {
        server.exchangeChanges = ["hardExpiresAt": "2036-01-01T00:00:00.123Z"]
        await signIn()
        #expect(coordinator.outcome == .signedIn && saved.value == 1)
    }

    /// Unlocked with the Emergency Kit: KyIdentity does not count that as delivered.
    @Test func aKeyFromTheEmergencyKitIsAccepted() async throws {
        server.delivered = false
        await signIn()
        #expect(coordinator.outcome == .signedIn)
        #expect(try storedKeys()?.appKey == server.appKey)
    }

    @Test func aForeignCallbackIsNotExchanged() async throws {
        for query in ["code=code-1&state=other", "error=flow_not_found&state=st", "state=st"] {
            coordinator.openSheet = { _, _ in
                server.sendsKey = false
                return try server.callback(query)
            }
            await signIn()
            expectNothingSaved(KeyringSignInError.unfinished.message)
        }
        #expect(!server.seen.contains(.exchange))
    }

    @Test func closingTheSheetIsQuiet() async throws {
        coordinator.openSheet = { _, _ in nil }
        await signIn()
        expectNothingSaved(nil)
        coordinator.openSheet = { _, _ in throw Refusal.offline }
        await signIn()
        expectNothingSaved(KeyringSignInError.unfinished.message)
    }

    @Test func anotherAccountIsRefusedAndTheOldOneStays() async throws {
        try await signInFirst()
        server.user = "usr-2"
        await signIn()
        #expect(coordinator.status == KeyringSignInCoordinator.anotherAccount && phone == "old")
        #expect(server.gone == ["new": "s-new"] && server.seen.last == .binding)
        #expect(try storedKeys()?.account.userId == "usr-1")
    }

    @Test func aPhonePairedByLinkDoesNotStart() throws {
        try graph.securePairingStore.savePairing(Pairing(
            sub: "u", deviceSecret: "s", srv: HostedMail.current.origin, registrationUrl: nil, pairingToken: "pt",
            lastDeviceId: "d", pairedAt: Date()
        ))
        coordinator.start()
        #expect(!coordinator.isWorking && coordinator.status == KeyringSignInCoordinator.anotherAccount && server.seen.isEmpty)
    }

    /// The stored record decides, not what the pairing says.
    @Test func aKeyOfAnotherAccountIsNeverKept() async throws {
        try await signInFirst()
        var other = try #require(try storedKeys())
        other.account.userId = "usr-2"
        try graph.enrollmentVault.store(other.record(ring: ring), signInProof: "p")
        server.sendsKey = false
        await signIn()
        #expect(coordinator.status == KeyringSignInCoordinator.anotherAccount && phone == "old")
        #expect(try storedKeys() == other && server.gone == ["new": "s-new"])
    }

    /// No answer, a refusal and a fault at each call: the old sign-in and its key stay, the new phone goes.
    @Test(arguments: [Point.start, .exchange, .binding, .keys], [0, 401, 429, 503])
    func aFailedCallLeavesTheOldSignIn(point: Point, status: Int) async throws {
        try await signInFirst()
        server.status[point] = status
        await signIn()
        #expect(coordinator.status != nil && coordinator.outcome == nil && phone == "old")
        #expect(try storedKeys() != nil && !graph.wipeStateStore.inProgress)
        #expect(Set(server.gone.keys) == server.made.subtracting(["old"]))
        // And the next one works.
        server.status = [:]
        server.device = "next"
        await signIn()
        #expect(coordinator.outcome == .signedIn && phone == "next")
    }

    @Test func aSaveThatFailsSaysThePhoneWasSignedOut() async throws {
        try await signInFirst()
        server.before[.keys] = { vaultItems.failWritesOf = ["enrollment.vaultRecord"] }
        await signIn()
        // Leaving the account ends the attempt; the words come once the server was told.
        for _ in 0..<500 where coordinator.status == nil { try await Task.sleep(for: .milliseconds(2)) }
        #expect(coordinator.status == KeyringSignInCoordinator.couldNotSave && phone == nil)
        #expect(!graph.enrollmentVault.mayHoldKey && server.gone == ["old": "s-old", "new": "s-new"])
    }

    // MARK: In the middle

    enum Event: String, CaseIterable { case cancel, wipe, unpair, hostileLocation, tooLate }

    /// At every wait, everything that ends an attempt. Nothing of it is saved, and its phone is removed, also when
    /// there is no network until later.
    @Test(arguments: Point.allCases, Event.allCases)
    func anAttemptEndedAnywhereSavesNothing(point: Point, event: Event) async throws {
        for offline in [false, true] {
            server.offline = false
            server.before = [:]
            clock.value = Date()
            server.device = "old-\(offline)"
            await signIn()
            #expect(coordinator.outcome == .signedIn)
            server.device = "new-\(offline)"
            server.offline = offline
            server.before[point] = {
                switch event {
                case .cancel: coordinator.cancel()
                case .wipe: _ = await environment.performSecurityWipe()
                case .unpair: _ = await graph.makeAccountExit().run(removingContacts: false)
                case .hostileLocation: NotificationCenter.default.post(name: .kyPostCloseComposeWindows, object: nil)
                case .tooLate: clock.mutate { $0 += KeyringSignInCoordinator.limit }
                }
            }
            coordinator.start()
            await settle()
            // The attempt is over at once; its last call may still be on the way back.
            try await Task.sleep(for: .milliseconds(30))
            let erased = [.wipe, .unpair].contains(event)
            #expect(phone == (erased ? nil : "old-\(offline)"))
            #expect(graph.enrollmentVault.mayHoldKey == !erased)
            #expect(coordinator.outcome == nil || event == .cancel || event == .tooLate)
            #expect(coordinator.status == (event == .tooLate ? KeyringSignInError.unfinished.message : nil))

            server.offline = false
            server.before = [:]
            await environment.graph.phoneRemoval.run(networkReturned: true)
            let expected = server.made.subtracting(phone.map { [$0] } ?? [])
            #expect(Set(server.gone.keys) == expected && removals.keys.isEmpty)
            #expect(server.gone.allSatisfy { $0.value == "s-\($0.key)" })
        }
    }

    /// The lock comes at any wait: nothing more is sent or saved until it opens, then the attempt goes on.
    @Test(arguments: [Point.browser, .exchange, .binding, .keys])
    func aLockPausesTheAttempt(point: Point) async throws {
        server.before[point] = { locked.value = true }
        coordinator.start()
        let calls: [Point] = [.start, .exchange, .binding, .keys]
        let reached = point == .browser ? 1 : try #require(calls.firstIndex(of: point)) + 1
        for _ in 0..<500 where server.seen.count < reached || !locked.value { try await Task.sleep(for: .milliseconds(2)) }
        try await Task.sleep(for: .milliseconds(40))
        #expect(coordinator.isWorking && server.seen == Array(calls.prefix(reached)) && phone == nil)
        coordinator.gateChanged()
        #expect(coordinator.isWorking)
        locked.value = false
        coordinator.gateChanged()
        await settle()
        #expect(coordinator.outcome == .signedIn && phone == "new")
    }

    /// Nothing is opened behind the lock, and a lock at the last moment only waits.
    @Test func aLockAlsoHoldsTheKeyAndTheSave() async throws {
        try await signInFirst()
        server.sendsKey = false
        server.before[.keys] = { locked.value = true }
        coordinator.vault = {
            #expect(!locked.value)
            return environment.graph.enrollmentVault
        }
        coordinator.start()
        for _ in 0..<500 where !locked.value { try await Task.sleep(for: .milliseconds(2)) }
        try await Task.sleep(for: .milliseconds(40))
        locked.value = false
        coordinator.gateChanged()
        await settle()
        #expect(coordinator.outcome == .signedIn && phone == "new")

        server.device = "third"
        coordinator.isHostileLocation = {
            locked.value = true
            return true
        }
        coordinator.start()
        for _ in 0..<500 where !locked.value { try await Task.sleep(for: .milliseconds(2)) }
        try await Task.sleep(for: .milliseconds(40))
        #expect(coordinator.isWorking && phone == "new")
        locked.value = false
        coordinator.gateChanged()
        await settle()
        #expect(coordinator.outcome == .signedInWithoutKey(.hostileLocationProtection) && phone == "third")
    }

    /// From the exchange's answer on, a crash finds the new phone on record.
    @Test func theNewPhoneIsOnRecordBeforeTheNextCall() async throws {
        server.before[.binding] = { #expect(removals.keys == ["new"]) }
        await signIn()
        #expect(coordinator.outcome == .signedIn && removals.keys.isEmpty)
    }

    @Test func anUnpairForgetsHowTheSignInEnded() async throws {
        await signIn()
        #expect(coordinator.outcome == .signedIn)
        _ = await graph.makeAccountExit().run(removingContacts: false)
        #expect(coordinator.outcome == nil && !coordinator.isWorking)
    }

    /// A late answer, while the next attempt is in its sheet: it goes no further, and that sheet stays open.
    @Test func aLateAnswerDoesNotCloseTheNextSheet() async throws {
        server.device = "late"
        let release = Box(false)
        server.before[.exchange] = {
            server.before[.exchange] = nil
            server.before[.browser] = {
                for _ in 0..<500 where !release.value { try? await Task.sleep(for: .milliseconds(2)) }
            }
            coordinator.cancel()
            server.device = "new"
            coordinator.start()
            for _ in 0..<500 where coordinator.phase != .inBrowser { try? await Task.sleep(for: .milliseconds(2)) }
        }
        coordinator.start()
        for _ in 0..<500 where server.gone.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(coordinator.phase == .inBrowser && closed.value == 1 && !server.seen.contains(.binding))
        release.value = true
        await settle()
        #expect(coordinator.outcome == .signedIn && phone == "new" && server.gone == ["late": "s-late"])
    }

    @Test func cancellingWhileLockedEndsIt() async throws {
        server.before[.binding] = { locked.value = true }
        coordinator.start()
        for _ in 0..<500 where !locked.value { try await Task.sleep(for: .milliseconds(2)) }
        try await Task.sleep(for: .milliseconds(40))
        coordinator.cancel()
        await settle()
        try await Task.sleep(for: .milliseconds(30))
        #expect(phone == nil && server.gone == ["new": "s-new"])
    }

    @Test func aLockedAppDoesNotStart() {
        locked.value = true
        coordinator.start()
        #expect(!coordinator.isWorking && server.seen.isEmpty)
    }

    @Test func onlyOneAttemptRuns() async throws {
        server.before[.start] = { coordinator.start() }
        await signIn()
        #expect(server.seen == [.start, .exchange, .binding, .keys])
    }

    /// An attempt cancelled while its answer was on the way cannot disturb the one after it.
    @Test func aLateAnswerDoesNotTouchTheNextAttempt() async throws {
        server.device = "late"
        server.before[.exchange] = {
            server.before = [:]
            coordinator.cancel()
            server.device = "new"
            coordinator.start()
            for _ in 0..<500 where coordinator.isWorking { try? await Task.sleep(for: .milliseconds(2)) }
        }
        coordinator.start()
        for _ in 0..<500 where server.gone.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(coordinator.outcome == .signedIn && coordinator.status == nil && phone == "new")
        #expect(server.gone == ["late": "s-late"])
    }

    @Test func cancelClosesTheSheet() async throws {
        server.before[.browser] = { coordinator.cancel() }
        await signIn()
        #expect(closed.value == 1 && coordinator.status == nil)
    }
}

@MainActor
struct KrotriSignInScreenTests {
    @Test func onlyAStagingBuildOffersIt() {
        let coordinator = KeyringSignInCoordinator()
        coordinator.mail = .production
        #expect(!coordinator.isOffered)
        coordinator.mail = .staging
        #expect(coordinator.isOffered)
    }

    /// What the device's settings forbid comes before what the last sign-in said.
    @Test func whyThereIsNoKey() {
        let unfinished = KeyringSignInCoordinator.Outcome.signedInWithoutKey(.setupUnfinished)
        #expect(NoMailKey.now(after: unfinished, isHostileLocation: true, hasPasscode: false) == .hostileLocationProtection)
        #expect(NoMailKey.now(after: unfinished, isHostileLocation: false, hasPasscode: false) == .noPasscode)
        #expect(NoMailKey.now(after: unfinished, isHostileLocation: false, hasPasscode: true) == .setupUnfinished)
        // Protection was on then and is off now, or the app started again since.
        for outcome in [.signedInWithoutKey(.hostileLocationProtection), .signedInWithoutKey(.noPasscode), .signedIn, nil]
            as [KeyringSignInCoordinator.Outcome?] {
            #expect(NoMailKey.now(after: outcome, isHostileLocation: false, hasPasscode: true) == .notGiven)
        }
    }
}

#if os(iOS)
import UIKit

@MainActor
struct KeyringSignInSheetTests {
    private var windows: [UIWindow] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).filter { !$0.isHidden }
    }

    private func makeSheet() -> KeyringSignInSheet {
        let sheet = KeyringSignInSheet()
        sheet.scene = { UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first }
        sheet.start = { _ in true }
        return sheet
    }

    /// The sheet has a window of its own, so the app's can still show the lock screen, and closing it ends the wait.
    @Test func theSheetLeavesTheAppsWindowFree() async throws {
        let before = windows
        let sheet = makeSheet()
        let answer = Task { try await sheet.open(URL(string: "https://mail.staging.krotri.app/")!, mail: .staging) }
        for _ in 0..<50 where windows.count == before.count { try await Task.sleep(for: .milliseconds(10)) }
        #expect(windows.count == before.count + 1)
        #expect(before.allSatisfy { $0.rootViewController?.presentedViewController == nil })
        sheet.close()
        #expect(try await answer.value == nil)
        #expect(windows.count == before.count)
    }

    @Test func aNewSheetEndsTheOldOne() async throws {
        let sheet = makeSheet()
        let first = Task { try await sheet.open(URL(string: "https://mail.staging.krotri.app/")!, mail: .staging) }
        await Task.yield()
        let second = Task { try await sheet.open(URL(string: "https://mail.staging.krotri.app/")!, mail: .staging) }
        #expect(try await first.value == nil)
        sheet.close()
        #expect(try await second.value == nil)
    }
}
#endif
