//
//  KeyringHandoff.swift
//  KyPost
//
//  Krotri Account sign-in on iPhone: the checks on what the sign-in page and the
//  Mail server send, and opening the sealed app key. Pure functions; nothing here
//  talks to the network, stores or logs. Contract: KyIdentity-server
//  docs/KEYRING.md and the iOS sign-in design, sections 2 and 4. The wire formats
//  are ky-primitives `keyringhandoff`, whose vectors the tests read.
//

import CryptoKit
import Foundation

/// The hosted Mail a build signs in to. Compiled in: no server answer changes it.
nonisolated struct HostedMail: Equatable, Sendable {
    let host: String
    let issuer: String

    static let production = HostedMail(host: "mail.krotri.app", issuer: "https://id.krotri.app")
    static let staging = HostedMail(host: "mail.staging.krotri.app", issuer: "https://id.staging.krotri.app")

    /// A staging build signs in to staging only.
    static let current = (Bundle.main.bundleIdentifier ?? "").hasSuffix(".staging") ? staging : production

    static let clientId = "kypost"
    static let callbackPath = "/auth/ios/callback"
    var origin: String { "https://\(host)" }
    var redirectURI: String { origin + Self.callbackPath }
}

/// One attempt's own secrets, in memory only. The owner wipes `seed` when the attempt ends.
nonisolated struct KeyringAttempt {
    let mail: HostedMail
    var seed: Data
    let codeVerifier: String
    let publicKey: String

    init(mail: HostedMail) throws {
        guard let verifier = SignOnHandoff.makeNonce() else { throw EnrollmentVaultError.unavailable }
        try self.init(mail: mail, seed: XWingCrypto.generateSeed(), codeVerifier: verifier)
    }

    init(mail: HostedMail, seed: Data, codeVerifier: String) throws {
        self.mail = mail
        self.seed = seed
        self.codeVerifier = codeVerifier
        publicKey = try SignOnHandoff.base64url(XWingCrypto.publicKey(seed: seed))
    }

    var codeChallenge: String {
        SignOnHandoff.base64url(Data(SHA256.hash(data: Data(codeVerifier.utf8))))
    }
}

/// What the page put in the callback's fragment, checked for shape but not opened.
nonisolated struct SealedAppKey: Equatable, Sendable {
    let packet: Data
    let keyVersion: UInt32
    let keyringVersion: String
}

nonisolated enum KeyringCallback: Equatable, Sendable {
    /// `key` is nil when the page signed the person in without a key.
    case code(String, key: SealedAppKey?)
    /// KyIdentity ended the sign-in, for example because it took too long.
    case ended(String)
}

/// The Mail server's record of who signed in. Holds the spent code and nonce: never log it.
nonisolated struct KeyringBinding: Decodable, Equatable, Sendable {
    let handoffExpected: Bool
    let issuer: String
    let orgId: String
    let userId: String
    let clientId: String
    let redirectURI: String
    let code: String
    let nonce: String
    let keyringPK: String

    enum CodingKeys: String, CodingKey {
        case handoffExpected = "handoff_expected"
        case issuer
        case orgId = "org_id"
        case userId = "user_id"
        case clientId = "client_id"
        case redirectURI = "redirect_uri"
        case code
        case nonce
        case keyringPK = "keyring_pk"
    }
}

