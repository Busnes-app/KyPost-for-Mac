//
//  AccountAccess.swift
//  KyPost
//
//  What a refusal from the server means for a phone signed in with Krotri, and the
//  only place that acts on one. Contract: KyPost-Server docs/CLIENTS-AND-PUSH.md,
//  "Why a paired device is refused". Android: push/AccountAccess.kt.
//
//  - Only `code` counts, never the status alone or the text.
//  - Everything but a confirmed removal keeps mail, keys and credential: access
//    pauses, requests stop, and the person is told what to do.
//  - Data goes in one case: two different routes, both asked afresh, answer
//    `device_revoked`.
//
//  A phone paired by QR or link is not judged here.
//

import Foundation
import Observation

@Observable
@MainActor
final class AccountAccess {
    enum Pause: String, Codable, Sendable {
        /// Signing in again is the way back: the sign-in ended, or the server does not know this phone.
        case signIn
        /// The organization is suspended. Nothing the person can do here.
        case organization
    }

    nonisolated enum Answer: Equatable, Sendable {
        case valid, expired, organization, revoked
        /// A 401 that gives no reason: a proxy, a fault, or a credential the server does not know.
        case refused
        /// Says nothing about access.
        case unclear
    }

    private struct Stored: Codable, Equatable {
        var phone: String
        var pause: Pause
    }

    static let key = "access.pause"
    /// The least time between two checks that only a 401 without a reason asked for.
    static let askAgain: TimeInterval = 60

    /// Names its phone, so the next sign-in, which makes another, is never paused by it.
    private var stored: Stored?
    @ObservationIgnored private var running: Task<Void, Never>?
    /// Refusals with a reason so far. A newer one is never overruled by a check already under way.
    @ObservationIgnored private var refusals = 0
    @ObservationIgnored private var askedAt = Date.distantPast

    private let defaults: UserDefaults
    private let phone: () -> String?
    /// The signed-in phone's pairing with its secret; nil while locked, or not signed in.
    private let credentials: () -> Pairing?
    private let transport: HTTPClient.Transport
    private let now: () -> Date
    @ObservationIgnored var erase: () async -> Void = {}
    /// Mail already on the lock screen is mail shown.
    @ObservationIgnored var onPaused: () -> Void = {}
    @ObservationIgnored var onLifted: () -> Void = {}

    init(
        defaults: UserDefaults, phone: @escaping () -> String?, credentials: @escaping () -> Pairing?,
        transport: @escaping HTTPClient.Transport, now: @escaping () -> Date = { Date() }
    ) {
        self.defaults = defaults
        self.phone = phone
        self.credentials = credentials
        self.transport = transport
        self.now = now
        stored = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
    }

    /// Why nothing of the account is shown or asked for now.
    var pause: Pause? {
        guard let stored, stored.phone == phone() else { return nil }
        return stored.pause
    }

    /// A sign-in was saved.
    func signedIn() { set(nil) }

    private func set(_ pause: Pause?) {
        let next = pause.flatMap { pause in phone().map { Stored(phone: $0, pause: pause) } }
        if next != nil, self.pause == nil { EnrollmentSession.shared.clear() }
        stored = next
        defaults.set(next.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.key)
        if next != nil { onPaused() }
    }

    // MARK: The client's requests

    /// Throws for a request that has to wait until access is back.
    func admit(_ request: URLRequest) throws {
        guard pause != nil, let stored, Self.device(of: request) == stored.phone else { return }
        let path = request.url?.path() ?? ""
        // Leaving the account, and approving a sign-in on the web, show no mail.
        guard path.hasSuffix("/native/deregister") || path.contains("/api/mfa/") else { throw NetworkError.unauthorized }
    }

    /// Reads the answer to one of the app's own requests.
    func saw(_ body: Data, _ response: URLResponse, for request: URLRequest) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 401 || http.statusCode == 403,
              let device = Self.device(of: request), device == phone()
        else { return }
        switch Self.answer(http.statusCode, body) {
        case .revoked, .expired:
            refusals += 1
            set(.signIn)
        case .organization:
            refusals += 1
            set(.organization)
        case .refused where now().timeIntervalSince(askedAt) >= Self.askAgain: break
        case .refused, .valid, .unclear: return
        }
        Task { await check() }
    }

    private static func device(of request: URLRequest) -> String? {
        request.value(forHTTPHeaderField: "X-Kypost-Device-Id")
    }

    nonisolated static func answer(_ status: Int, _ body: Data) -> Answer {
        struct Reply: Decodable { var code: String? }
        let code = (try? JSONDecoder().decode(Reply.self, from: body))?.code
        return switch (status, code) {
        case (401, "device_revoked"): .revoked
        case (401, "session_expired"): .expired
        case (401, _): .refused
        case (403, "org_not_active"): .organization
        default: .unclear
        }
    }

    // MARK: Asking

    /// Asks two routes with handlers of their own, then lifts the pause, keeps it, or erases a removed account.
    func check() async {
        if let running { return await running.value }
        let task = Task {
            var before: Int
            repeat {
                before = refusals
                await ask()
            } while refusals != before
            running = nil
        }
        running = task
        await task.value
    }

    private func ask() async {
        askedAt = now()
        guard let asked = credentials() else { return }
        let before = refusals
        async let first = probe(asked, "/api/notifications/native/pull") { $0["cursor"] is NSNumber }
        async let second = probe(asked, "/api/settings/mail") { $0["conversations"] is Bool }
        let answers = await [first, second]
        // Signed in again, or locked, while the answers were on their way.
        guard let here = credentials(), RelayAuth(pairing: here) == RelayAuth(pairing: asked) else { return }

        if answers.allSatisfy({ $0 == .revoked }) {
            set(.signIn)
            await erase()
        } else if answers.contains(.revoked) || answers.contains(.expired) || answers == [.refused, .refused] {
            set(.signIn)
        } else if answers.contains(.organization) {
            set(.organization)
        } else if answers == [.valid, .valid], refusals == before, pause != nil {
            set(nil)
            onLifted()
        }
    }

    private func probe(_ pairing: Pairing, _ path: String, knows: @Sendable ([String: Any]) -> Bool) async -> Answer {
        guard let url = URL(string: pairing.srv + path) else { return .unclear }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        for (name, value) in RelayAuth(pairing: pairing).headerFields { request.setValue(value, forHTTPHeaderField: name) }
        guard let (body, response) = try? await transport(request), let http = response as? HTTPURLResponse else { return .unclear }
        guard http.statusCode == 200 else { return Self.answer(http.statusCode, body) }
        // Anything on the way can say 200. Only the server knows the body.
        let reply = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        return reply.map(knows) == true ? .valid : .unclear
    }
}
