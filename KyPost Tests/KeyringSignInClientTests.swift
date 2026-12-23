import Foundation
import Testing
@testable import KyPost

@MainActor
struct KeyringSignInClientTests {
    private let attempt: KeyringAttempt
    private let device = SignedInDevice(
        deviceId: "d1", subscriberId: "s1", deviceSecret: "secret", setupToken: "kyp_setup_abc", hardExpiresAt: .distantFuture
    )
    private let seen = Box<[(request: URLRequest, limit: Int)]>([])

    init() throws {
        attempt = try KeyringAttempt(mail: .staging, seed: Data(repeating: 7, count: 32), codeVerifier: String(repeating: "v", count: 43))
    }

    private func client(_ json: String, status: Int = 200) -> KeyringSignInClient {
        KeyringSignInClient(mail: .staging) { [seen] request, limit in
            seen.mutate { $0.append((request, limit)) }
            return (status, Data(json.utf8))
        }
    }

    private func sent() throws -> (request: URLRequest, body: [String: String], limit: Int) {
        #expect(seen.value.count == 1)
        let one = try #require(seen.value.first)
        let body = try one.request.httpBody.map { try #require(JSONSerialization.jsonObject(with: $0) as? [String: String]) }
        return (one.request, body ?? [:], one.limit)
    }

    private func authorizeURL(host: String = "id.staging.krotri.app") throws -> String {
        var parts = try #require(URLComponents(string: "https://\(host)/oauth/authorize"))
        parts.queryItems = [
            "client_id": "kypost", "redirect_uri": HostedMail.staging.redirectURI, "response_type": "code", "state": "st",
            "nonce": "no", "code_challenge": attempt.codeChallenge, "code_challenge_method": "S256", "keyring_pk": attempt.publicKey,
        ].map { URLQueryItem(name: $0.key, value: $0.value) }
        return try #require(parts.string)
    }

    private func startReply(_ url: String) throws -> String {
        try String(decoding: JSONSerialization.data(withJSONObject: ["authorize_url": url, "state": "st"]), as: UTF8.self)
    }

    private func exchangeReply(_ changes: [String: Any?] = [:]) throws -> String {
        var fields: [String: Any] = [
            "deviceId": "d1", "subscriberId": "s1", "deviceSecret": "secret", "setupToken": "kyp_setup_abc",
            "setupTokenExpiresAt": "2026-12-23T10:05:00Z", "userId": "u", "orgId": "o", "handoffExpected": true,
            "keyringDelivered": true,
            "expiresAt": "2027-01-06T10:00:00Z", "hardExpiresAt": "2027-01-22T10:00:00Z",
        ]
        for (name, value) in changes { fields[name] = value }
        return try String(decoding: JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
    }

    private func exchange(_ client: KeyringSignInClient, name: String = "iPhone") async throws -> (phone: CreatedPhone, device: SignedInDevice?) {
        try await client.exchange(code: "c", state: "st", attempt: attempt, deviceName: name, appVersion: "1.2")
    }

    // MARK: What is sent

    @Test func startSendsThePublicHalvesOnly() async throws {
        let started = try await client(try startReply(authorizeURL())).start(attempt)
        #expect(started.state == "st" && started.nonce == "no")
        #expect(started.url.host() == "id.staging.krotri.app")
        let (request, body, limit) = try sent()
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://mail.staging.krotri.app/api/auth/native/oidc/start")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData && request.timeoutInterval == 15)
        #expect(limit == 64 * 1024)
        #expect(body == [
            "platform": "ios", "keyring_pk": attempt.publicKey,
            "code_challenge": attempt.codeChallenge, "code_challenge_method": "S256",
        ])
    }

    @Test func aStartNamingAnotherServerIsRefused() async throws {
        let other = client(try startReply(authorizeURL(host: "id.krotri.app")))
        await #expect(throws: KeyringSignInError.unfinished) { try await other.start(attempt) }
    }