nonisolated enum KeyringHandoff {
    private static let packetBytes = 1169
    private static let appKeyBytes = 32
    private static let maxKeyVersion: UInt32 = 2_147_483_647
    private static let maxIdBytes = 512

    // MARK: Before the sheet opens

    /// The address to open and the nonce to remember, or nil if the server's `authorize_url` differs in any way
    /// from what this attempt asked for.
    static func checkAuthorizeURL(_ raw: String, state: String, attempt: KeyringAttempt) -> (url: URL, nonce: String)? {
        // The whole front, so no user info, port, other host or other path fits.
        let front = attempt.mail.issuer + "/oauth/authorize?"
        guard raw.hasPrefix(front), !raw.contains("#"),
              let query = parameters(raw.dropFirst(front.count)),
              !state.isEmpty, query["state"] == state,
              query["client_id"] == HostedMail.clientId,
              query["redirect_uri"] == attempt.mail.redirectURI,
              query["keyring_pk"] == attempt.publicKey,
              query["code_challenge"] == attempt.codeChallenge,
              query["code_challenge_method"] == "S256",
              let nonce = query["nonce"], !nonce.isEmpty,
              !(query["prompt"] ?? "").contains("none"),
              let url = URL(string: raw, encodingInvalidCharacters: false)
        else { return nil }
        return (url, nonce)
    }

    // MARK: The callback

    /// Nil unless this is exactly the attempt's own callback. `ASWebAuthenticationSession` compares loosely, so
    /// the whole address is checked again. A damaged key also gives nil, never "no key".
    static func parseCallback(_ url: URL, state: String, mail: HostedMail) -> KeyringCallback? {
        let raw = url.absoluteString
        let front = mail.redirectURI + "?"
        guard raw.hasPrefix(front) else { return nil }
        let parts = raw.dropFirst(front.count).split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let query = parameters(parts[0]), !state.isEmpty, query["state"] == state else { return nil }
        if let error = query["error"] {
            return query["code"] == nil && parts.count == 1 && !error.isEmpty ? .ended(error) : nil
        }
        guard let code = query["code"], !code.isEmpty else { return nil }
        guard parts.count == 2 else { return .code(code, key: nil) }
        guard let key = sealedKey(parts[1]) else { return nil }
        return .code(code, key: key)
    }

    private static func sealedKey(_ fragment: Substring) -> SealedAppKey? {
        guard let fields = parameters(fragment), Set(fields.keys) == ["kh", "kh_pk", "kh_kv", "kh_rv"],
              fields["kh_pk"] == "xwing:1",
              let packet = fields["kh"].flatMap(decodeBase64URL), packet.count == packetBytes, packet.first == 1,
              let version = fields["kh_kv"].flatMap({ UInt32($0) }), (1...maxKeyVersion).contains(version),
              fields["kh_kv"] == String(version),
              let ring = fields["kh_rv"], UUID(uuidString: ring)?.uuidString.lowercased() == ring
        else { return nil }
        return SealedAppKey(packet: packet, keyVersion: version, keyringVersion: ring)
    }

    // MARK: Who signed in, and the key

    /// True only for a binding of this very attempt, which names a person and their organisation.
    static func isOwn(_ binding: KeyringBinding, attempt: KeyringAttempt, code: String, nonce: String) -> Bool {
        binding.issuer == attempt.mail.issuer
            && binding.clientId == HostedMail.clientId
            && binding.redirectURI == attempt.mail.redirectURI
            && binding.keyringPK == attempt.publicKey
            && !code.isEmpty && binding.code == code
            && !nonce.isEmpty && binding.nonce == nonce
            && [binding.orgId, binding.userId].allSatisfy {
                (1...maxIdBytes).contains($0.utf8.count) && !$0.utf8.contains(0)
            }
    }

    /// Whether the callback brought a key exactly when one was sent. A key can come without `delivered` (unlocked with
    /// the Emergency Kit), never without the handoff.
    static func isComplete(_ key: SealedAppKey?, binding: KeyringBinding, delivered: Bool) -> Bool {
        key == nil ? !delivered : binding.handoffExpected
    }

    /// The 32-byte app key, or nil. Call `isOwn` first: only checked values may enter the transcript.
    static func open(_ key: SealedAppKey, binding: KeyringBinding, seed: Data) -> Data? {
        let transcript = transcript([
            .text("ky-keyring/1"), .text("handoff-xwing/2"), .text(binding.issuer), .text(binding.orgId),
            .text(binding.userId), .text(key.keyringVersion), .text(binding.clientId), .number(key.keyVersion),
            .text(binding.code), .text(binding.redirectURI), .text(binding.keyringPK), .text(binding.nonce),
        ])
        let info = Data("kyidentity/keyring-handoff/2\0".utf8) + transcript
        guard let appKey = XWingCrypto.open(seed: seed, info: info, aad: transcript, sealed: key.packet),
              appKey.count == appKeyBytes
        else { return nil }
        return appKey
    }

    enum Field {
        case text(String)
        case number(UInt32)
    }

    /// The bytes ECMAScript's `JSON.stringify` gives for the array. By hand, because Foundation's encoders
    /// escape `/`.
    static func transcript(_ fields: [Field]) -> Data {
        let body = fields.map { field in
            switch field {
            case .number(let value): return String(value)
            case .text(let value):
                var out = "\""
                for scalar in value.unicodeScalars {
                    switch scalar {
                    case "\"": out += "\\\""
                    case "\\": out += "\\\\"
                    case "\u{8}": out += "\\b"
                    case "\u{c}": out += "\\f"
                    case "\n": out += "\\n"
                    case "\r": out += "\\r"
                    case "\t": out += "\\t"
                    case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
                    default: out.unicodeScalars.append(scalar)
                    }
                }
                return out + "\""
            }
        }
        return Data("[\(body.joined(separator: ","))]".utf8)
    }

    // MARK: What the app key opens

    /// Opens a `keyring/1:` envelope of this account, such as `mail-keyring`. Nil for another account, purpose
    /// or key version, or a changed byte. The ids come from a binding `isOwn` accepted, so they hold no NUL.
    static func openEnvelope(
        _ wrapped: String, purpose: String, orgId: String, userId: String, keyVersion: UInt32, appKey: Data
    ) -> Data? {
        let prefix = "keyring/1:"
        guard appKey.count == appKeyBytes, wrapped.hasPrefix(prefix),
              let envelope = Data(base64Encoded: String(wrapped.dropFirst(prefix.count))), envelope.count >= 17 + 16,
              envelope[0] == 1, envelope[1..<5].reduce(0, { $0 << 8 | UInt32($1) }) == keyVersion, keyVersion > 0
        else { return nil }
        let info = Data(["kypost/keyring-wrap/v1", orgId, userId, purpose, String(keyVersion)].joined(separator: "\0").utf8)
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: appKey), salt: Data(count: 32), info: info, outputByteCount: 32
        )
        guard let box = try? AES.GCM.SealedBox(combined: envelope.dropFirst(5)) else { return nil }
        return try? AES.GCM.open(box, using: key, authenticating: info)
    }

    // MARK: Strict parsing

    /// Form parameters. Nil when a name appears twice or is itself encoded, or anything is badly encoded.
    private static func parameters(_ query: Substring) -> [String: String]? {
        var found: [String: String] = [:]
        for pair in query.split(separator: "&", omittingEmptySubsequences: false) {
            let halves = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard halves.count == 2, !halves[0].isEmpty,
                  halves[0].utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }),
                  let value = halves[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding,
                  found.updateValue(value, forKey: String(halves[0])) == nil
            else { return nil }
        }
        return found
    }

    /// Canonical, unpadded base64url only.
    private static func decodeBase64URL(_ text: String) -> Data? {
        let standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: standard + padding), SignOnHandoff.base64url(data) == text else { return nil }
        return data
    }
}
