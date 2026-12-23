//
//  PhoneRemoval.swift
//  KyPost
//
//  Tells the Mail server to forget the phones in `PhoneRemovalStore`, until it
//  has. An erase on this phone never waits for it.
//

import Foundation
import Observation
import os

@Observable
@MainActor
final class PhoneRemoval {
    enum Answer: Equatable {
        /// Removed now, or the server says this device no longer counts.
        case gone
        case later(retryAfter: Int?)
    }

    /// Phones the server has not confirmed. Never say plain "Erased" while there are any.
    private(set) var pending: Set<String> = []
    /// Those whose secret needs Face ID or the passcode first ("Finish removing this phone").
    private(set) var needingUnlock: Set<String> = []
    /// Phones nothing here can remove any more: the record could not be written and the one try failed. The
    /// person must remove them on the website.
    private(set) var leftToThePerson: Set<String> = []

    private struct Wait {
        var delay: TimeInterval
        var until: Date
        /// The server named this wait, so a returning network does not end it.
        var fromServer: Bool
    }

    static let firstDelay: TimeInterval = 30
    static let longestDelay: TimeInterval = 60 * 60
    private static let maxReplyBytes = 4 * 1024

    @ObservationIgnored private let store: PhoneRemovalStore
    /// Where a secret behind "Require unlock" stays until the person unlocks it.
    @ObservationIgnored private let gated: any GatedCredentialStoring
    @ObservationIgnored private let origins: Set<String>
    @ObservationIgnored private let transport: HTTPClient.StreamTransport
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: (TimeInterval) async throws -> Void
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var waits: [String: Wait] = [:]
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var askedAgain = false
    /// Recorded, but its sign-in is still going on in this process.
    @ObservationIgnored private var held: Set<String> = []
    /// Records the Keychain refused, in memory for one try.
    @ObservationIgnored private var unsaved: [PhoneRemovalRecord] = []

    init(
        store: PhoneRemovalStore,
        gated: any GatedCredentialStoring,
        origins: Set<String> = [HostedMail.production.origin, HostedMail.staging.origin],
        transport: @escaping HTTPClient.StreamTransport,
        now: @escaping () -> Date = Date.init,
        sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.store = store
        self.gated = gated
        self.origins = origins
        self.transport = transport
        self.now = now
        self.sleep = sleep
    }

    /// When the earliest wait ends; nil when nothing can be sent.
    var nextTry: Date? { waits.filter { pending.contains($0.key) }.map(\.value.until).min() }

    /// For an erase, after its marker and before it deletes anything. A record that cannot be written never stops
    /// the erase.
    func remember(_ record: PhoneRemovalRecord) {
        pending.insert(record.deviceId)
        do {
            try self.record(record)
        } catch {
            Log.app.error("Could not record a phone the server must forget: \(error)")
            unsaved.append(record)
        }
    }

    /// True while this phone's gated secret is the only way left to remove it.
    func needsGatedSecret(_ phone: String) -> Bool {
        guard let record = try? store.record(for: phone) else { return false }
        return record.deviceSecret == nil
    }

    /// "Finish removing this phone": Face ID or the passcode gives the secret up to the record. Declining
    /// changes nothing. A secret that is gone cannot be given up: then only the person can remove the phone.
    func finishBehindUnlock() async {
        for id in needingUnlock.sorted() {
            if needsGatedSecret(id), gated.isMissing(phone: id) {
                leftToThePerson.insert(id)
                finish(id)
                continue
            }
            guard let secret = (try? gated.load(phone: id)) ?? nil, let record = (try? store.record(for: id)) ?? nil else { continue }
            remember(PhoneRemovalRecord(deviceId: id, deviceSecret: secret, origin: record.origin, endsAt: record.endsAt))
        }
        await run()
    }

    /// A wipe replaces the graph, and this with it; what the person must still do stays on screen.
    func keepNotice(from old: PhoneRemoval) { leftToThePerson.formUnion(old.leftToThePerson) }

    func record(_ record: PhoneRemovalRecord) throws { try store.save(record) }

    /// This phone is not told to the server until `release`. A crash ends the hold, and then it is.
    func hold(_ phone: String) { held.insert(phone) }
    func release(_ phone: String) { held.remove(phone) }

    /// The phone's sign-in was saved after all: it stays.
    func forget(_ phone: String) throws { try store.remove(phone) }

    /// Whether an erase of this pairing began: it wrote the record and did not get to the pairing. Throws when the
    /// Keychain does not answer.
    func isOwed(for record: PhoneRemovalRecord?) throws -> Bool {
        guard let record else { return false }
        return try store.deviceIds().contains(record.deviceId)
    }

