//
//  SignInKeys.swift
//  KyPost
//
//  What a Krotri Account sign-in leaves on this phone: Mail's app key and the
//  mail keyring it opened, with the account they belong to. The material of
//  a `VaultRecordKind.signInKeys` record, so the two keys can never disagree
//  and one erase removes both.
//

import Foundation

/// Whose keys these are. Compared whole: a key is only ever kept for exactly this account.
nonisolated struct SignInAccount: Codable, Equatable, Sendable {
    var issuer: String
    var orgId: String
    var userId: String
    var clientId: String
}

nonisolated struct SignInKeys: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var account: SignInAccount
    var keyringVersion: String
    var keyVersion: UInt32
    /// 32 bytes.
    var appKey: Data
    /// The exact bytes `parsePgpKeyring` accepted.
    var mailKeyring: Data

    var description: String { "SignInKeys(redacted)" }
    var debugDescription: String { description }

    private static let fields: Set<String> = [
        "v", "issuer", "org_id", "user_id", "client_id", "keyring_version", "key_version", "app_key", "mail_keyring",
    ]

    /// Throws when these bytes would not read back as exactly this.
    func encoded() throws -> Data {
        guard let ring = String(data: mailKeyring, encoding: .utf8) else { throw EnrollmentVaultError.unreadableRecord }
        let data = try JSONSerialization.data(withJSONObject: [
            "v": 1, "issuer": account.issuer, "org_id": account.orgId, "user_id": account.userId,
            "client_id": account.clientId, "keyring_version": keyringVersion, "key_version": keyVersion,
            "app_key": appKey.base64EncodedString(), "mail_keyring": ring,
        ] as [String: Any])
        guard Self.decode(data) == self else { throw EnrollmentVaultError.unreadableRecord }
        return data
    }

    /// Nil for another version, a missing, extra or repeated field, or a key of the wrong length.
    static func decode(_ data: Data) -> SignInKeys? {
        guard !jsonHasDuplicateKeys(data),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(root.keys) == fields,
              let version = root["v"] as? NSNumber, jsonUnsignedInteger(version) == 1,
              let number = root["key_version"] as? NSNumber, let wide = jsonUnsignedInteger(number),
              let keyVersion = UInt32(exactly: wide), keyVersion > 0,
              let issuer = text(root["issuer"]), let orgId = text(root["org_id"]),
              let userId = text(root["user_id"]), let clientId = text(root["client_id"]),
              let keyringVersion = text(root["keyring_version"]), let ring = text(root["mail_keyring"]),
              let appKey = text(root["app_key"]).flatMap({ Data(base64Encoded: $0) }), appKey.count == 32
        else { return nil }
        return SignInKeys(
            account: SignInAccount(issuer: issuer, orgId: orgId, userId: userId, clientId: clientId),
            keyringVersion: keyringVersion, keyVersion: keyVersion, appKey: appKey, mailKeyring: Data(ring.utf8)
        )
    }

    private static func text(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text
    }

    /// The record to seal. `ring` is `mailKeyring`, validated.
    func record(ring: PgpKeyring) throws -> VaultRecord {
        guard ring.original == mailKeyring else { throw EnrollmentVaultError.unreadableRecord }
        return VaultRecord(
            kind: .signInKeys,
            material: try encoded(),
            identityFingerprint: ring.activeFingerprint,
            materialGeneration: ring.materialGeneration,
            envelopeVersion: envelopeVersionXWing
        )
    }
}
