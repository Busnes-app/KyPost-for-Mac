//
//  AccountTeardown.swift
//  KyPost
//
//  What leaving an account erases from this device. One list, run by an
//  unpair (SettingsViewModel.unpair) and by a registration that pairs another
//  account over this one (DeviceRegistrationService.onAccountReplaced), so the
//  two can never drift apart.
//

import Foundation
import os

@MainActor
struct AccountTeardown {
    /// Set when this session runs in memory over a store file it kept
    /// (`AppDatabase.erasePreservedStore`): the account's mail and contacts
    /// on disk were never in the stores the steps below clear. Required, nil
    /// where no store was kept (`SingletonGraph.erasePreservedStoreStep`), so
    /// no call site can drop it without saying so.
    let erasePreservedStore: (() -> Bool)?
    var enrollmentVault: EnrollmentVault?
    var pushRepository: PushRepository?
    var recipientPinStore: RecipientPinStore?
    var mailSignatureStore: MailSignatureStore?
    var mailRepository: MailRepository?
    var pgpSendService: PgpSendService?
    /// Account state held outside the stores — the inbox's held list
    /// actions, rows on screen and in-flight refreshes
    /// (`InboxViewModel.forgetAccount`).
    var forgetInbox: (() -> Void)?
    /// The signature and the keys verified by QR exist nowhere else. They stay only where the same person is
    /// about to come back (`OwedErase.signIn`).
    var keepsWhatOnlyThisPhoneHas = false
    /// Where an older build's relay session cached responses. Tests pass a
    /// private cache: see "Tests never seed `URLCache.shared`" in AGENTS.md.
    var legacyHTTPCache: URLCache = .shared

    /// Runs every step; a failing step is logged and the rest still run.
    /// Returns false when any step failed, so the caller cannot report the
    /// account as gone while some of its data is still here.
    @discardableResult
    func run() async -> Bool {
        var complete = true
        // First, before any suspension: a list action still in its undo
        // window belongs to the account being left, and its timer could
        // otherwise commit it — with the credentials it was bound to —
        // while a later step awaits. Dropped, not sent.
        forgetInbox?()
        // Also before any suspension. A failed delete still leaves the erase
        // marked, so no later launch opens the file: the step cannot leave
        // the data reachable, and does not fail the teardown.
        if let erasePreservedStore, !erasePreservedStore() {
            Log.storage.error("A kept store could not be erased yet; it is erased before it next opens")
        }
        // The envelope is the account's private key sealed to *this* device;
        // left behind, it outlives the pairing that authorised putting it
        // here. The in-memory copy goes with it — destroying the sealed blob
        // while an unsealed one sits in this process would be theatre.
        // One that will not go fails the teardown: no other account is paired
        // while this one's key is still here.
        if let left = enrollmentVault?.destroyReportingFailures(), !left.isEmpty {
            Log.storage.error("Could not erase the encryption key on leaving the account: \(left.joined(separator: ", "), privacy: .public)")
            complete = false
        }
        // No device row is left to correct, and a pending marker must not
        // speak for whatever device is paired next.
        enrollmentVault?.forgetPendingReports()
        EnrollmentSession.shared.clear()
        // Bootstrap's custody and addresses: the next account's replies must
        // not leave out this one's aliases. Before any suspension, so a
        // bootstrap answering mid-teardown is dropped.
        pgpSendService?.forgetAccount()
        // Notification history is the account's sender and subject lines,
        // and the pull cursor is a position in the account's queue.
        do {
            try await pushRepository?.clearForUnpair()
        } catch {
            Log.push.error("Could not clear notification history on leaving the account: \(error)")
            complete = false
        }
        if !keepsWhatOnlyThisPhoneHas {
            // Keys verified by QR belong to this account's address book.
            recipientPinStore?.clear()
            // The signature belongs to the account being left, not the next.
            mailSignatureStore?.clear()
        }
        // The account's mail — every cached row and body, in or out of the
        // window, and the cursors. Mail older than the window is never pruned
        // by a refresh, so left here it would be listed under the next
        // account.
        do {
            try await mailRepository?.forgetAccount()
        } catch {
            Log.mail.error("Could not clear cached mail on leaving the account: \(error)")
            complete = false
        }
        // Relay responses an older build's `.default` session cached on disk,
        // and any cookies it kept. The relay session no longer writes either.
        PinnedSessionDelegate.purgeLegacySharedHTTPState(cache: legacyHTTPCache)
        // Again, now the cache is empty: rows the inbox repainted from it
        // while a step above awaited are the account just left.
        forgetInbox?()
        return complete
    }
}
