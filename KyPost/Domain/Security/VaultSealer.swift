//
//  VaultSealer.swift
//  KyPost
//
//  Opens a sealed envelope with the device key and stores the result.
//  Counterpart of kypost-android's pgp/VaultOpenerAndroid.kt.
//

import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// The `EnrollmentSealer` the ceremony actually runs against.
///
/// Kept apart from `EnrollmentVault` so the ceremony depends on a protocol
/// rather than on the Keychain and LocalAuthentication: that is what lets the
/// whole exit table be a unit test.
struct VaultSealer: EnrollmentSealer {
    private let vault: EnrollmentVault
    private let deviceId: String
    private let inspector: any PgpKeyInspecting
    private let session: EnrollmentSession
    /// Whether the pairing this enrollment began under is still the stored one.
    private let pairingIsCurrent: @Sendable () -> Bool
    /// `EnrollmentVault.erasureCount` when this enrollment began.
    private let erasuresAtStart: Int

    init(
        vault: EnrollmentVault,
        deviceId: String,
        inspector: any PgpKeyInspecting,
        session: EnrollmentSession = .shared,
        pairingIsCurrent: @escaping @Sendable () -> Bool
    ) {
        self.vault = vault
        self.deviceId = deviceId
        self.inspector = inspector
        self.session = session
        self.pairingIsCurrent = pairingIsCurrent
        erasuresAtStart = vault.erasureCount
    }

    func deviceRawPublicKey() throws -> Data {
        try vault.restoringPublicKey { restore in
            try whileStillPaired {
                try refuseOverSignIn()
                try restore()
                try vault.ensureDeviceKey()
                return try vault.rawPublicKey()
            }
        }
    }

    func isCurrent() -> Bool {
        (try? whileStillPaired {}) != nil
    }

    /// A delivery never replaces the keys of a sign-in: they include the app
    /// key, which no delivery carries.
    private func refuseOverSignIn() throws {
        if (try? vault.storedHeader())?.kind == .signInKeys { throw EnrollmentSealerError.keysFromSignIn }
    }

    /// Everything an enrollment writes goes through here. It and
    /// `EnrollmentVault.destroy` take turns, so `write` never prompts
    /// (`EnrollmentVault.restoringPublicKey`). It writes nothing once the
    /// account it began under was left: a teardown ran, or another pairing is
    /// stored. The count covers a replacement, whose old pairing stays
    /// readable until the teardown is over.
    private func whileStillPaired<T>(_ write: () throws -> T) throws -> T {
        let written = try vault.withoutErasure(since: erasuresAtStart) { () throws -> T? in
            guard pairingIsCurrent() else { return nil }
            return try write()
        }
        guard let written = written ?? nil else { throw EnrollmentSealerError.pairingEnded }
        return written
    }

