//
//  KeyringSignInClient.swift
//  KyPost
//
//  The calls a Krotri Account sign-in makes to the hosted Mail server. Contract:
//  KyPost-Server docs/API.md, the native sign-in routes. The origin is compiled
//  in (`HostedMail`), every body is read bounded, and the sealed key is never
//  sent. Nothing here is logged: replies hold a device secret and a setup token.
//

import Foundation

/// What it takes to have the server remove the device the exchange created. It exists there from this moment, so
/// whoever holds this either saves the sign-in or has the device removed.
nonisolated struct CreatedPhone: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var deviceId: String
    var deviceSecret: String
    /// Nil when the reply did not say it readably.
    var endsAt: Date?

    var description: String { "CreatedPhone(redacted)" }
    var debugDescription: String { description }
}

/// The device the exchange created, with all a sign-in needs.
nonisolated struct SignedInDevice: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var deviceId: String
    var subscriberId: String
    var deviceSecret: String
    /// For claiming the binding once, nothing else.
    var setupToken: String
    /// The server refuses the device from then on, whatever it does.
    var hardExpiresAt: Date
    /// KyIdentity's own record, from the ID token, that its page handed over a key. The page never says it itself.
    /// Nil from a server too old to say: then nobody signs in (`KeyringSignInCoordinator`).
    var keyDelivered: Bool?

    var auth: RelayAuth { RelayAuth(deviceId: deviceId, deviceSecret: deviceSecret) }
    var description: String { "SignedInDevice(redacted)" }
    var debugDescription: String { description }
}

/// The account's keys as the server stores them.
nonisolated struct StoredMailKeys: Decodable, Equatable, Sendable {
    var hasIdentity: Bool
    var fingerprint: String?
    /// Empty until setup in the browser is finished.
    var publicKeyV6: String?
    var wrappedPrivateKey: String?
}

nonisolated enum KeyringSignInError: Error, Equatable {
    /// No answer, or the server is having trouble.
    case unreachable
    /// This attempt is over. A new one, with new secrets, may work.
    case unfinished
    case refused(String)

    var message: String {
        switch self {
        case .unreachable: "Could not reach \(Brand.name). Check your connection and try again."
        case .unfinished: "Sign-in didn't finish. Try again."
        case .refused(let text): text
        }
    }
}

