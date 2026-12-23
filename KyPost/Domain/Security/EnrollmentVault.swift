//
//  EnrollmentVault.swift
//  KyPost
//
//  The durable half of device enrollment: a Secure Enclave P-256 key that
//  requires user presence, and the account's private key sealed under it.
//  Swift port of kypost-android's pgp/EnrollmentVault.kt.
//
//  **Nothing here stores key material in the clear.** The record's material
//  is sealed to the device key (HPKE, AES-256-GCM) before it reaches the
//  Keychain, and only a Secure Enclave private-key operation under the key's
//  `.userPresence` access control opens it. Reading the Keychain item alone
//  yields ciphertext.
//

import CryptoKit
import Foundation
import LocalAuthentication
import os

/// The Keychain operations the vault needs, so a test can inject a store that
/// fails on write and prove the previous record survives.
nonisolated protocol SecureItemStoring: Sendable {
    func setData(_ data: Data, forKey key: String) throws
    func data(forKey key: String) throws -> Data?
    func remove(_ key: String) throws
}

extension KeychainStorage: SecureItemStoring {}

/// What a sealed record's plaintext is. Carried in the record itself, so
/// nothing ever inspects plaintext to decide how to read it.
nonisolated enum VaultRecordKind: UInt8, Equatable, Sendable {
    /// One armored key, or a current-first collection of current and retired keys.
    case legacyArmor = 1
    /// The original `kypost-pgp-keyring-v1` bytes, validated before sealing.
    case keyring = 2
    /// `SignInKeys`: a keyring opened at Krotri Account sign-in, and the app key
    /// that opened it. The server never delivered it, so it is confirmed with a proof.
    case signInKeys = 3

    /// The clear header names the generation of the keyring inside.
    var carriesKeyring: Bool { self != .legacyArmor }
}

/// The keyring acknowledgement values, stored beside the material because the
/// launch-time report needs them without the key. Public data: the server
/// lists both on the owner's device page.
nonisolated struct KeyringAcknowledgement: Equatable, Sendable {
    var materialGeneration: UInt64
    var fingerprint: String
    /// The delivered version (3, 5 or 6); the server matches it exactly.
    var envelopeVersion: Int
}

/// What a record says about itself without its key material. Stored in the
/// clear beside the sealed material, because the launch-time report and the
/// enrollment marker need it without a presence prompt.
nonisolated struct VaultRecordHeader: Equatable, Sendable {
    var kind: VaultRecordKind
    var identityFingerprint: String
    /// The keyring's generation; nil for legacy armor.
    var materialGeneration: UInt64?
    /// The keyring delivery's envelope version; nil for legacy armor, or a
    /// record written before it was kept (only v3 existed then).
    var envelopeVersion: Int?

    var acknowledgement: KeyringAcknowledgement? {
        guard kind.carriesKeyring, let materialGeneration else { return nil }
        return KeyringAcknowledgement(
            materialGeneration: materialGeneration,
            fingerprint: identityFingerprint,
            envelopeVersion: envelopeVersion ?? envelopeVersionKeyring
        )
    }
}

