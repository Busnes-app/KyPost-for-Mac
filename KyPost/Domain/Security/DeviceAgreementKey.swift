//
//  DeviceAgreementKey.swift
//  KyPost
//
//  The device's one P-256 key: the published enrollment key and the vault's
//  at-rest key. A CryptoKit Secure Enclave key under `.userPresence`, kept in
//  the Keychain as its opaque `dataRepresentation` (only this device's enclave
//  can use it), as `PinPepper` keeps its own.
//

import CryptoKit
import CryptoTokenKit
import Foundation
import LocalAuthentication
import os
import Security

/// Opens HPKE envelopes (v4/v5) and the vault with the same key.
nonisolated protocol DeviceAgreementKey: HPKEDiffieHellmanPrivateKey
    where PublicKey == P256.KeyAgreement.PublicKey {}

nonisolated extension SecureEnclave.P256.KeyAgreement.PrivateKey: DeviceAgreementKey {}
nonisolated extension P256.KeyAgreement.PrivateKey: DeviceAgreementKey {}

/// Mints the device key and restores it from its stored blob. A seam because
/// neither the Simulator nor the test host has a Secure Enclave.
nonisolated protocol DeviceKeyMinting: Sendable {
    func make() throws -> Data
    /// With `context`, the key's operations use that `LAContext`, so an
    /// already-authenticated context does not prompt.
    func restore(_ blob: Data, context: LAContext?) throws -> any DeviceAgreementKey
}

/// The production key. The allowed authenticators include the device
/// passcode on purpose (see `EnrollmentVault`); the policy is the one the
/// Security-framework key of earlier builds carried.
nonisolated struct EnclaveKeyMinting: DeviceKeyMinting {
    func make() throws -> Data {
        guard SecureEnclave.isAvailable else { throw EnrollmentVaultError.unavailable }
        var accessError: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [.privateKeyUsage, .userPresence],
            &accessError
        ) else {
            _ = accessError?.takeRetainedValue()
            throw EnrollmentVaultError.unavailable
        }
        do {
            return try SecureEnclave.P256.KeyAgreement.PrivateKey(
                compactRepresentable: false,
                accessControl: access
            ).dataRepresentation
        } catch {
            Log.app.error("Enrollment key generation failed")
            throw EnrollmentVaultError.unavailable
        }
    }

    func restore(_ blob: Data, context: LAContext?) throws -> any DeviceAgreementKey {
        try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: blob, authenticationContext: context)
    }
}

#if DEBUG || targetEnvironment(simulator)
/// A software key, for the Simulator (which has no Secure Enclave) and tests.
/// No presence check and no hardware binding; never in a device release build.
nonisolated struct SoftwareKeyMinting: DeviceKeyMinting {
    func make() throws -> Data { P256.KeyAgreement.PrivateKey().rawRepresentation }

    func restore(_ blob: Data, context: LAContext?) throws -> any DeviceAgreementKey {
        try P256.KeyAgreement.PrivateKey(rawRepresentation: blob)
    }
}
#endif

/// The Secure Enclave is required on a device; only the Simulator gets the
/// software key.
nonisolated func defaultDeviceKeyMinting() -> any DeviceKeyMinting {
    #if targetEnvironment(simulator)
    if SecureEnclave.isAvailable { return EnclaveKeyMinting() }
    return SoftwareKeyMinting()
    #else
    return EnclaveKeyMinting()
    #endif
}

