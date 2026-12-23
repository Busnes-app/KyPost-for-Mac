//
//  XWingCrypto.swift
//  KyPost
//
//  X-Wing (ML-KEM-768 + X25519) HPKE for device enrollment and the vault, on
//  Apple's CryptoKit. The wire format is ky-primitives `xwing` version 1,
//  which KyPost-Server and the web app write:
//
//      0x01 || enc (1120) || HPKE base ciphertext (KEM 0x647A, HKDF-SHA256,
//      AES-256-GCM), empty AEAD aad unless the caller passes one
//

import CryptoKit
import Foundation

/// Byte-only seam; no key type escapes into enrollment or storage. Callers own
/// and wipe the seed and plaintext buffers.
nonisolated enum XWingCrypto {
    private typealias KEM = XWingMLKEM768X25519

    private static let suite = HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256
    private static let version: UInt8 = 1
    private static let seedBytes = 32
    private static let publicKeyBytes = 1216
    private static let encBytes = 1120
    /// ML-KEM-768's three packed polynomials, at the front of the public key.
    private static let encapsulationKeyVectorBytes = 3 * 384
    /// The X25519 share, at the end of the public key.
    private static let x25519Bytes = 32
    private static let tagBytes = 16

    static func generateSeed() throws -> Data {
        do {
            return try KEM.PrivateKey.generate().seedRepresentation
        } catch {
            throw EnrollmentVaultError.unavailable
        }
    }

    static func publicKey(seed: Data) throws -> Data {
        guard let key = privateKey(seed) else { throw EnrollmentVaultError.unavailable }
        return key.publicKey.rawRepresentation
    }

    static func isValidPublicKey(_ key: Data) -> Bool { parse(key) != nil }

    static func seal(publicKey: Data, info: Data, plaintext: Data) throws -> Data {
        guard isLabelled(info), let key = parse(publicKey) else { throw EnrollmentVaultError.unavailable }
        do {
            var sender = try HPKE.Sender(recipientKey: key, ciphersuite: suite, info: info)
            return try Data([version]) + sender.encapsulatedKey + sender.seal(plaintext)
        } catch {
            throw EnrollmentVaultError.unavailable
        }
    }

    /// nil for a wrong key or info, a changed byte or another format; it never says which.
    static func open(seed: Data, info: Data, aad: Data = Data(), sealed: Data) -> Data? {
        guard isLabelled(info), sealed.first == version, sealed.count >= 1 + encBytes + tagBytes,
              let key = privateKey(seed)
        else { return nil }
        let body = sealed.dropFirst()
        guard var recipient = try? HPKE.Recipient(
            privateKey: key, ciphersuite: suite, info: info, encapsulatedKey: Data(body.prefix(encBytes))
        ) else { return nil }
        return try? recipient.open(Data(body.dropFirst(encBytes)), authenticating: aad)
    }

    private static func privateKey(_ seed: Data) -> KEM.PrivateKey? {
        guard seed.count == seedBytes else { return nil }
        return try? KEM.PrivateKey(seedRepresentation: seed, publicKey: nil)
    }

    private static func parse(_ key: Data) -> KEM.PublicKey? {
        guard key.count == publicKeyBytes, isReduced(key.prefix(encapsulationKeyVectorBytes)),
              hasUsableX25519Share(key.suffix(x25519Bytes))
        else { return nil }
        return try? KEM.PublicKey(rawRepresentation: key)
    }

    /// False for a low-order share. Every clamped X25519 scalar is a multiple of 8, so any of them gives
    /// zero with such a share, and CryptoKit refuses that. Without this the key would pass here and
    /// only fail later, in `seal`.
    private static func hasUsableX25519Share(_ share: Data) -> Bool {
        guard let share = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: share) else { return false }
        return (try? Curve25519.KeyAgreement.PrivateKey().sharedSecretFromKeyAgreement(with: share)) != nil
    }

    /// FIPS 203's encapsulation key check: every packed 12-bit coefficient is below q. CryptoKit
    /// (iOS 27.3) accepts a key that fails it; the suite's other X-Wing implementation refuses one.
    private static func isReduced(_ vector: Data) -> Bool {
        let bytes = [UInt8](vector)
        return stride(from: 0, to: bytes.count, by: 3).allSatisfy { i in
            let low = Int(bytes[i]) | Int(bytes[i + 1] & 0x0f) << 8
            let high = Int(bytes[i + 1]) >> 4 | Int(bytes[i + 2]) << 4
            return low < 3329 && high < 3329
        }
    }

    /// `info` starts with the caller's non-empty label, before any 0x00: it keeps one
    /// caller's ciphertext from opening in another's context.
    private static func isLabelled(_ info: Data) -> Bool { info.first.map { $0 != 0 } ?? false }
}