/// One record, written as **one** Keychain item.
///
/// One item is what makes replacement atomic: `SecItemUpdate` on a single
/// item either lands or leaves the old bytes, so a failed write can never
/// leave new material beside an old fingerprint, or a keyring under a legacy
/// kind. The earlier layout stored the key and its fingerprint as two items
/// written one after the other.
///
/// `encoded()` is the plaintext form (format 1). It is what gets sealed to
/// the device key, header included, so the clear header on disk cannot be
/// swapped onto other material. On disk the plaintext form exists only from
/// builds before the seal, and the first presence-checked open re-seals it
/// (`EnrollmentVault.openRecord`).
nonisolated struct VaultRecord: Equatable, Sendable, CustomStringConvertible {
    var kind: VaultRecordKind
    var material: Data
    var identityFingerprint: String
    /// The keyring's generation; nil for legacy armor.
    var materialGeneration: UInt64?
    /// See `VaultRecordHeader.envelopeVersion`. Kept in the clear header only.
    var envelopeVersion: Int?

    var description: String { "VaultRecord(\(kind), redacted)" }

    var header: VaultRecordHeader {
        VaultRecordHeader(
            kind: kind,
            identityFingerprint: identityFingerprint,
            materialGeneration: materialGeneration,
            envelopeVersion: envelopeVersion
        )
    }

    var acknowledgement: KeyringAcknowledgement? { header.acknowledgement }

    static let magic = Data("KPVR".utf8)
    /// Material in the clear. Read for migration only; never written to disk.
    static let plainFormat: UInt8 = 1
    /// Sealed to the Security-framework key of earlier builds
    /// (`LegacyVaultKey`). Read for migration only.
    static let legacySealedFormat: UInt8 = 2
    /// Sealed to the device key (`VaultKeySealing`), with the envelope version.
    static let sealedFormat: UInt8 = 3

    /// `magic || format || kind || uint64BE(generation) || uint16BE(len fp) || fp
    /// || [uint16BE(envelopeVersion), format 3 only; 0 = none] || tail`
    static func encode(_ header: VaultRecordHeader, format: UInt8, tail: Data) -> Data {
        var data = magic
        data.append(format)
        data.append(header.kind.rawValue)
        let generation = header.materialGeneration ?? 0
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: generation >> UInt64(shift)))
        }
        let fingerprint = Data(header.identityFingerprint.utf8)
        data.append(bigEndianUInt16(fingerprint.count))
        data.append(fingerprint)
        if format == sealedFormat { data.append(bigEndianUInt16(header.envelopeVersion ?? 0)) }
        data.append(tail)
        return data
    }

    /// The plaintext form. The caller zeroes it.
    func encoded() -> Data {
        Self.encode(header, format: Self.plainFormat, tail: material)
    }

    /// Splits either format into its header and its tail — the material, or
    /// the sealed blob.
    static func parse(_ data: Data) -> (format: UInt8, header: VaultRecordHeader, tail: Data)? {
        let bytes = [UInt8](data)
        let headerLength = magic.count + 2 + 8 + 2
        guard bytes.count > headerLength,
              Data(bytes[0..<magic.count]) == magic,
              [plainFormat, legacySealedFormat, sealedFormat].contains(bytes[magic.count]),
              let kind = VaultRecordKind(rawValue: bytes[magic.count + 1])
        else { return nil }
        let format = bytes[magic.count]
        var index = magic.count + 2
        let generation = bytes[index..<(index + 8)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        index += 8
        let length = Int(bytes[index]) << 8 | Int(bytes[index + 1])
        index += 2
        let versionLength = format == sealedFormat ? 2 : 0
        guard index + length + versionLength < bytes.count,
              let fingerprint = String(bytes: bytes[index..<(index + length)], encoding: .utf8)
        else { return nil }
        index += length
        var envelopeVersion: Int?
        if versionLength > 0 {
            let value = Int(bytes[index]) << 8 | Int(bytes[index + 1])
            envelopeVersion = value == 0 ? nil : value
            index += versionLength
        }
        if kind.carriesKeyring, generation == 0 { return nil }
        // Written with format 3 only, and always with this version.
        if kind == .signInKeys, format != plainFormat, envelopeVersion != envelopeVersionXWing { return nil }
        let header = VaultRecordHeader(
            kind: kind,
            identityFingerprint: fingerprint,
            materialGeneration: kind.carriesKeyring ? generation : nil,
            envelopeVersion: envelopeVersion
        )
        return (format, header, Data(bytes[index...]))
    }

    /// The plaintext form only.
    static func decode(_ data: Data) -> VaultRecord? {
        guard let parsed = parse(data), parsed.format == plainFormat else { return nil }
        return VaultRecord(
            kind: parsed.header.kind,
            material: parsed.tail,
            identityFingerprint: parsed.header.identityFingerprint,
            materialGeneration: parsed.header.materialGeneration
        )
    }
}

nonisolated enum EnrollmentVaultError: Error, Equatable {
    /// No passcode, Touch ID or Face ID is set. The envelope's protection *is*
    /// the lock screen, so a device without one cannot hold a meaningful one.
    /// The honest outcome, not a degradation.
    case noDeviceCredential
    /// The Secure Enclave refused, or this device has none.
    case unavailable
    case keychain(OSStatus)
    case notEnrolled
    /// The user dismissed the authentication prompt. Not an error — the caller
    /// goes back to offering the action.
    case cancelled
    /// A record exists and does not decode, or its sealed header does not
    /// match the clear one. Never overwritten blind.
    case unreadableRecord
    /// The X-Wing seed is here and its public item is not. Only the seed gives
    /// it back, and reading that prompts (`EnrollmentVault.restoringPublicKey`).
    case publicKeyMissing
}

/// The device-key boundary: what seals a record at rest and what opens it.
///
/// Sealing uses the device key's **public** half and never prompts. Opening
/// is a Secure Enclave private-key operation under the key's `.userPresence`
/// access control, so it *is* the presence check — there is no other path to
/// the material. A protocol so the vault's migration and prompt policy are
/// unit tests; `HPKEKeySealing` is the only production conformer.
nonisolated protocol VaultKeySealing: Sendable {
    func seal(_ plaintext: Data) throws -> Data
    /// Prompts unless `context` already authenticated. Throws
    /// `EnrollmentVaultError.cancelled` when the user dismissed the prompt.
    func open(_ sealed: Data, context: LAContext) throws -> Data
}