/// The device key's one Keychain item.
nonisolated final class DeviceKeyStore: @unchecked Sendable {
    static let item = "enrollment.deviceKey"

    private let keychain: any SecureItemStoring
    private let minting: any DeviceKeyMinting
    private let lock = NSLock()

    init(keychain: any SecureItemStoring, minting: any DeviceKeyMinting) {
        self.keychain = keychain
        self.minting = minting
    }

    func load(context: LAContext?) throws -> (any DeviceAgreementKey)? {
        lock.lock(); defer { lock.unlock() }
        return try loadLocked(context: context)
    }

    /// The key, minted first if there is none.
    func loadOrCreate() throws -> any DeviceAgreementKey {
        lock.lock(); defer { lock.unlock() }
        if let key = try loadLocked(context: nil) { return key }
        let blob = try minting.make()
        try keychain.setData(blob, forKey: Self.item)
        return try minting.restore(blob, context: nil)
    }

    func delete() throws {
        lock.lock(); defer { lock.unlock() }
        try keychain.remove(Self.item)
    }

    private func loadLocked(context: LAContext?) throws -> (any DeviceAgreementKey)? {
        guard let blob = try keychain.data(forKey: Self.item) else { return nil }
        do {
            return try minting.restore(blob, context: context)
        } catch {
            throw EnrollmentVaultError.unavailable
        }
    }
}

/// The vault at rest (record format 3): HPKE to the device key's own public
/// half, `enc || ciphertext`. Sealing mints the key if needed and never
/// prompts; opening is the Secure Enclave decapsulation under presence.
nonisolated struct HPKEKeySealing: VaultKeySealing {
    let keys: DeviceKeyStore

    static let info = Data("kypost-vault-record/v1".utf8)
    private static let encBytes = 65

    func seal(_ plaintext: Data) throws -> Data {
        let key = try keys.loadOrCreate()
        var sender = try HPKE.Sender(
            recipientKey: key.publicKey, ciphersuite: deviceEnvelopeHPKESuite, info: Self.info
        )
        let ciphertext = try sender.seal(plaintext)
        return sender.encapsulatedKey + ciphertext
    }

    func open(_ sealed: Data, context: LAContext) throws -> Data {
        guard sealed.count > Self.encBytes else { throw EnrollmentVaultError.unreadableRecord }
        guard let key = try keys.load(context: context) else { throw EnrollmentVaultError.notEnrolled }
        var recipient: HPKE.Recipient
        do {
            recipient = try HPKE.Recipient(
                privateKey: key,
                ciphersuite: deviceEnvelopeHPKESuite,
                info: Self.info,
                encapsulatedKey: Data(sealed.prefix(Self.encBytes))
            )
        } catch {
            throw deviceKeyError(error)
        }
        guard let plaintext = try? recipient.open(sealed.dropFirst(Self.encBytes)) else {
            throw EnrollmentVaultError.unreadableRecord
        }
        return plaintext
    }
}

/// Maps a failed CryptoKit Secure Enclave operation. Only cancellation reads
/// as cancelled, as in `vaultError(from:)`; CryptoKit reports the enclave
/// through CryptoTokenKit, so its cancel code counts too.
nonisolated func deviceKeyError(_ error: any Error) -> EnrollmentVaultError {
    if let vault = error as? EnrollmentVaultError { return vault }
    let nsError = error as NSError
    if nsError.domain == TKErrorDomain, nsError.code == TKError.Code.canceledByUser.rawValue {
        return .cancelled
    }
    return vaultError(domain: nsError.domain, code: nsError.code)
}

/// Wraps the X-Wing seed at rest. A seam because neither the Simulator nor the
/// test host is guaranteed a Secure Enclave.
nonisolated protocol SeedWrapKeyMinting: Sendable {
    /// A new wrap key's blob and its public half.
    func make() throws -> (blob: Data, publicKey: MLKEM768.PublicKey)
    func decapsulate(_ blob: Data, _ enc: Data, context: LAContext?) throws -> SymmetricKey
}

