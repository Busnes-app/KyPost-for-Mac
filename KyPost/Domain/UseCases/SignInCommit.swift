//
//  SignInCommit.swift
//  KyPost
//
//  Saving a Krotri Account sign-in, so that a stop at any point leaves either the
//  old state or a clean phone, and never a device the server is not told about.
//
//  | The app dies                | The next launch                                      |
//  |-----------------------------|------------------------------------------------------|
//  | after the exchange          | removes the new phone; an old sign-in is untouched   |
//  | while saving                | leaves the account (`AccountExit`), removes both     |
//  | after saving                | removes the old phone                                |
//
//  Nothing here is a second journal: the new phone's removal record is the first
//  row, the erase marker the second, the old phone's removal record the third.
//

import Foundation
import os

@MainActor
struct SignInCommit {
    enum Keys: Sendable {
        /// Opened and checked for this account. The proof names the new phone, so a kept key is stored again too.
        case new(SignInKeys, ring: PgpKeyring, proof: String)
        /// Encrypted mail stays locked. A key still here failed the checks, and goes.
        case none
    }

    enum Failure: Error, Equatable {
        /// The phone holds another account, or this one paired by QR.
        case anotherAccount
        /// The attempt ended, or the app locked, before saving began. Nothing changed.
        case stopped
        /// Nothing changed.
        case couldNotStart
        /// Saving failed halfway. The account was taken off this phone.
        case couldNotSave
    }

    let wipeState: WipeStateStore
    let phoneRemoval: PhoneRemoval
    let securePairingStore: SecurePairingStore
    let enrollmentVault: EnrollmentVault
    let gated: any GatedCredentialStoring
    let signature: MailSignatureStore
    let recipientPins: RecipientPinStore
    let isGateOn: () -> Bool
    let exit: () -> AccountExit
    /// `SingletonGraph.holdsUnownedData`.
    let holdsUnownedData: () async throws -> Bool

    /// Whether a sign-in may replace what is here. An erase still owed, a key without a pairing and an unreadable
    /// Keychain all say no.
    func accepts(_ account: SignInAccount?) -> Bool {
        guard !wipeState.inProgress, let stored = try? securePairingStore.storedSignIn() else { return false }
        switch stored {
        case .none: return !enrollmentVault.mayHoldKey
        case .byLink: return false
        case .signIn(let here): return account == nil || here == account
        }
    }

    /// Before an attempt: an account's data that nobody is named for goes first, under a marker. False when it may
    /// still be here, and then nobody signs in.
    func eraseUnowned() async -> Bool {
        do {
            guard try await holdsUnownedData() else { return true }
        } catch {
            Log.app.error("Could not check for an earlier account's data: \(error)")
            return false
        }
        return await exit().run(.signIn, resuming: true, endsAttempts: false).result == .complete
    }

    /// Right after the exchange, before any other wait: from here a crash removes the new phone. The secret is
    /// behind the same lock a pairing's would be.
    func began(_ phone: CreatedPhone, origin: String) throws {
        phoneRemoval.hold(phone.deviceId)
        let gateOn = isGateOn()
        if gateOn { try gated.store(phone.deviceSecret, phone: phone.deviceId) }
        try phoneRemoval.record(removalRecord(phone, secret: gateOn ? nil : phone.deviceSecret, origin: origin))
    }

    /// The attempt failed or was stopped: remove the new phone now if the server answers, later if not.
    func gaveUp(_ phone: CreatedPhone, origin: String) async {
        phoneRemoval.remember(removalRecord(phone, secret: phone.deviceSecret, origin: origin))
        phoneRemoval.release(phone.deviceId)
        await phoneRemoval.run()
    }

    private func removalRecord(_ phone: CreatedPhone, secret: String?, origin: String) -> PhoneRemovalRecord {
        PhoneRemovalRecord(
            deviceId: phone.deviceId, deviceSecret: secret, origin: origin,
            endsAt: phone.endsAt ?? Date(timeIntervalSinceNow: PhoneRemovalRecord.longestLife)
        )
    }

    /// No wait from the first check to the last write, and a wipe, an unpair and the lock run on the main actor
    /// too, so none can land in between. `mayGoOn` is the attempt's epoch and the app lock.
    func save(_ pairing: Pairing, keys: Keys, mayGoOn: () -> Bool) async throws(Failure) {
        guard let signIn = pairing.signIn, accepts(signIn.account) else { throw .anotherAccount }
        guard mayGoOn() else { throw .stopped }
        if try begin(pairing, keys: keys) {
            phoneRemoval.release(signIn.deviceId)
            return
        }
        // The new phone's record is dropped only once its pairing is stored, and then the exit writes it again.
        _ = await exit().run(.signIn, resuming: true)
        phoneRemoval.release(signIn.deviceId)
        await phoneRemoval.run()
        throw .couldNotSave
    }

    /// False when saving stopped halfway.
    private func begin(_ pairing: Pairing, keys: Keys) throws(Failure) -> Bool {
        do {
            // The marker before the record: a record for the phone still paired is a full wipe without one.
            let old = try securePairingStore.removalRecord()
            // Kept from a sign-in that stopped halfway, and not this person's.
            if let kept = signature.keptFor, kept != MailAccount(pairing) {
                recipientPins.clear()
                signature.clear()
            }
            signature.keptFor = MailAccount(pairing)
            wipeState.begin(hostileLocationEnabled: false, owed: .signIn)
            guard wipeState.owed == .signIn else { throw Failure.couldNotStart }
            if let old { try phoneRemoval.record(old) }
        } catch {
            Log.app.error("Could not begin saving a sign-in: \(error)")
            wipeState.clear()
            // A marker that would not go erases the account at the next launch. Do it now and say so.
            guard !wipeState.inProgress else { return false }
            throw .couldNotStart
        }
        do {
            try securePairingStore.savePairing(pairing)
            // An unlocked copy of the key before.
            EnrollmentSession.shared.clear()
            switch keys {
            case .new(let secrets, let ring, let proof):
                try enrollmentVault.store(secrets.record(ring: ring), signInProof: proof)
                // Also when the app dies right after: the server knows nothing yet of this phone's key.
                guard enrollmentVault.markReportPending() else { throw Failure.couldNotSave }
            case .none:
                // What is still to be said was about the old phone.
                guard enrollmentVault.destroyReportingFailures().isEmpty, enrollmentVault.forgetPendingReports().isEmpty
                else { throw Failure.couldNotSave }
            }
            // While it names the paired phone, the next launch would erase this sign-in.
            try phoneRemoval.forget(pairing.signIn?.deviceId ?? "")
        } catch {
            Log.app.error("Could not save a sign-in: \(error)")
            return false
        }
        wipeState.clear()
        return !wipeState.inProgress
    }
}
