//
//  AccountExit.swift
//  KyPost
//
//  Leaving an account: Settings → Unpair, and the same erase finished at the next
//  launch when the app died or a step failed. `AccountTeardown` is one step of it.
//  A full wipe is `AppEnvironment.performSecurityWipe`.
//
//  The marker goes down first, then the record that lets the server forget this
//  phone, and only then is anything deleted. Mail goes before the pairing: without
//  the marker, a record that matches the pairing is all that says an erase is owed.
//

import Foundation
import os

@MainActor
struct AccountExit {
    enum Step {
        static let account = "account"
        static let pairing = "pairing"
        static let contacts = "contacts"
    }

    let securityWipe: SecurityWipe
    let phoneRemoval: PhoneRemoval
    let securePairingStore: SecurePairingStore
    let desktopSessionStore: DesktopSessionStore
    let teardown: AccountTeardown
    let contactSyncRepository: ContactSyncRepository?
    /// The best-effort removal of a phone paired by QR or link. Not repeated when an exit is resumed.
    let deregister: () async -> Void

    /// `contactsNote` says which of the contacts could not be removed; that alone does not leave the exit owed,
    /// because only the person can allow it. `.signIn` keeps what only this phone has; without a note of whose it
    /// is, that goes too.
    /// `endsAttempts` is false only for the sign-in that runs this itself, before it has anything to lose.
    func run(_ owed: OwedErase, resuming: Bool = false, endsAttempts: Bool = true) async -> (result: WipeResult, contactsNote: String?) {
        // Before anything waits: a sign-in or pairing in flight must not pair this phone again.
        if endsAttempts { AppEnvironment.postSessionReset() }
        // Kept contacts must stay known as this account's, so another account is asked before they are uploaded.
        contactSyncRepository?.recordAccountIfUnknown()
        var note: String?
        let steps = steps(owed, resuming: resuming) { note = $0 }
        let result = await securityWipe.run(steps: steps, owed: owed)
        return (result, note)
    }

    func run(removingContacts: Bool, resuming: Bool = false) async -> (result: WipeResult, contactsNote: String?) {
        await run(removingContacts ? .unpairAndContacts : .unpair, resuming: resuming)
    }

    /// In order, after the marker. Every one is safe to repeat.
    func steps(_ owed: OwedErase, resuming: Bool, noteContacts: @escaping (String) -> Void) -> [WipeStep] {
        var teardown = teardown
        teardown.keepsWhatOnlyThisPhoneHas = owed == .signIn && teardown.mailSignatureStore?.keptFor != nil
        var steps = [
            WipeStep("phoneRemoval") {
                // Before any wait: readable until its step below, but no request of the account uses it any more.
                securePairingStore.retireCurrentPairing()
                if let record = Self.removalRecord(securePairingStore) {
                    phoneRemoval.remember(record)
                } else if !resuming {
                    await deregister()
                }
            },
            WipeStep(Step.account) { [teardown] in
                guard await teardown.run() else { throw WipeStepFailure("some of the account's data is still here") }
            },
            WipeStep(Step.pairing) {
                // A desktop session token an older build stored goes with it, whether or not the pairing does.
                defer { try? desktopSessionStore.clear() }
                try securePairingStore.clear()
                try desktopSessionStore.clear()
            },
        ]
        if owed == .unpairAndContacts, let contactSyncRepository {
            steps.append(WipeStep(Step.contacts) {
                do {
                    try await contactSyncRepository.removeContactsFromThisDevice()
                } catch let incomplete as ContactRemovalIncomplete {
                    noteContacts(incomplete.message)
                } catch {
                    noteContacts("Contacts could not be removed: \(error.localizedDescription)")
                    throw error
                }
            })
        }
        return steps
    }

    /// An unreadable Keychain is logged, never a reason to keep what the person asked to erase.
    static func removalRecord(_ store: SecurePairingStore) -> PhoneRemovalRecord? {
        do {
            return try store.removalRecord()
        } catch {
            Log.app.error("Could not read which phone the server must forget: \(error)")
            return nil
        }
    }
}