/// Secure Enclave ML-KEM-768 under `.userPresence`: the seed opens only in this
/// device's enclave, after presence. No Enclave, no seed: never a software key.
nonisolated struct EnclaveSeedWrapKeyMinting: SeedWrapKeyMinting {
    var isAvailable: @Sendable () -> Bool = { SecureEnclave.isAvailable }
    /// Tests drop `.userPresence`; nothing else may.
    var flags: SecAccessControlCreateFlags = [.privateKeyUsage, .userPresence]

    func make() throws -> (blob: Data, publicKey: MLKEM768.PublicKey) {
        guard isAvailable() else { throw EnrollmentVaultError.unavailable }
        var accessError: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, flags, &accessError
        ) else { throw vaultError(from: accessError?.takeRetainedValue()) }
        do {
            let key = try SecureEnclave.MLKEM768.PrivateKey(accessControl: access)
            return (key.dataRepresentation, key.publicKey)
        } catch {
            Log.app.error("X-Wing wrap key generation failed")
            throw EnrollmentVaultError.unavailable
        }
    }

    func decapsulate(_ blob: Data, _ enc: Data, context: LAContext?) throws -> SymmetricKey {
        do {
            return try SecureEnclave.MLKEM768.PrivateKey(dataRepresentation: blob, authenticationContext: context)
                .decapsulate(enc)
        } catch {
            throw deviceKeyError(error)
        }
    }
}

#if DEBUG || targetEnvironment(simulator)
/// A software wrap key, for the Simulator and tests; never in a device release.
nonisolated struct SoftwareSeedWrapKeyMinting: SeedWrapKeyMinting {
    func make() throws -> (blob: Data, publicKey: MLKEM768.PublicKey) {
        let key = try MLKEM768.PrivateKey.generate()
        return (key.seedRepresentation, key.publicKey)
    }

    func decapsulate(_ blob: Data, _ enc: Data, context: LAContext?) throws -> SymmetricKey {
        try MLKEM768.PrivateKey(seedRepresentation: blob, publicKey: nil).decapsulate(enc)
    }
}
#endif

/// The Secure Enclave is required on a device; only the Simulator may fall
/// back to the software wrap key.
nonisolated func defaultSeedWrapKeyMinting() -> any SeedWrapKeyMinting {
    #if targetEnvironment(simulator)
    if SecureEnclave.isAvailable { return EnclaveSeedWrapKeyMinting() }
    return SoftwareSeedWrapKeyMinting()
    #else
    return EnclaveSeedWrapKeyMinting()
    #endif
}

/// The seed item's value: `1 || u16 blob length || wrap key blob || ML-KEM-768
/// ciphertext || AES-256-GCM(seed)`, the AEAD key HKDF-SHA256 of the KEM
/// secret and every byte before the box its AAD. Plain KEM-DEM, no hybrid
/// combiner. The
/// wrap is post-quantum, so it adds the enclave to the Keychain's protection
/// without weakening it.
nonisolated enum XWingSeedWrap {
    static let info = Data("kypost-xwing-seed-wrap/v1".utf8)
    static let encBytes = 1088
    private static let boxBytes = 12 + 32 + 16

    static func seal(_ seed: Data, minting: any SeedWrapKeyMinting) throws -> Data {
        guard seed.count == 32 else { throw EnrollmentVaultError.unavailable }
        let (blob, publicKey) = try minting.make()
        guard blob.count <= Int(UInt16.max) else { throw EnrollmentVaultError.unavailable }
        let kem = try publicKey.encapsulate()
        let head = Data([1, UInt8(blob.count >> 8), UInt8(blob.count & 0xff)]) + blob + kem.encapsulated
        guard let box = try AES.GCM.seal(seed, using: key(kem.sharedSecret), authenticating: head).combined
        else { throw EnrollmentVaultError.unavailable }
        return head + box
    }

    /// Decapsulation is the enclave operation under `context`'s presence.
    static func open(_ stored: Data, minting: any SeedWrapKeyMinting, context: LAContext?) throws -> Data {
        let bytes = [UInt8](stored.prefix(3))
        guard bytes.count == 3, bytes[0] == 1 else { throw EnrollmentVaultError.unavailable }
        let blobBytes = Int(bytes[1]) << 8 | Int(bytes[2])
        guard stored.count == 3 + blobBytes + encBytes + boxBytes else { throw EnrollmentVaultError.unavailable }
        let start = stored.startIndex + 3
        let blob = Data(stored[start..<start + blobBytes])
        let enc = Data(stored[start + blobBytes..<start + blobBytes + encBytes])
        let secret = try minting.decapsulate(blob, enc, context: context)
        do {
            let box = try AES.GCM.SealedBox(combined: stored.suffix(boxBytes))
            return try AES.GCM.open(box, using: key(secret), authenticating: stored.dropLast(boxBytes))
        } catch {
            throw EnrollmentVaultError.unavailable
        }
    }

    private static func key(_ secret: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, info: info, outputByteCount: 32)
    }
}