    /// One try for every phone that is due. Call at launch once the startup wipe check has settled, when the app
    /// becomes active and, with `networkReturned`, when the network does. Whoever called, the next try is timed here.
    func run(networkReturned: Bool = false) async {
        if networkReturned { waits = waits.filter { $0.value.fromServer } }
        askedAgain = true
        if let running { return await running.value }
        let task = Task {
            while askedAgain {
                askedAgain = false
                await pass()
            }
            running = nil
            scheduleNext()
        }
        running = task
        await task.value
    }

    private func scheduleNext() {
        timer?.cancel()
        timer = nil
        guard !stopped, let next = nextTry else { return }
        let delay = max(1, next.timeIntervalSince(now()))
        timer = Task { [weak self, sleep] in
            guard (try? await sleep(delay)) != nil, !Task.isCancelled else { return }
            // Not `await self?.run()` on this task: the run's end cancels this timer.
            Task { await self?.run() }
        }
    }

    /// The graph is being replaced; the next one's own instance goes on.
    func stop() {
        stopped = true
        timer?.cancel()
        timer = nil
    }

    private func pass() async {
        let once = unsaved
        unsaved = []
        for record in once {
            if let secret = record.deviceSecret, origins.contains(record.origin),
               await send(origin: record.origin, auth: RelayAuth(deviceId: record.deviceId, deviceSecret: secret)) == .gone {
                finish(record.deviceId)
                continue
            }
            // Unless an older record is there to try again with.
            guard (try? store.deviceIds().contains(record.deviceId)) != true else { continue }
            pending.remove(record.deviceId)
            leftToThePerson.insert(record.deviceId)
        }
        // A closed Keychain says nothing about what is owed: keep what is shown, try at the next call.
        guard let ids = (try? store.deviceIds())?.subtracting(held) else { return }
        pending = ids
        needingUnlock.formIntersection(ids)
        waits = waits.filter { ids.contains($0.key) }
        for id in ids.sorted() { await tryOne(id) }
    }

    private func tryOne(_ id: String) async {
        let record: PhoneRemovalRecord
        do {
            guard let found = try store.record(for: id) else {
                Log.app.error("A record of a phone to remove is damaged and cannot be sent; dropping it")
                return finish(id)
            }
            record = found
        } catch { return }
        guard record.endsAt > now() else { return finish(id) }
        guard let secret = record.deviceSecret else {
            needingUnlock.insert(id)
            return
        }
        needingUnlock.remove(id)
        guard origins.contains(record.origin), waits[id].map({ $0.until <= now() }) ?? true else { return }
        switch await send(origin: record.origin, auth: RelayAuth(deviceId: id, deviceSecret: secret)) {
        case .gone: finish(id)
        case .later(let retryAfter): wait(id, retryAfter: retryAfter)
        }
    }

    private func finish(_ id: String) {
        do {
            try gated.remove(phone: id)
            try store.remove(id)
            pending.remove(id)
            needingUnlock.remove(id)
            waits[id] = nil
        } catch {
            // The next try gets the server's 401 and comes back here.
            Log.app.error("Could not delete the record of a removed phone: \(error)")
            wait(id, retryAfter: nil)
        }
    }

    private func wait(_ id: String, retryAfter: Int?) {
        let delay = min(waits[id].map { $0.delay * 2 } ?? Self.firstDelay, Self.longestDelay)
        let asked = TimeInterval(retryAfter ?? 0)
        waits[id] = Wait(delay: delay, until: now().addingTimeInterval(max(delay, asked)), fromServer: asked > 0)
    }

    private func send(origin: String, auth: RelayAuth) async -> Answer {
        guard let url = URL(string: origin + "/api/notifications/native/deregister") else { return .later(retryAfter: nil) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in auth.headerFields { request.setValue(value, forHTTPHeaderField: name) }
        guard let (body, response) = try? await transport(request, Self.maxReplyBytes),
              let http = response as? HTTPURLResponse
        else { return .later(retryAfter: nil) }
        return Self.answer(status: http.statusCode, body: body, retryAfter: NetworkError.retryAfterSeconds(from: http))
    }

    /// Only the server's own words end a record. Another `401`, from a proxy or a sign-in page on the way, does not.
    static func answer(status: Int, body: Data, retryAfter: Int?) -> Answer {
        struct Reply: Decodable { var ok: Bool?; var code: String? }
        let reply = try? JSONDecoder().decode(Reply.self, from: body)
        switch status {
        case 200 where reply?.ok == true: return .gone
        case 401 where ["device_revoked", "session_expired"].contains(reply?.code): return .gone
        case 401 where String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            == "invalid device credentials": return .gone
        default: return .later(retryAfter: retryAfter)
        }
    }
}