nonisolated struct KeyringSignInClient: Sendable {
    private static let maxReplyBytes = 64 * 1024
    /// A 512 KiB keyring, sealed and in base64, with every contact's public key beside it.
    private static let maxKeysBytes = 8 * 1024 * 1024
    private static let setupTokenPrefix = "kyp_setup_"

    private let mail: HostedMail
    private let transport: KyIdentitySignOnClient.Transport

    init(mail: HostedMail, transport: @escaping KyIdentitySignOnClient.Transport) {
        self.mail = mail
        self.transport = transport
    }

    /// The checked address for the sign-in sheet, with the state and nonce to expect back.
    func start(_ attempt: KeyringAttempt) async throws -> (url: URL, state: String, nonce: String) {
        struct Reply: Decodable {
            var authorizeURL: String
            var state: String
            enum CodingKeys: String, CodingKey { case authorizeURL = "authorize_url", state }
        }
        let reply: Reply = try await post("/api/auth/native/oidc/start", body: [
            "platform": "ios", "keyring_pk": attempt.publicKey,
            "code_challenge": attempt.codeChallenge, "code_challenge_method": "S256",
        ])
        guard let checked = KeyringHandoff.checkAuthorizeURL(reply.authorizeURL, state: reply.state, attempt: attempt)
        else { throw KeyringSignInError.unfinished }
        return (checked.url, reply.state, checked.nonce)
    }

    /// Spends the code. From a reply on, the device exists at the server. `device` is nil when the reply names the
    /// phone and the rest cannot be used: the phone must be removed.
    func exchange(
        code: String, state: String, attempt: KeyringAttempt, deviceName: String, appVersion: String
    ) async throws -> (phone: CreatedPhone, device: SignedInDevice?) {
        struct Rest: Decodable {
            var subscriberId: String
            var setupToken: String
            var hardExpiresAt: Date
            /// Missing from an older server.
            var keyringDelivered: Bool?
        }
        /// The phone first, so that nothing else in the reply can lose it.
        struct Reply: Decodable {
            var phone: CreatedPhone
            var rest: Rest?

            enum CodingKeys: CodingKey { case deviceId, deviceSecret, hardExpiresAt }

            init(from decoder: any Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                phone = CreatedPhone(
                    deviceId: try fields.decode(String.self, forKey: .deviceId),
                    deviceSecret: try fields.decode(String.self, forKey: .deviceSecret),
                    endsAt: try? fields.decode(Date.self, forKey: .hardExpiresAt)
                )
                rest = try? Rest(from: decoder)
            }
        }
        let reply: Reply = try await post("/api/auth/native/oidc/exchange", body: [
            "platform": "ios", "code": code, "state": state, "code_verifier": attempt.codeVerifier,
            "keyring_pk": attempt.publicKey,
            "device_name": Self.clipped(deviceName), "app_version": Self.clipped(appVersion),
        ])
        let phone = reply.phone
        guard !phone.deviceId.isEmpty, !phone.deviceSecret.isEmpty else { throw KeyringSignInError.unfinished }
        guard let rest = reply.rest, !rest.subscriberId.isEmpty, rest.setupToken.hasPrefix(Self.setupTokenPrefix)
        else { return (phone, nil) }
        return (phone, SignedInDevice(
            deviceId: phone.deviceId, subscriberId: rest.subscriberId, deviceSecret: phone.deviceSecret,
            setupToken: rest.setupToken, hardExpiresAt: rest.hardExpiresAt, keyDelivered: rest.keyringDelivered
        ))
    }

    /// Who signed in. Works once, whether or not a later check fails.
    func claimBinding(_ device: SignedInDevice) async throws -> KeyringBinding {
        try await post(
            "/api/auth/sso/keyring-binding", body: [:], headers: ["Authorization": "Bearer \(device.setupToken)"]
        )
    }

    func mailKeys(_ device: SignedInDevice) async throws -> StoredMailKeys {
        try await send("GET", "/api/pgp/bootstrap", headers: device.auth.headerFields, limit: Self.maxKeysBytes)
    }

    // MARK: Transport

    private func post<Reply: Decodable>(
        _ path: String, body: [String: String], headers: [String: String] = [:]
    ) async throws -> Reply {
        let json = try JSONSerialization.data(withJSONObject: body)
        return try await send("POST", path, headers: headers, body: json, limit: Self.maxReplyBytes)
    }

    private func send<Reply: Decodable>(
        _ method: String, _ path: String, headers: [String: String], body: Data? = nil, limit: Int
    ) async throws -> Reply {
        guard let url = URL(string: mail.origin + path) else { throw KeyringSignInError.unreachable }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }

        let status: Int, data: Data
        do {
            (status, data) = try await transport(request, limit)
        } catch {
            try Task.checkCancellation()
            throw KeyringSignInError.unreachable
        }
        guard status == 200 else { throw Self.failure(status: status, body: data) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            // Not every system version reads fractions of a second in the plain style.
            return try (try? Date(text, strategy: .iso8601))
                ?? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        }
        // A reply that was cut short, or names a lone surrogate, does not decode.
        guard let reply = try? decoder.decode(Reply.self, from: data) else { throw KeyringSignInError.unfinished }
        return reply
    }

    static func failure(status: Int, body: Data) -> KeyringSignInError {
        struct Reply: Decodable { var code: String }
        switch (try? JSONDecoder().decode(Reply.self, from: body))?.code {
        case "account_disabled": return .refused("This account is turned off. Ask the person who manages it.")
        case "admin_refused": return .refused("Administrators sign in to \(Brand.name) in a browser.")
        case "export_only_refused": return .refused("This account can only export its data, in a browser.")
        case "device_limit_reached":
            return .refused("Too many devices are signed in to this account. Remove one in \(Brand.name) in your browser, then try again.")
        default: break
        }
        switch status {
        case 429: return .refused("Too many attempts. Try again later.")
        case 500...: return .unreachable
        default: return .unfinished
        }
    }

    /// The server refuses a longer name, which would end the sign-in.
    private static func clipped(_ text: String) -> String {
        var text = text
        while text.utf8.count > 256 { text.removeLast() }
        return text
    }
}