    /// Unseals and stores, or throws.
    ///
    /// The HPKE decapsulation is where user presence is demanded: the
    /// private key is created with `.userPresence`, so the Secure Enclave
    /// operation raises the system prompt. A cancelled prompt is surfaced as
    /// `EnrollmentVaultError.cancelled` and is **not** an error — the user
    /// dismissed something they raised.
    func openAndStore(
        envelopeJSON: String,
        identityFingerprint: String,
        delivery: DeliveryMetadata?
    ) async throws -> EnrollmentReport {
        // HPKE (v4/v5) only, opened only as the version the server recorded
        // delivering. A v2/v3 delivery, or a server too old to record one, is
        // refused before the envelope is parsed.
        guard let delivery, envelopeIsHPKE(delivery.version) else {
            throw EnrollmentSealerError.unsupportedEnvelopeVersion
        }
        if delivery.version == 6 {
            guard delivery.materialGeneration != nil,
                  normalisedFingerprint(delivery.fingerprint) == normalisedFingerprint(identityFingerprint) else {
                throw EnrollmentSealerError.envelopeMalformed
            }
        }
        guard let fields = parseDeviceEnvelope(envelopeJSON), fields.version == delivery.version else {
            throw EnrollmentSealerError.envelopeMalformed
        }
        // A v5 ring is validated against the delivery the server recorded.
        // Without the full record there is nothing to validate it against,
        // so it is not opened at all.
        if (fields.version == 5 || (fields.version == 6 && (delivery.materialGeneration ?? 0) > 0)),
           !keyringDeliveryIsUsable(delivery, version: fields.version, identityFingerprint: identityFingerprint) {
            throw EnrollmentSealerError.envelopeMalformed
        }
        // The info comes from this device's id and the checked fingerprint —
        // never from the envelope — under the domain the envelope declared.
        let info: Data
        do {
            info = try deviceEnvelopeAAD(
                version: fields.version,
                deviceId: deviceId,
                pgpFingerprint: identityFingerprint
            )
        } catch {
            throw EnrollmentSealerError.envelopeMalformed
        }

        // Asked first as well: no prompt for an account that is gone.
        try whileStillPaired {}
        let epoch = session.epoch
        // Under the shared presence context: the prompt this raises also
        // covers reading the previous record in `importOpened`, and the
        // reader's next open until the app locks.
        let lease = vault.presence.lease(reason: EnrollmentVault.presenceReason)
        let opened: Data?
        do {
            opened = try vault.openEnvelope(fields, info: info, context: lease.context)
        } catch {
            if lease.wasHeld { vault.presence.discard(lease) }
            if deviceKeyError(error) == .cancelled {
                throw EnrollmentVaultError.cancelled
            }
            // A key-agreement failure that is *not* a cancellation says nothing
            // about the envelope, so it must not be reported as one. Reporting
            // it as "hostile or stale" would tell the user their key was
            // substituted because their Secure Enclave was busy.
            throw EnrollmentVaultError.unavailable
        }
        // The app locked during the key agreement: stop before anything is
        // stored or held.
        guard vault.presence.keep(lease) else { throw EnrollmentVaultError.cancelled }
        // Hostile or stale, never a retry: the info binds the sealing to this
        // device and this identity.
        guard var plaintext = opened else { throw EnrollmentSealerError.envelopeRejected }
        defer { plaintext.resetBytes(in: 0..<plaintext.count) }

        return try importOpened(
            version: fields.version,
            plaintext: plaintext,
            identityFingerprint: identityFingerprint,
            delivery: delivery,
            epoch: epoch
        )
    }

    /// Authenticated plaintext → durable record → held session, in that
    /// order. Every exit before the store leaves the previous record and
    /// session exactly as they were; nothing is held or acknowledged for a
    /// record that is not on disk. `epoch` is `EnrollmentSession.epoch` from
    /// before the envelope was opened: a lock since then stores nothing.
    func importOpened(
        version: Int,
        plaintext: Data,
        identityFingerprint: String,
        delivery: DeliveryMetadata?,
        epoch: UInt64
    ) throws -> EnrollmentReport {
        // Read without trusting a held session: teardown removes the record
        // without clearing the session, so only the disk says what is sealed.
        // A record that will not read is never sealed over. Opening it is a
        // presence-checked step, covered by the key exchange's prompt.
        let previous = try vault.openRecord()
        switch decideVaultImport(
            version: version,
            plaintext: plaintext,
            identityFingerprint: identityFingerprint,
            delivery: delivery,
            previous: previous,
            inspector: inspector
        ) {
        case .store(var record, let install, let report):
            defer { record.material.resetBytes(in: 0..<record.material.count) }
            try vault.restoringPublicKey { restore in
                try whileStillPaired {
                    guard session.epoch == epoch else { throw EnrollmentVaultError.cancelled }
                    try refuseOverSignIn()
                    try restore()
                    try vault.store(record)
                    session.install(install, ifEpoch: epoch)
                }
            }
            return report
        case .replay(let install, let report):
            try whileStillPaired {
                guard session.install(install, ifEpoch: epoch) else { throw EnrollmentVaultError.cancelled }
            }
            return report
        case .invalidRing, .refusedIncomparable:
            throw EnrollmentSealerError.keyringRejected
        case .mergeFailed:
            throw EnrollmentSealerError.mergeFailed
        }
    }
}