/// X-Wing is a software KEM on this bridge. Its seed is wrapped by a Secure
/// Enclave ML-KEM-768 key (`XWingSeedWrap`) and kept in a ThisDeviceOnly,
/// passcode-set, user-presence Keychain item. It is NEVER stored in the
/// ordinary background-readable KeychainStorage. The public half is a separate
/// item so displaying SAS or sealing does not raise a prompt.
nonisolated protocol XWingKeyStoring: Sendable {
    /// The public half, with the key made first if there is none. Never
    /// prompts: throws `publicKeyMissing` when only the seed is left.
    func publicKey() throws -> Data
    /// Puts back a public half recovered from the seed.
    func restorePublicKey(_ publicKey: Data) throws
    /// False only when the Keychain says nothing of the key is here. Never
    /// prompts.
    var mayExist: Bool { get }
    func withSeed<T>(context: LAContext, _ body: (Data) throws -> T) throws -> T
    func delete() throws
}

nonisolated final class XWingKeyStore: XWingKeyStoring, @unchecked Sendable {
    private let service: String
    private let wrapping: any SeedWrapKeyMinting
    private let seedFlags: SecAccessControlCreateFlags
    /// Never prompt under it: `delete` waits for it.
    private let lock = NSLock()
    private var deletions = 0

    /// `seedFlags` is for headless tests only; production keeps `.userPresence`.
    init(service: String, wrapping: any SeedWrapKeyMinting = defaultSeedWrapKeyMinting(),
         seedFlags: SecAccessControlCreateFlags = .userPresence) {
        self.service = service + ".xwing.v1"
        self.wrapping = wrapping
        self.seedFlags = seedFlags
    }

    private func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
         kSecAttrAccount: account, kSecUseDataProtectionKeychain: true]
    }

    func publicKey() throws -> Data {
        lock.lock(); defer { lock.unlock() }
        var q = query("public")
        q[kSecReturnData] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecSuccess {
            guard let data = item as? Data, XWingCrypto.isValidPublicKey(data) else {
                throw EnrollmentVaultError.unavailable
            }
            // A surviving public half is never authority to replace a lost seed.
            var seedQuery = query("seed")
            seedQuery[kSecUseAuthenticationUI] = kSecUseAuthenticationUIFail
            let seedStatus = SecItemCopyMatching(seedQuery as CFDictionary, nil)
            guard seedStatus == errSecSuccess || seedStatus == errSecInteractionNotAllowed else {
                throw EnrollmentVaultError.keychain(seedStatus)
            }
            return data
        }
        guard status == errSecItemNotFound else { throw EnrollmentVaultError.keychain(status) }
        var seed = try XWingCrypto.generateSeed()
        defer { seed.resetBytes(in: 0..<seed.count) }
        let pub = try XWingCrypto.publicKey(seed: seed)
        var accessError: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, seedFlags, &accessError
        ) else { throw vaultError(from: accessError?.takeRetainedValue()) }
        var seedQuery = query("seed")
        seedQuery[kSecAttrAccessControl] = access
        seedQuery[kSecValueData] = try XWingSeedWrap.seal(seed, minting: wrapping)
        let added = SecItemAdd(seedQuery as CFDictionary, nil)
        // A crash between writes leaves the seed intact. The caller recovers
        // it under presence; replacing it would make a sealed vault unreadable.
        if added == errSecDuplicateItem { throw EnrollmentVaultError.publicKeyMissing }
        guard added == errSecSuccess else { throw EnrollmentVaultError.keychain(added) }
        try storePublic(pub)
        return pub
    }

    func restorePublicKey(_ publicKey: Data) throws {
        lock.lock(); defer { lock.unlock() }
        // Someone else restored it from the same seed meanwhile.
        do { try storePublic(publicKey) } catch EnrollmentVaultError.keychain(errSecDuplicateItem) {}
    }

    var mayExist: Bool {
        ["seed", "public"].contains { account in
            var q = query(account)
            q[kSecUseAuthenticationUI] = kSecUseAuthenticationUIFail
            return SecItemCopyMatching(q as CFDictionary, nil) != errSecItemNotFound
        }
    }

    private func storePublic(_ data: Data) throws {
        var q = query("public")
        q[kSecValueData] = data
        q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw EnrollmentVaultError.keychain(status) }
    }

    func withSeed<T>(context: LAContext, _ body: (Data) throws -> T) throws -> T {
        var q = query("seed")
        q[kSecReturnData] = true
        q[kSecUseAuthenticationContext] = context
        q[kSecUseOperationPrompt] = EnrollmentVault.presenceReason
        let deletionsAtRead = lock.withLock { deletions }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecUserCanceled { throw EnrollmentVaultError.cancelled }
        guard status == errSecSuccess else { throw EnrollmentVaultError.keychain(status) }
        guard var stored = item as? Data else { throw EnrollmentVaultError.unavailable }
        defer { stored.resetBytes(in: 0..<stored.count) }
        // A bare seed from before the wrap: wrap it in place, under the same
        // presence. A failed rewrite leaves it for the next open.
        if stored.count == 32 {
            if let wrapped = try? XWingSeedWrap.seal(stored, minting: wrapping) {
                rewriteSeed(wrapped, context: context, since: deletionsAtRead)
            }
            return try body(stored)
        }
        var seed = try XWingSeedWrap.open(stored, minting: wrapping, context: context)
        defer { seed.resetBytes(in: 0..<seed.count) }
        return try body(seed)
    }

    /// Not after a `delete`: the seed there now, if any, is another one.
    private func rewriteSeed(_ wrapped: Data, context: LAContext, since count: Int) {
        lock.lock(); defer { lock.unlock() }
        guard deletions == count else { return }
        var match = query("seed")
        match[kSecUseAuthenticationContext] = context
        // `context` just read the seed, so nothing asks again; if it would,
        // the rewrite fails and waits for the next open.
        match[kSecUseAuthenticationUI] = kSecUseAuthenticationUIFail
        let updated = SecItemUpdate(match as CFDictionary, [kSecValueData: wrapped] as CFDictionary)
        if updated != errSecSuccess { Log.app.error("X-Wing seed wrap migration failed") }
    }

    func delete() throws {
        lock.lock(); defer { lock.unlock() }
        deletions += 1
        for account in ["seed", "public"] {
            let status = SecItemDelete(query(account) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw EnrollmentVaultError.keychain(status)
            }
        }
    }
}

/// New records use X-Wing; old P-256 records are opened for migration.
nonisolated struct XWingKeySealing: VaultKeySealing {
    let keys: any XWingKeyStoring
    let legacy: HPKEKeySealing
    static let marker = Data("KPXW1".utf8)
    static let info = Data("kypost-vault-record/v2".utf8)

    func seal(_ plaintext: Data) throws -> Data {
        try Self.marker + XWingCrypto.seal(publicKey: keys.publicKey(), info: Self.info, plaintext: plaintext)
    }

    func open(_ sealed: Data, context: LAContext) throws -> Data {
        guard sealed.starts(with: Self.marker) else { return try legacy.open(sealed, context: context) }
        return try keys.withSeed(context: context) { seed in
            guard let value = XWingCrypto.open(seed: seed, info: Self.info, sealed: Data(sealed.dropFirst(Self.marker.count))) else {
                throw EnrollmentVaultError.unreadableRecord
            }
            return value
        }
    }
}
