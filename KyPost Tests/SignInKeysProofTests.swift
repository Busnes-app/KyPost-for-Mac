import Foundation
import Testing
@testable import KyPost

/// The server tests the same vector, so neither side can change the signed bytes alone.
@MainActor
struct SignInKeysProofTests {
    private struct Vector: Decodable {
        var deviceId: String
        var materialGeneration: UInt64
        var fingerprint: String
        var message: String
        var proof: String
    }

    private let crypto = GopenPGPCrypto()
    private let vector: Vector

    init() throws {
        vector = try JSONDecoder().decode(Vector.self, from: Data(PqcFixtures.signInKeysProof.utf8))
    }

    private func message(generation: UInt64? = nil) -> Data {
        // Lower case on purpose: the signed text is always upper case.
        signInKeysMessage(
            deviceID: vector.deviceId,
            materialGeneration: generation ?? vector.materialGeneration,
            fingerprint: vector.fingerprint.lowercased()
        )
    }

    private func verifies(_ proof: String, _ message: Data) -> Bool {
        crypto.verifyDetached(signedBytes: message, armoredSignature: proof, signerKeys: [PqcFixtures.pqPublic]).valid
    }

    private func ring(v6: Bool) throws -> PgpKeyring {
        let members = try [PqcFixtures.v4Private, PqcFixtures.pqPrivate].map { armor in
            let found = try #require(crypto.inspectPrivateKey(armored: Data(armor.utf8)))
            return PgpKeyring.Member(
                fingerprint: found.primaryFingerprint, armor: Data(armor.utf8), keyFingerprints: found.keyFingerprints
            )
        }
        return PgpKeyring(
            original: Data(), materialGeneration: vector.materialGeneration,
            activeFingerprint: members[0].fingerprint, activeV6Fingerprint: v6 ? members[1].fingerprint : nil,
            keyFingerprints: Set(members.flatMap(\.keyFingerprints)), members: members
        )
    }

    @Test func theSharedVectorIsWhatThisAppSigns() {
        #expect(String(decoding: message(), as: UTF8.self) == vector.message)
        #expect(verifies(vector.proof, message()))
        #expect(!verifies(vector.proof, message(generation: vector.materialGeneration + 1)))
    }

    @Test func theReportIsSignedByTheV6KeyAndSendsEveryField() throws {
        let made = try signInKeysReport(ring: ring(v6: true), deviceID: vector.deviceId, crypto: crypto)
        let report = try #require(made)
        let encoded = try JSONEncoder().encode(EnrollmentStateRequest(report))
        let object = try JSONSerialization.jsonObject(with: encoded)
        let body = try #require(object as? [String: Any])
        #expect(Set(body.keys) == [
            "openpgp", "encryptionEnrolled", "envelopeVersion", "materialGeneration", "fingerprint", "proof",
        ])
        #expect(body["encryptionEnrolled"] as? Bool == true)
        #expect(body["envelopeVersion"] as? Int == 6)
        #expect(body["materialGeneration"] as? Int == 3)
        #expect(body["fingerprint"] as? String == vector.fingerprint)
        #expect(body["openpgp"] as? [String] == ["v4", "v6", "rfc9980"])
        let proof = try #require(body["proof"] as? String)
        #expect(proof.hasPrefix("-----BEGIN PGP SIGNATURE-----"))
        // The server reads at most 16 KiB.
        #expect(encoded.count < 16 << 10)
        #expect(verifies(proof, message()))
    }

    @Test func aRingWithoutAV6KeyHasNothingToConfirm() throws {
        let report = try signInKeysReport(ring: ring(v6: false), deviceID: vector.deviceId, crypto: crypto)
        #expect(report == nil)
    }
}