/// The Security-framework Secure Enclave key earlier builds sealed the vault
/// to (format 2: ECIES X9.63-SHA256 AES-GCM). Only opened, to migrate.
nonisolated protocol LegacyVaultKey: Sendable {
    func open(_ sealed: Data, context: LAContext) throws -> Data
    /// False only when the Keychain says there is no key. Never prompts.
    var mayExist: Bool { get }
    /// Succeeds when there is no key.
    func delete() throws
}

nonisolated struct LegacySecKeySealing: LegacyVaultKey {
    let keyTag: Data

    static let algorithm = SecKeyAlgorithm.eciesEncryptionCofactorVariableIVX963SHA256AESGCM

    func open(_ sealed: Data, context: LAContext) throws -> Data {
        guard let key = try loadDeviceKey(tag: keyTag, context: context) else {
            throw EnrollmentVaultError.notEnrolled
        }
        var error: Unmanaged<CFError>?
        guard let plaintext = SecKeyCreateDecryptedData(
            key, Self.algorithm, sealed as CFData, &error
        ) as Data? else {
            throw vaultError(from: error?.takeRetainedValue())
        }
        return plaintext
    }

    var mayExist: Bool {
        do { return try loadDeviceKey(tag: keyTag, context: nil) != nil } catch { return true }
    }

    func delete() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keyTag,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw EnrollmentVaultError.keychain(status)
        }
    }
}

/// The device key by tag. With `context`, operations on the returned key use
/// that `LAContext`, so an already-authenticated context does not prompt.
nonisolated func loadDeviceKey(tag: Data, context: LAContext?) throws -> SecKey? {
    var query: [String: Any] = [
        kSecClass as String: kSecClassKey,
        kSecAttrApplicationTag as String: tag,
        kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
        kSecReturnRef as String: true,
    ]
    if let context { query[kSecUseAuthenticationContext as String] = context }
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    switch status {
    case errSecSuccess:
        guard let key = item else { return nil }
        // swiftlint:disable:next force_cast
        return (key as! SecKey)
    case errSecItemNotFound:
        return nil
    default:
        throw EnrollmentVaultError.keychain(status)
    }
}

/// Maps a failed device-key operation. **Only cancellation reads as
/// cancelled** — the user's, the system's, or this app's own invalidation of
/// the context when the lock engaged mid-prompt. `errSecAuthFailed` is an
/// authentication that was attempted and rejected, a different event with a
/// different remedy.
nonisolated func vaultError(from error: CFError?) -> EnrollmentVaultError {
    guard let error else { return .unavailable }
    return vaultError(domain: CFErrorGetDomain(error) as String, code: CFErrorGetCode(error))
}

nonisolated func vaultError(domain: String, code: Int) -> EnrollmentVaultError {
    if domain == LAErrorDomain {
        let cancelled: Set<Int> = [
            LAError.userCancel.rawValue, LAError.systemCancel.rawValue, LAError.appCancel.rawValue,
        ]
        return cancelled.contains(code) ? .cancelled : .unavailable
    }
    if code == Int(errSecUserCanceled) { return .cancelled }
    if domain == NSOSStatusErrorDomain { return .keychain(OSStatus(code)) }
    return .unavailable
}

