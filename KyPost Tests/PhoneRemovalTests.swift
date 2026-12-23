import Foundation
import Testing
@testable import KyPost

@MainActor
struct PhoneRemovalTests {
    private let items = MemoryItemStore()
    private let store: PhoneRemovalStore
    private let gated = StubGatedStore()
    private let clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
    private let sent = Box<[URLRequest]>([])
    /// Answers in order; the last one repeats.
    private let answers = Box<[Reply]>([Reply(200, #"{"ok":true}"#)])

    struct Reply: Sendable {
        /// Nil is no network.
        var status: Int?
        var body: String
        var retryAfter: String?
        init(_ status: Int?, _ body: String = "", retryAfter: String? = nil) {
            (self.status, self.body, self.retryAfter) = (status, body, retryAfter)
        }
    }

    init() { store = PhoneRemovalStore(items: items) }

    private func record(_ id: String = "d1", secret: String? = "s1", origin: String = "https://mail.krotri.app", days: Double = 30) -> PhoneRemovalRecord {
        PhoneRemovalRecord(deviceId: id, deviceSecret: secret, origin: origin, endsAt: clock.value.addingTimeInterval(days * 86_400))
    }

    private func removal() -> PhoneRemoval {
        PhoneRemoval(store: store, gated: gated, transport: { [sent, answers] request, limit in
            #expect(limit == 4096)
            sent.mutate { $0.append(request) }
            let reply = answers.value[0]
            answers.mutate { if $0.count > 1 { $0.removeFirst() } }
            guard let status = reply.status else { throw URLError(.notConnectedToInternet) }
            let headers = reply.retryAfter.map { ["Retry-After": $0] }
            return (Data(reply.body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
        }, now: { [clock] in clock.value })
    }

    private func wait(_ seconds: TimeInterval) { clock.mutate { $0 += seconds } }

    // MARK: The records

    @Test func aRecordHoldsFourFieldsAndPrintsNone() throws {
        try store.save(record())
        let data = try #require(try items.data(forKey: "d1"))
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(fields.keys) == ["deviceId", "deviceSecret", "origin", "endsAt"])
        #expect(try store.record(for: "d1") == record())
        #expect(!"\(record())\(String(reflecting: record()))".contains("s1"))
    }

    @Test func aSecondEraseLeavesTheFirstRecord() throws {
        try store.save(record())
        try store.save(record(secret: "other", days: 60))
        try store.save(record(secret: nil))
        #expect(try store.record(for: "d1") == record())
    }

    @Test func aSecretFillsInARecordWithoutOne() throws {
        try store.save(record(secret: nil))
        try store.save(record(secret: nil, days: 60))
        #expect(try store.record(for: "d1") == record(secret: nil))
        try store.save(record())
        #expect(try store.record(for: "d1")?.deviceSecret == "s1")
    }

    @Test func aDamagedRecordStillCountsAndIsWrittenAgain() throws {
        try items.setData(Data("{".utf8), forKey: "d1")
        #expect(try store.deviceIds() == ["d1"])
        #expect(try store.record(for: "d1") == nil)
        try store.save(record())
        #expect(try store.record(for: "d1") == record())
    }

    @Test func aRecordUnderAnotherPhonesNameIsDamaged() throws {
        try store.save(record())
        try items.setData(try #require(try items.data(forKey: "d1")), forKey: "d2")
        #expect(try store.record(for: "d2") == nil)
    }

    @Test func aClosedKeychainIsAnErrorNotNothing() {
        items.failReads = true
        #expect(throws: (any Error).self) { try store.deviceIds() }
        #expect(throws: (any Error).self) { try store.record(for: "d1") }
    }

    // MARK: Telling the server

    @Test func theServerIsToldAsThatPhone() async throws {
        try store.save(record())
        let removal = removal()
        await removal.run()
        let request = try #require(sent.value.first)
        #expect(sent.value.count == 1)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://mail.krotri.app/api/notifications/native/deregister")
        #expect(request.value(forHTTPHeaderField: "X-Kypost-Device-Id") == "d1")
        #expect(request.value(forHTTPHeaderField: "X-Kypost-Device-Secret") == "s1")
        #expect(items.keys.isEmpty && removal.pending.isEmpty && removal.nextTry == nil)
    }

    @Test(arguments: [
        Reply(401, #"{"error":"device_revoked","code":"device_revoked"}"#),
        Reply(401, #"{"error":"session_expired","code":"session_expired"}"#),
        Reply(401, "invalid device credentials\n"),
    ])
    func theServersOwnRefusalEndsIt(reply: Reply) async throws {
        try store.save(record())
        answers.value = [reply]
        await removal().run()
        #expect(items.keys.isEmpty)
    }

    @Test(arguments: [
        Reply(nil), Reply(429, retryAfter: "5"), Reply(500), Reply(502), Reply(503), Reply(302), Reply(404),
        Reply(401, "<html>Sign in to this network</html>"), Reply(401), Reply(200, "<html>"), Reply(200, #"{"ok":false}"#),
        Reply(403, #"{"error":"org_not_active","code":"org_not_active"}"#),
    ])
    func anythingElseKeepsIt(reply: Reply) async throws {
        try store.save(record())
        answers.value = [reply, Reply(200, #"{"ok":true}"#)]
        let removal = removal()
        await removal.run()
        #expect(items.keys == ["d1"] && removal.pending == ["d1"])
        // A new process, with the network back.
        await self.removal().run()
        #expect(items.keys.isEmpty)
    }

    @Test func waitsGrowToAnHour() async throws {
        try store.save(record())
        answers.value = [Reply(nil)]
        let removal = removal()
        var waits: [TimeInterval] = []
        for _ in 0..<9 {
            await removal.run()
            let next = try #require(removal.nextTry)
            waits.append(next.timeIntervalSince(clock.value))
            clock.value = next
        }
        #expect(waits == [30, 60, 120, 240, 480, 960, 1920, 3600, 3600])
        #expect(sent.value.count == 9)
    }

    /// Whoever ran the first try, the next one comes by itself, until the server has heard it.
    @Test func theNextTryIsTimedAfterEveryRun() async throws {
        try store.save(record())
        answers.value = [Reply(nil), Reply(nil), Reply(200, #"{"ok":true}"#)]
        let slept = Box<[TimeInterval]>([])
        let removal = PhoneRemoval(store: store, gated: gated, transport: { [sent, answers] request, _ in
            sent.mutate { $0.append(request) }
            let reply = answers.value[0]
            answers.mutate { if $0.count > 1 { $0.removeFirst() } }
            guard let status = reply.status else { throw URLError(.notConnectedToInternet) }
            return (Data(reply.body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }, now: { [clock] in clock.value }, sleep: { [clock] seconds in
            slept.mutate { $0.append(seconds) }
            clock.mutate { $0 += seconds }
        })
        await removal.run()
        for _ in 0..<500 where !items.keys.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(items.keys.isEmpty && slept.value == [30, 60] && sent.value.count == 3)

        // A replaced graph's instance stops.
        try store.save(record("d2"))
        answers.value = [Reply(nil)]
        removal.stop()
        await removal.run()
        try await Task.sleep(for: .milliseconds(20))
        #expect(slept.value.count == 2 && removal.nextTry != nil)
    }

    @Test func nothingIsSentBeforeItsTime() async throws {
        try store.save(record())
        answers.value = [Reply(nil)]
        let removal = removal()
        await removal.run()
        wait(29)
        await removal.run()
        #expect(sent.value.count == 1)
        wait(1)
        await removal.run()
        #expect(sent.value.count == 2)
    }

    @Test func aReturningNetworkEndsOurWaitButNotTheServers() async throws {
        try store.save(record())
        answers.value = [Reply(nil), Reply(429, retryAfter: "600")]
        let removal = removal()
        await removal.run()
        await removal.run(networkReturned: true)
        #expect(sent.value.count == 2)
        #expect(removal.nextTry == clock.value.addingTimeInterval(600))
        await removal.run(networkReturned: true)
        #expect(sent.value.count == 2)
    }

    @Test func onePhoneFailingDoesNotHoldTheOther() async throws {
        try store.save(record("a"))
        try store.save(record("b"))
        answers.value = [Reply(503), Reply(200, #"{"ok":true}"#)]
        let removal = removal()
        await removal.run()
        #expect(items.keys == ["a"] && removal.pending == ["a"])
    }

    @Test func theEndTimeEndsItUnsent() async throws {
        try store.save(record(days: 1))
        wait(86_400)
        await removal().run()
        #expect(sent.value.isEmpty && items.keys.isEmpty)
    }

    @Test func aRecordForAnotherServerIsNeverSent() async throws {
        try store.save(record(origin: "https://mail.example.com"))
        let removal = removal()
        await removal.run()
        #expect(sent.value.isEmpty && removal.pending == ["d1"])
    }

    @Test func aSecretBehindFaceIDWaitsForThePerson() async throws {
        try store.save(record(secret: nil))
        let removal = removal()
        await removal.run()
        #expect(sent.value.isEmpty && removal.pending == ["d1"] && removal.needingUnlock == ["d1"])
        try store.save(record())
        answers.value = [Reply(503)]
        await removal.run()
        #expect(sent.value.count == 1 && removal.needingUnlock.isEmpty && removal.pending == ["d1"])
    }

    @Test func unlockingGivesTheSecretUp() async throws {
        try store.save(record(secret: nil))
        gated.items = ["d1": "s1", "other": "x"]
        let removal = removal()
        await removal.run()
        // Declined.
        gated.failLoad = true
        await removal.finishBehindUnlock()
        #expect(sent.value.isEmpty && removal.needingUnlock == ["d1"] && gated.items.count == 2)
        gated.failLoad = false
        answers.value = [Reply(503), Reply(200, #"{"ok":true}"#)]
        await removal.finishBehindUnlock()
        #expect(try store.record(for: "d1") == record())
        #expect(removal.needingUnlock.isEmpty && gated.items["d1"] == "s1")
        // From now on no unlock is needed, in this process or the next.
        await self.removal().run()
        #expect(sent.value.count == 2 && items.keys.isEmpty)
        #expect(gated.items == ["other": "x"])
    }

    @Test func aSecretThatIsGoneIsLeftToThePerson() async throws {
        try store.save(record(secret: nil))
        let removal = removal()
        await removal.run()
        await removal.finishBehindUnlock()
        #expect(removal.leftToThePerson == ["d1"] && removal.needingUnlock.isEmpty)
        #expect(sent.value.isEmpty && items.keys.isEmpty)
    }

    /// An erase wrote the secret to the record and dropped the locked copy: that record is still good.
    @Test func aRecordThatGotItsSecretMeanwhileIsSent() async throws {
        try store.save(record(secret: nil))
        let removal = removal()
        await removal.run()
        removal.remember(record())
        answers.value = [Reply(200, #"{"ok":true}"#)]
        await removal.finishBehindUnlock()
        #expect(sent.value.count == 1 && removal.leftToThePerson.isEmpty && items.keys.isEmpty)
    }

    #if os(iOS)
    @Test func theRealStoreKnowsWhatIsMissing() throws {
        let store = GatedCredentialStore(service: "org.kysecurity.mail.tests.\(UUID().uuidString)")
        #expect(store.isMissing(phone: "d1"))
        // A simulator without a passcode may refuse such an item.
        guard (try? store.store("s", phone: "d1")) != nil else { return }
        defer { try? store.remove(phone: "d1") }
        #expect(!store.isMissing(phone: "d1") && store.isMissing(phone: "d2"))
    }
    #endif

    /// The unlocked secret cannot be written to the record either: it is sent once, and the locked one stays.
    @Test func anUnlockedSecretThatCannotBeWrittenIsStillSent() async throws {
        try store.save(record(secret: nil))
        gated.items = ["d1": "s1"]
        items.failWrites = true
        answers.value = [Reply(nil), Reply(200, #"{"ok":true}"#)]
        let removal = removal()
        await removal.run()
        await removal.finishBehindUnlock()
        #expect(removal.leftToThePerson.isEmpty && removal.needingUnlock == ["d1"] && gated.items["d1"] == "s1")
        await removal.finishBehindUnlock()
        #expect(items.keys.isEmpty && gated.items.isEmpty && removal.pending.isEmpty)
    }

    @Test func theEndTimeEndsALockedSecretToo() async throws {
        try store.save(record(secret: nil, days: 1))
        gated.items = ["d1": "s1"]
        wait(86_400)
        await removal().run()
        #expect(items.keys.isEmpty && gated.items.isEmpty)
    }

    @Test func aRecordThatWillNotGoIsToldAgain() async throws {
        try store.save(record())
        items.failRemoves = true
        let removal = removal()
        await removal.run()
        #expect(removal.pending == ["d1"] && removal.nextTry != nil)
        items.failRemoves = false
        answers.value = [Reply(401, #"{"code":"device_revoked"}"#)]
        wait(30)
        await removal.run()
        #expect(items.keys.isEmpty && removal.pending.isEmpty)
    }

    @Test func aDamagedRecordIsDropped() async throws {
        try items.setData(Data("{".utf8), forKey: "d1")
        let removal = removal()
        await removal.run()
        #expect(sent.value.isEmpty && items.keys.isEmpty && removal.pending.isEmpty)
    }

    @Test func aClosedKeychainKeepsWhatIsShown() async throws {
        try store.save(record())
        answers.value = [Reply(nil)]
        let removal = removal()
        await removal.run()
        items.failReads = true
        await removal.run(networkReturned: true)
        #expect(removal.pending == ["d1"] && sent.value.count == 1)
    }

    @Test func aKeychainThatClosesHalfwayDeletesNothing() async throws {
        try store.save(record())
        items.beforeRead = { [items] _ in items.failReads = true }
        await removal().run()
        #expect(items.keys == ["d1"] && sent.value.isEmpty)
    }

    @Test func twoCallsAtOnceSendOnce() async throws {
        try store.save(record())
        answers.value = [Reply(nil)]
        let removal = removal()
        async let one: Void = removal.run()
        async let two: Void = removal.run()
        _ = await (one, two)
        #expect(sent.value.count == 1)
    }

    @Test func aRecordWrittenDuringATryIsNotMissed() async throws {
        try store.save(record("a"))
        let late = record("b")
        let removal = PhoneRemoval(store: store, gated: gated, transport: { [store, sent] request, _ in
            if sent.value.isEmpty { try store.save(late) }
            sent.mutate { $0.append(request) }
            await Task.yield()
            return (Data(#"{"ok":true}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let first = Task { await removal.run() }
        while sent.value.isEmpty { await Task.yield() }
        await removal.run()
        await first.value
        #expect(items.keys.isEmpty && sent.value.count == 2)
    }

    /// The real Keychain. Skipped where the test host has none.
    @Test func theKeychainListsOnlyItsOwnNames() throws {
        let id = UUID().uuidString
        let one = KeychainStorage(service: "org.kysecurity.mail.tests.\(id)", accessible: .whenUnlocked)
        let other = KeychainStorage(service: "org.kysecurity.mail.tests.\(id).other")
        guard (try? other.set("x", forKey: "z")) != nil else { return }
        defer { for key in ["a", "b"] { try? one.remove(key) }; try? other.remove("z") }
        #expect(try one.allKeys().isEmpty)
        try one.set("1", forKey: "a")
        try one.set("2", forKey: "b")
        #expect(try one.allKeys() == ["a", "b"])
    }
}