    @Test func exchangeSendsTheVerifierAndKeepsTheDevice() async throws {
        let got = try await exchange(client(try exchangeReply()))
        var want = device
        want.keyDelivered = true
        want.hardExpiresAt = try Date("2027-01-22T10:00:00Z", strategy: .iso8601)
        #expect(got.device == want)
        #expect(got.phone == CreatedPhone(deviceId: "d1", deviceSecret: "secret", endsAt: want.hardExpiresAt))
        let (request, body, _) = try sent()
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://mail.staging.krotri.app/api/auth/native/oidc/exchange")
        #expect(body == [
            "platform": "ios", "code": "c", "state": "st", "code_verifier": attempt.codeVerifier,
            "keyring_pk": attempt.publicKey, "device_name": "iPhone", "app_version": "1.2",
        ])
    }

    @Test func aLongDeviceNameIsCutToWhatTheServerTakes() async throws {
        _ = try await exchange(client(try exchangeReply()), name: String(repeating: "é", count: 127) + "a" + "éé")
        #expect(try sent().body["device_name"] == String(repeating: "é", count: 127) + "a")
    }

    @Test func theBindingIsClaimedWithTheSetupTokenOnly() async throws {
        let reply = """
        {"handoff_expected":true,"issuer":"i","org_id":"o","user_id":"u","client_id":"kypost","redirect_uri":"r",\
        "code":"c","nonce":"n","keyring_pk":"p"}
        """
        let binding = try await client(reply).claimBinding(device)
        #expect(binding.handoffExpected && binding.userId == "u")
        let (request, body, _) = try sent()
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://mail.staging.krotri.app/api/auth/sso/keyring-binding")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer kyp_setup_abc")
        #expect(body.isEmpty)
        for name in device.auth.headerFields.keys { #expect(request.value(forHTTPHeaderField: name) == nil) }
    }

    @Test func theStoredKeysAreReadAsTheDevice() async throws {
        let keys = try await client(#"{"hasIdentity":true,"fingerprint":"f","publicKeyV6":"p","wrappedPrivateKey":"keyring/1:x","contacts":[]}"#)
            .mailKeys(device)
        #expect(keys == StoredMailKeys(hasIdentity: true, fingerprint: "f", publicKeyV6: "p", wrappedPrivateKey: "keyring/1:x"))
        let (request, _, limit) = try sent()
        #expect(request.httpMethod == "GET" && request.httpBody == nil)
        #expect(request.url?.absoluteString == "https://mail.staging.krotri.app/api/pgp/bootstrap")
        #expect(limit == 8 * 1024 * 1024)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        for (name, value) in device.auth.headerFields { #expect(request.value(forHTTPHeaderField: name) == value) }
    }

    @Test func anAccountWithoutKeysStillAnswers() async throws {
        #expect(try await client(#"{"hasIdentity":false}"#).mailKeys(device) == StoredMailKeys(hasIdentity: false))
    }

    /// The phone exists at the server by then, so an older one's reply still has to name it.
    @Test func anOlderServersReplyIsRead() async throws {
        let got = try #require(try await exchange(client(try exchangeReply(["keyringDelivered": nil]))).device)
        #expect(got.deviceId == "d1" && got.deviceSecret == "secret" && got.keyDelivered == nil)
    }

    // MARK: Bad replies

    @Test(arguments: ["deviceId", "deviceSecret"])
    func aReplyWithoutThePhoneIsNone(field: String) async throws {
        for value in ["", nil, 7] as [Any?] {
            let bad = client(try exchangeReply([field: value]))
            await #expect(throws: KeyringSignInError.unfinished) { try await exchange(bad) }
        }
    }

    /// The phone exists at the server by then, so it is named whatever else is wrong.
    @Test(arguments: ["subscriberId", "setupToken", "hardExpiresAt", "keyringDelivered"])
    func whateverElseIsWrongThePhoneIsRead(field: String) async throws {
        for value in ["", nil, 7, "session_abc", ["a": 1]] as [Any?] {
            // Any text is a subscriber, and an older server does not say whether a key was delivered.
            if field == "subscriberId", value as? String == "session_abc" { continue }
            if field == "keyringDelivered", value == nil { continue }
            let got = try await exchange(client(try exchangeReply([field: value])))
            #expect(got.device == nil && got.phone.deviceId == "d1" && got.phone.deviceSecret == "secret")
            #expect((got.phone.endsAt == nil) == (field == "hardExpiresAt"))
        }
    }

    @Test(arguments: ["2027-01-22T10:00:00.5Z", "2027-01-22T10:00:00.500Z", "2027-01-22T10:00:00.500000000Z", "2027-01-22T12:00:00.500+02:00"])
    func anEndWithFractionsOfASecondIsRead(text: String) async throws {
        let got = try await exchange(client(try exchangeReply(["hardExpiresAt": text])))
        let end = try #require(got.device?.hardExpiresAt)
        let whole = try Date("2027-01-22T10:00:00Z", strategy: .iso8601)
        #expect(abs(end.timeIntervalSince(whole) - 0.5) < 0.001 && got.phone.endsAt == end)
    }

    @Test func aReplyCutShortDoesNotCount() async throws {
        let cut = client(String(try exchangeReply().dropLast()))
        await #expect(throws: KeyringSignInError.unfinished) { try await exchange(cut) }
    }

    @Test func noAnswerIsUnreachable() async {
        let dead = KeyringSignInClient(mail: .staging) { _, _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: KeyringSignInError.unreachable) { try await dead.mailKeys(device) }
    }

    @Test func aCancelledCallIsNotAnError() async {
        let waiting = KeyringSignInClient(mail: .staging) { _, _ in
            try? await Task.sleep(for: .seconds(30))
            throw URLError(.cancelled)
        }
        let device = device
        let call = Task { try await waiting.mailKeys(device) }
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
    }

    @Test func refusalsSayWhatToDo() {
        func failure(_ status: Int, _ code: String? = nil) -> KeyringSignInError {
            KeyringSignInClient.failure(status: status, body: Data((code.map { #"{"error":"\#($0)","code":"\#($0)"}"# } ?? "<html>").utf8))
        }
        #expect(failure(403, "account_disabled").message.contains("turned off"))
        #expect(failure(403, "admin_refused").message.contains("Administrators"))
        #expect(failure(403, "export_only_refused").message.contains("export"))
        #expect(failure(409, "device_limit_reached").message.contains("Too many devices"))
        #expect(failure(429, "too_many_requests").message.contains("Too many attempts"))
        #expect(failure(503, "sso_unavailable") == .unreachable)
        #expect(failure(502) == .unreachable)
        #expect(failure(500) == .unreachable)
        #expect(failure(400, "code_expired") == .unfinished)
        #expect(failure(404, "flow_not_found") == .unfinished)
        #expect(failure(403, "session_revoked") == .unfinished)
        #expect(failure(401) == .unfinished)
    }

    @Test func aRefusalReachesTheCaller() async throws {
        let no = client(#"{"code":"account_disabled"}"#, status: 403)
        await #expect(throws: KeyringSignInClient.failure(status: 403, body: Data(#"{"code":"account_disabled"}"#.utf8))) {
            try await no.mailKeys(device)
        }
        // A success status other than 200 is not a reply this app knows.
        let odd = client(try exchangeReply(), status: 202)
        await #expect(throws: KeyringSignInError.unfinished) { try await exchange(odd) }
    }

    @Test func aDeviceDoesNotPrintItsSecrets() {
        let phone = CreatedPhone(deviceId: "d1", deviceSecret: "secret", endsAt: nil)
        #expect(!"\(device)\(String(reflecting: device))\(phone)\(String(reflecting: phone))".contains("secret"))
    }
}