/// Holds the device keypair and the sealed record.
///
/// **The allowed authenticators include the device passcode on purpose**, so
/// the key survives a biometric enrollment change. Biometry-only would
/// invalidate it whenever a face or fingerprint is added, costing every
/// ordinary user a full re-enrollment ceremony — and enrolling a biometric
/// already requires the passcode, so the attacker it would exclude already
/// holds what this key accepts. It also stops the enrollment marker flapping
/// false for benign reasons: a marker that cries wolf is one users learn to
/// dismiss.
///
/// The strict posture is not a switch here. It is Hostile Location Protection,
/// under which there is no envelope at all.
nonisolated final class EnrollmentVault: @unchecked Sendable {
    private let keychain: any SecureItemStoring
    private let deviceKeys: DeviceKeyStore
    private let xwingKeys: (any XWingKeyStoring)?
    private let sealing: any VaultKeySealing
    private let legacyKey: any LegacyVaultKey
    /// The authenticated context reused across opens until the app locks.
    let presence: PresenceContext
    /// Everything that creates or stores key material holds it, and so does
    /// `destroy`, which can run on the main thread: never prompt under it.
    /// Recursive: `withoutErasure` holds it around `store`.
    private let lock = NSRecursiveLock()
    private var erasures = 0

    /// The legacy Security-framework key's tag. Separate from the pairing
    /// store's service so a device unpair does not silently take the
    /// enrollment with it, and vice versa.
    static let defaultKeyTag = "org.kysecurity.mail.enrollment.deviceKey"

    /// The prompt's reason line, wherever the vault raises it.
    static var presenceReason: String { String(localized: "Unlock your encryption key") }

    init(
        keychain: any SecureItemStoring,
        keyTag: String = EnrollmentVault.defaultKeyTag,
        sealing: (any VaultKeySealing)? = nil,
        legacyKey: (any LegacyVaultKey)? = nil,
        keyMinting: any DeviceKeyMinting = defaultDeviceKeyMinting(),
        xwingKeys: (any XWingKeyStoring)? = nil,
        presence: PresenceContext = .shared
    ) {
        self.keychain = keychain
        let deviceKeys = DeviceKeyStore(keychain: keychain, minting: keyMinting)
        self.deviceKeys = deviceKeys
        self.xwingKeys = xwingKeys
        let legacySealing = HPKEKeySealing(keys: deviceKeys)
        if let sealing { self.sealing = sealing }
        else if let xwingKeys { self.sealing = XWingKeySealing(keys: xwingKeys, legacy: legacySealing) }
        else { self.sealing = legacySealing }
        self.legacyKey = legacyKey ?? LegacySecKeySealing(keyTag: Data(keyTag.utf8))
        self.presence = presence
    }

    private enum Key {
        /// The current layout: one `VaultRecord`.
        static let record = "enrollment.vaultRecord"
        /// The earlier two-item layout, still read so an existing enrollment
        /// survives the upgrade; retired once a record replaces it.
        static let envelope = "enrollment.sealedEnvelope"
        static let fingerprint = "enrollment.identityFingerprint"
        /// Left by a deliberate teardown while still paired; the one signal
        /// that lets the launch-time report tell the server "not enrolled".
        static let teardownReport = "enrollment.teardownReportPending"
        /// A direct acknowledgement that failed transiently:
        /// `"<attempts>:<revision>"`.
        static let reportPending = "enrollment.reportPendingAttempts"
        /// The proof that goes with a `signInKeys` record, so its report can be
        /// sent again without a key or a prompt. A signature, not a secret.
        static let signInProof = "enrollment.signInProof"
        /// Set before `destroy` deletes anything, removed once everything is
        /// gone. Left behind, it says a key may still be here.
        static let eraseUnfinished = "enrollment.eraseUnfinished"
    }

    // MARK: - Device key

    /// True when a device credential exists at all. Checked before generating,
    /// because a key created without one carries no protection worth the name.
    var hasDeviceCredential: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    /// Creates the device key, or keeps the existing one.
    ///
    /// The key cannot be inspected for its access control once minted, so an
    /// existing one is adopted as is; the Security-framework key of earlier
    /// builds is never adopted, only migrated off (`openRecord`).
    func ensureDeviceKey() throws {
        if let xwingKeys {
            guard hasDeviceCredential else { throw EnrollmentVaultError.noDeviceCredential }
            _ = try xwingKeys.publicKey()
            return
        }
        if try deviceKeys.load(context: nil) != nil { return }
        guard hasDeviceCredential else { throw EnrollmentVaultError.noDeviceCredential }
        _ = try deviceKeys.loadOrCreate()
    }

    /// The device key. With `context`, its operations use that `LAContext`.
    func deviceKey(context: LAContext? = nil) throws -> any DeviceAgreementKey {
        guard let key = try deviceKeys.load(context: context) else {
            throw EnrollmentVaultError.notEnrolled
        }
        return key
    }

    /// The raw 65-byte SEC1 point: the published enrollment key and the code.
    func rawPublicKey() throws -> Data {
        if let xwingKeys { return try xwingKeys.publicKey() }
        return try deviceKey().publicKey.x963Representation
    }

    func openEnvelope(_ fields: DeviceEnvelopeFields, info: Data, context: LAContext) throws -> Data? {
        if fields.version == envelopeVersionXWing {
            guard let xwingKeys else { return nil }
            return try xwingKeys.withSeed(context: context) { seed in
                XWingCrypto.open(seed: seed, info: info, sealed: Data([1]) + fields.epk + fields.ct)
            }
        }
        return try openDeviceEnvelope(with: deviceKey(context: context), fields: fields, info: info)
    }

    // MARK: - Record

    /// True when this device holds a record it could open.
    var isEnrolled: Bool {
        ((try? keychain.data(forKey: Key.record)) ?? nil) != nil
            || ((try? keychain.data(forKey: Key.envelope)) ?? nil) != nil
    }

    /// True unless the Keychain shows that no record is left: a read that
    /// fails counts as one.
    var mayHoldRecord: Bool { mayHold(Key.record, Key.envelope) }

    /// "Is the last account's key still here?" — a record, a `destroy` that
    /// did not finish, in this run or an earlier one, or a device key without
    /// a record. Only an enrollment creates a device key, so a device that
    /// never had an account answers no. `isEnrolled` would answer an
    /// unreadable Keychain with "nothing here".
    var mayHoldKey: Bool {
        mayHoldRecord || mayHold(Key.eraseUnfinished, DeviceKeyStore.item)
            || xwingKeys?.mayExist == true || legacyKey.mayExist
    }

    private func mayHold(_ keys: String...) -> Bool {
        keys.contains { key in
            do { return try keychain.data(forKey: key) != nil } catch { return true }
        }
    }

    /// How many times `destroy` ran. Read when an enrollment starts, passed
    /// to `withoutErasure(since:)` when it writes.
    var erasureCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return erasures
    }

    /// Runs `body` only if nothing was destroyed since `count` was read, and
    /// keeps `destroy` waiting until it returns. Never prompt inside `body`.
    func withoutErasure<T>(since count: Int, _ body: () throws -> T) throws -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard erasures == count else { return nil }
        return try body()
    }

    /// Runs `body`, which stores another account's pairing, only if no key is
    /// left here, and returns whether it did. An enrollment for the account
    /// being left either stored before this, and its key is seen, or comes
    /// after it, finds the new pairing and writes nothing. Never prompt inside
    /// `body`.
    func whileNoKeyRemains(_ body: () throws -> Void) rethrows -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !mayHoldKey else { return false }
        try body()
        return true
    }

    /// Runs `write`, which takes turns with `destroy` and needs the X-Wing
    /// public key. When that is missing, recovers it from the seed — which
    /// prompts, so with nothing locked — and runs `write` again. `write` calls
    /// `restore` after its own checks, so what changed during the prompt
    /// counts before anything is stored.
    func restoringPublicKey<T>(_ write: (_ restore: () throws -> Void) throws -> T) throws -> T {
        do {
            return try write {}
        } catch EnrollmentVaultError.publicKeyMissing {
            guard let xwingKeys else { throw EnrollmentVaultError.unavailable }
            let publicKey = try openUnderPresence(Data()) { _, context in
                try xwingKeys.withSeed(context: context) { try XWingCrypto.publicKey(seed: $0) }
            }
            return try write { try xwingKeys.restorePublicKey(publicKey) }
        }
    }

    /// Seals the record to the device key and replaces the stored one,
    /// durably and atomically, or throws and leaves the previous one exactly
    /// as it was. Never prompts: sealing uses the public half.
    ///
    /// A successful store is a new delivery: a pending teardown no longer
    /// describes the device, so this is the one event that supersedes the
    /// teardown marker (key regeneration and `destroy` leave it alone).
    ///
    /// `signInProof` goes with a `signInKeys` record and is written first: a
    /// record on disk is never without it. One left by a failed store is only
    /// refused by the server.
    func store(_ record: VaultRecord, signInProof: String? = nil) throws {
        var encoded = record.encoded()
        defer { encoded.resetBytes(in: 0..<encoded.count) }
        lock.lock()
        defer { lock.unlock() }
        let sealed = try sealing.seal(encoded)
        if let signInProof { try keychain.setData(Data(signInProof.utf8), forKey: Key.signInProof) }
        try keychain.setData(
            VaultRecord.encode(record.header, format: VaultRecord.sealedFormat, tail: sealed),
            forKey: Key.record
        )
        // The new record wins on every read, so a failed removal of the old
        // layout costs nothing but a stale item that the next open and
        // `destroy` both remove again.
        try? keychain.remove(Key.envelope)
        try? keychain.remove(Key.fingerprint)
        try? keychain.remove(Key.teardownReport)
        if signInProof == nil { try? keychain.remove(Key.signInProof) }
    }

    /// The proof stored with a `signInKeys` record.
    var signInProof: String? {
        ((try? keychain.data(forKey: Key.signInProof)) ?? nil).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Legacy armor under the identity it was sealed to.
    func store(privateKey: Data, identityFingerprint: String) throws {
        try store(VaultRecord(
            kind: .legacyArmor,
            material: privateKey,
            identityFingerprint: identityFingerprint
        ))
    }

    /// What is stored, as read: sealed, or plaintext from an earlier build.
    private enum StoredItem {
        case sealed(VaultRecordHeader, blob: Data, raw: Data)
        /// Format 2, still under the legacy key.
        case legacySealed(VaultRecordHeader, blob: Data, raw: Data)
        /// `raw` is nil for the two-item layout.
        case plain(VaultRecord, raw: Data?)
    }

    private func storedItem() throws -> StoredItem? {
        if let data = try keychain.data(forKey: Key.record) {
            guard let parsed = VaultRecord.parse(data) else {
                throw EnrollmentVaultError.unreadableRecord
            }
            if parsed.format == VaultRecord.sealedFormat {
                return .sealed(parsed.header, blob: parsed.tail, raw: data)
            }
            if parsed.format == VaultRecord.legacySealedFormat {
                return .legacySealed(parsed.header, blob: parsed.tail, raw: data)
            }
            return .plain(VaultRecord(
                kind: parsed.header.kind,
                material: parsed.tail,
                identityFingerprint: parsed.header.identityFingerprint,
                materialGeneration: parsed.header.materialGeneration
            ), raw: data)
        }
        guard let legacy = try keychain.data(forKey: Key.envelope) else { return nil }
        let fingerprint = try keychain.data(forKey: Key.fingerprint)
            .map { String(decoding: $0, as: UTF8.self) } ?? ""
        return .plain(
            VaultRecord(kind: .legacyArmor, material: legacy, identityFingerprint: fingerprint),
            raw: nil
        )
    }

    /// The stored record's header, or nil when there is none. Never prompts.
    /// **Throws** when the Keychain will not answer or the record does not
    /// decode, so a caller never acts on a record it could not classify.
    func storedHeader() throws -> VaultRecordHeader? {
        switch try storedItem() {
        case nil: nil
        case .sealed(let header, _, _), .legacySealed(let header, _, _): header
        case .plain(let record, _): record.header
        }
    }

    /// Opens the stored record — **the presence-checked step**. Prompts once
    /// per app unlock (`PresenceContext`); nil when there is none.
    ///
    /// Earlier layouts are migrated here, each step safe to repeat:
    /// - plaintext (format 1, or the two-item layout): sealed, the seal opened
    ///   under presence, then written over the plaintext in the same item.
    /// - format 2, under the legacy key: opened with it, then re-sealed the
    ///   same way. The legacy key is deleted only once the new item is on
    ///   disk; until then the old item and key stay valid and the next open
    ///   resumes. A failed re-seal still returns the record.
    /// - with no format 2 item left, a surviving legacy key is deleted.
    ///
    /// Throws `cancelled` when the prompt was dismissed or the app locked,
    /// and `unreadableRecord` for a record that does not decode or whose
    /// sealed header disagrees with the clear one.
    func openRecord() throws -> VaultRecord? {
        // Before the record is read: an erase after it stops the migration.
        let erasuresAtRead = erasureCount
        switch try storedItem() {
        case nil:
            retireLegacyKey()
            return nil

        case .sealed(let header, let blob, let raw):
            let record = try openSealed(header, blob, with: sealing.open)
            if xwingKeys != nil, !blob.starts(with: XWingKeySealing.marker) {
                // Keep the old record readable if migration fails; a future
                // presence-checked open retries the atomic replacement.
                do { _ = try reseal(record, replacing: raw, since: erasuresAtRead) }
                catch EnrollmentVaultError.cancelled { throw EnrollmentVaultError.cancelled }
                catch { Log.app.error("Vault X-Wing migration deferred") }
            }
            retireTwoItemLayout()
            retireLegacyKey()
            return record

        case .legacySealed(let header, let blob, let raw):
            let record = try openSealed(header, blob, with: legacyKey.open)
            do {
                if let written = try reseal(record, replacing: raw, since: erasuresAtRead),
                   try keychain.data(forKey: Key.record) == written {
                    try legacyKey.delete()
                }
            } catch EnrollmentVaultError.cancelled {
                throw EnrollmentVaultError.cancelled
            } catch {
                Log.app.error("Vault re-seal to the device key failed; the legacy seal stays")
            }
            return record

        case .plain(let record, let raw):
            _ = try reseal(record, replacing: raw, since: erasuresAtRead)
            retireLegacyKey()
            return record
        }
    }

    private func openSealed(
        _ header: VaultRecordHeader,
        _ blob: Data,
        with open: (Data, LAContext) throws -> Data
    ) throws -> VaultRecord {
        var inner = try openUnderPresence(blob, with: open)
        defer { inner.resetBytes(in: 0..<inner.count) }
        // The envelope version lives in the clear header only.
        guard var record = VaultRecord.decode(inner) else { throw EnrollmentVaultError.unreadableRecord }
        record.envelopeVersion = header.envelopeVersion
        guard record.header == header else { throw EnrollmentVaultError.unreadableRecord }
        return record
    }

    /// Seals `record` to the device key, proves the seal opens under
    /// presence, and writes it over `raw`. Returns the bytes written, or nil
    /// when a newer record replaced `raw` meanwhile, or the vault was
    /// destroyed after `count` was read, and nothing was written. Sealing
    /// creates the device key if there is none, so it stops there too.
    private func reseal(_ record: VaultRecord, replacing raw: Data?, since count: Int) throws -> Data? {
        var encoded = record.encoded()
        defer { encoded.resetBytes(in: 0..<encoded.count) }
        let resealed = try restoringPublicKey { restore in
            try withoutErasure(since: count) {
                try restore()
                return try sealing.seal(encoded)
            }
        }
        guard let sealed = resealed else { return nil }
        var check = try openUnderPresence(sealed, with: sealing.open)
        defer { check.resetBytes(in: 0..<check.count) }
        guard check == encoded else { throw EnrollmentVaultError.unavailable }
        let item = VaultRecord.encode(record.header, format: VaultRecord.sealedFormat, tail: sealed)
        return try replaceStored(raw: raw, with: item) ? item : nil
    }

    /// Writes the re-seal only while the item it was made from is still what
    /// is stored: a ceremony that stored a newer record during the prompt
    /// wins, and nothing is sealed over it.
    private func replaceStored(raw: Data?, with sealedRecord: Data) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let current = try keychain.data(forKey: Key.record) {
            guard current == raw else { return false }
        } else {
            // The two-item layout must still be there too: without it the
            // vault was destroyed meanwhile, and writing would undo that.
            guard raw == nil, try keychain.data(forKey: Key.envelope) != nil else { return false }
        }
        try keychain.setData(sealedRecord, forKey: Key.record)
        retireTwoItemLayoutLocked()
        return true
    }

    /// Only called once no format 2 item is stored, so nothing needs the key.
    private func retireLegacyKey() {
        try? legacyKey.delete()
    }

    private func retireTwoItemLayout() {
        lock.lock()
        defer { lock.unlock() }
        retireTwoItemLayoutLocked()
    }

    /// The plaintext two-item layout must not outlive the sealed record.
    private func retireTwoItemLayoutLocked() {
        guard ((try? keychain.data(forKey: Key.envelope)) ?? nil) != nil
            || ((try? keychain.data(forKey: Key.fingerprint)) ?? nil) != nil
        else { return }
        try? keychain.remove(Key.envelope)
        try? keychain.remove(Key.fingerprint)
    }

    /// One device-key open under the shared presence context. A held context
    /// that stopped working is dropped and the open asked once more, fresh; a
    /// dismissed prompt is never retried. An open that finishes after the app
    /// locked is **cancelled** and its plaintext dropped: the lock wins.
    private func openUnderPresence(_ blob: Data, with open: (Data, LAContext) throws -> Data) throws -> Data {
        let lease = presence.lease(reason: Self.presenceReason)
        do {
            return try finish(lease, open(blob, lease.context))
        } catch EnrollmentVaultError.cancelled {
            throw EnrollmentVaultError.cancelled
        } catch where lease.wasHeld {
            presence.discard(lease)
            let fresh = presence.lease(reason: Self.presenceReason)
            return try finish(fresh, open(blob, fresh.context))
        }
    }

    private func finish(_ lease: PresenceContext.Lease, _ plaintext: Data) throws -> Data {
        guard presence.keep(lease) else { throw EnrollmentVaultError.cancelled }
        return plaintext
    }

    var identityFingerprint: String? {
        ((try? storedHeader()) ?? nil)?.identityFingerprint
    }

    /// What a keyring record acknowledges, or nil for legacy armor or none.
    func keyringAcknowledgement() -> KeyringAcknowledgement? {
        ((try? storedHeader()) ?? nil)?.acknowledgement
    }

    // MARK: - Report markers

    /// Set after a deliberate teardown while the device is still paired. Each
    /// mark is a fresh revision, like `markReportPending`'s: a report that was
    /// on its way when it was written says nothing about it.
    @discardableResult
    func markTeardownReport() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return (try? keychain.setData(Data(UUID().uuidString.utf8), forKey: Key.teardownReport)) != nil
    }

    /// The revision of the removal the server has yet to hear about, or nil.
    var teardownReport: String? {
        lock.lock()
        defer { lock.unlock() }
        return readTeardownReport()
    }

    var teardownReportPending: Bool { teardownReport != nil }

    /// Clears the marker only while it is still the revision `expected` names.
    @discardableResult
    func clearTeardownReport(ifRevision expected: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard readTeardownReport() == expected else { return false }
        return clearTeardownReport()
    }

    private func readTeardownReport() -> String? {
        ((try? keychain.data(forKey: Key.teardownReport)) ?? nil).map { String(decoding: $0, as: UTF8.self) }
    }

    @discardableResult
    func clearTeardownReport() -> Bool {
        (try? keychain.remove(Key.teardownReport)) != nil
    }

    /// Records that the ceremony's own acknowledgement did not land, so the
    /// next launch or foreground restates it. `attempts` counts tries so far.
    ///
    /// Each new delivery mints a fresh `revision`, so a reporter whose request
    /// was in flight when it was written can tell the marker is not the one it
    /// sent for, and leaves it alone.
    @discardableResult
    func markReportPending(attempts: Int = 0, revision: String = UUID().uuidString) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return writeReportPending(PendingEnrollmentReport(attempts: attempts, revision: revision))
    }

    /// The pending acknowledgement, or nil when none is pending. A marker from
    /// before revisions existed reads with an empty revision.
    var pendingReport: PendingEnrollmentReport? {
        lock.lock()
        defer { lock.unlock() }
        return readReportPending()
    }

    /// Attempts made so far, or nil when no report is pending.
    var pendingReportAttempts: Int? { pendingReport?.attempts }

    /// Replaces (or with nil, clears) the pending marker only if it is still
    /// the revision `expected` names. Returns false when a newer marker, or
    /// none, is there — the caller's request is then out of date.
    @discardableResult
    func replacePendingReport(ifRevision expected: String, with next: PendingEnrollmentReport?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard readReportPending()?.revision == expected else { return false }
        guard let next else { return (try? keychain.remove(Key.reportPending)) != nil }
        return writeReportPending(next)
    }

    @discardableResult
    func clearReportPending() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return (try? keychain.remove(Key.reportPending)) != nil
    }

    private func readReportPending() -> PendingEnrollmentReport? {
        guard let data = (try? keychain.data(forKey: Key.reportPending)) ?? nil else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        let parts = text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let attempts = Int(parts[0]) ?? 0
        let revision = parts.count > 1 ? String(parts[1]) : ""
        return PendingEnrollmentReport(attempts: attempts, revision: revision)
    }

    private func writeReportPending(_ pending: PendingEnrollmentReport) -> Bool {
        let value = "\(pending.attempts):\(pending.revision)"
        return (try? keychain.setData(Data(value.utf8), forKey: Key.reportPending)) != nil
    }

    /// Both markers. For dropping the pairing: with no device row left there
    /// is nothing to correct, and a marker must not speak for the next
    /// pairing's device.
    @discardableResult
    func forgetPendingReports() -> [String] {
        var failures: [String] = []
        if !clearTeardownReport() { failures.append("deleteTeardownMarker") }
        if !clearReportPending() { failures.append("deleteReportMarker") }
        return failures
    }

    /// Destroys everything. Called when Hostile Location Protection is turned
    /// on, on unpair, by a security wipe, and by the failed-unlock reset — a
    /// kept record after any of those is the account's private key sitting on
    /// a device that is supposed to hold nothing.
    func destroy() {
        _ = destroyReportingFailures()
    }

    /// The same destruction, naming what it could not remove.
    ///
    /// `SecurityWipe` needs the names: a key surviving a wipe nobody chose is
    /// exactly what an incomplete result exists to report, and `destroy`'s
    /// discarded errors cannot say so. The record is re-read afterwards
    /// rather than trusted to the delete's status — the claim being made is
    /// "the private key is gone", so it is worth checking.
    func destroyReportingFailures() -> [String] {
        // The held context authenticates a key that is about to be gone.
        presence.invalidate()
        lock.lock()
        defer { lock.unlock() }
        erasures += 1
        var failures: [String] = []
        // Before the first deletion, so a crash or a failure from here on is
        // still known after an unpair and a relaunch (`mayHoldKey`).
        // ponytail: if this write *and* a deletion fail, only this run's
        // failures say so; a second store for the marker would close it.
        let marked = (try? keychain.setData(Data([1]), forKey: Key.eraseUnfinished)) != nil
        do { try keychain.remove(Key.record) } catch { failures.append("deleteRecord") }
        do { try keychain.remove(Key.envelope) } catch { failures.append("deleteEnvelope") }
        do { try keychain.remove(Key.fingerprint) } catch { failures.append("deleteFingerprint") }
        // A pending acknowledgement describes the record just removed. The
        // teardown marker is deliberately left alone: the caller sets it
        // after this, and only `store` or dropping the pairing clears it.
        try? keychain.remove(Key.reportPending)
        try? keychain.remove(Key.signInProof)
        // Both keys: the device key and the legacy one a migration left.
        do { try deviceKeys.delete() } catch { failures.append("deleteDeviceKey") }
        do { try xwingKeys?.delete() } catch { failures.append("deleteXWingKey") }
        do { try legacyKey.delete() } catch { failures.append("deleteLegacyDeviceKey") }
        if mayHoldRecord { failures.append("envelopeSurvived") }
        guard failures.isEmpty else { return marked ? failures : failures + ["markUnfinished"] }
        do { try keychain.remove(Key.eraseUnfinished) } catch { failures.append("clearUnfinishedMark") }
        return failures
    }
}
