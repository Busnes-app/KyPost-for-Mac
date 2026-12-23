//
//  MailKeyOpener.swift
//  KyPost
//
//  From an app key to what a sign-in stores: the mail keyring the server keeps,
//  opened, checked against the account's fingerprint, and the proof for the server.
//

import Foundation

/// Why a sign-in left no key on this phone. The person is signed in, and encrypted mail stays locked.
nonisolated enum NoMailKey: Equatable, Sendable {
    /// The page gave none, and none here belongs to the account's current keys.
    case notGiven
    /// The account has no finished keys yet.
    case setupUnfinished
    case hostileLocationProtection
    /// Without a passcode nothing would protect it.
    case noPasscode

    var message: String {
        switch self {
        case .notGiven:
            "Encrypted mail is locked because this device does not have your key. Sign in again to get it."
        case .setupUnfinished:
            "Finish setting up \(Brand.name) in your browser, then sign in again here."
        case .hostileLocationProtection:
            "Encrypted mail is locked. Hostile Location Protection is on, so this device keeps no key."
        case .noPasscode:
            "Encrypted mail is locked because this device has no passcode. Set one in the Settings app, then sign in again."
        }
    }
}

nonisolated struct MailKeyOpener: Sendable {
    let crypto: GopenPGPCrypto

    static func isSetUp(_ stored: StoredMailKeys) -> Bool {
        stored.hasIdentity && ![stored.fingerprint, stored.publicKeyV6, stored.wrappedPrivateKey].contains { ($0 ?? "").isEmpty }
    }

    /// Nil when this app key does not open the account's current keys, or they are not the ones the server names.
    /// `account` comes from a binding `KeyringHandoff.isOwn` accepted.
    func open(
        _ stored: StoredMailKeys, appKey: Data, account: SignInAccount, keyringVersion: String, keyVersion: UInt32,
        deviceId: String
    ) throws -> SignInCommit.Keys? {
        guard let wrapped = stored.wrappedPrivateKey, let fingerprint = stored.fingerprint,
              let plaintext = KeyringHandoff.openEnvelope(
                  wrapped, purpose: "mail-keyring", orgId: account.orgId, userId: account.userId,
                  keyVersion: keyVersion, appKey: appKey
              ),
              let ring = parsePgpKeyring(plaintext, expectedActiveFingerprint: fingerprint, inspector: crypto),
              case .signInKeys(_, _, let proof) = try signInKeysReport(ring: ring, deviceID: deviceId, crypto: crypto)
        else { return nil }
        let keys = SignInKeys(
            account: account, keyringVersion: keyringVersion, keyVersion: keyVersion, appKey: appKey, mailKeyring: plaintext
        )
        return .new(keys, ring: ring, proof: proof)
    }
}
