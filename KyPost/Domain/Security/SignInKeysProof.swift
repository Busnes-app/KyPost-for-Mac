//
//  SignInKeysProof.swift
//  KyPost
//
//  Shows the server that this iPhone holds the mail keys it opened at native
//  sign-in. Nothing was delivered to it, and confirming also opens its
//  encrypted sends, so its device credential alone is not enough.
//  Contract: KyPost-Server docs/E2E_PGP.md, "Phones that signed in natively".
//

import Foundation

/// The exact bytes the server checks. `fingerprint` is the account's, as the
/// report sends it: the v4 key's, not the signing key's.
nonisolated func signInKeysMessage(deviceID: String, materialGeneration: UInt64, fingerprint: String) -> Data {
    Data("kypost-signin-keys/v1\n\(deviceID)\n\(materialGeneration)\n\(fingerprint.uppercased())".utf8)
}

/// Nil when the ring has no v6 key: such a phone has nothing to confirm.
nonisolated func signInKeysReport(
    ring: PgpKeyring,
    deviceID: String,
    crypto: GopenPGPCrypto
) throws -> EnrollmentReport? {
    guard let v6 = ring.members.first(where: { $0.fingerprint == ring.activeV6Fingerprint }) else { return nil }
    let message = signInKeysMessage(
        deviceID: deviceID,
        materialGeneration: ring.materialGeneration,
        fingerprint: ring.activeFingerprint
    )
    return .signInKeys(
        materialGeneration: ring.materialGeneration,
        fingerprint: ring.activeFingerprint,
        proof: try crypto.signDetached(message, privateKey: v6.armor)
    )
}
