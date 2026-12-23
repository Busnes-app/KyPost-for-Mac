//
//  PgpSendService.swift
//  KyPost
//
//  What compose needs to know before offering encryption
//  (Client_Encrypted_Send.md "Required behavior" 1 and 3):
//    - the account's key custody, fetched once per session from
//      GET /api/pgp/bootstrap. The mode is chosen at key creation and has no
//      downgrade path, so it cannot change behind a session's back.
//    - the recipient key preflight, POST /api/pgp/recipients/check.
//
//  Both degrade quietly. A bootstrap failure leaves custody unknown and
//  compose offers no PGP toggles; a preflight failure warns about nothing. The
//  relay's 409 is the real gate either way.
//

import Foundation
import Observation
import os

@Observable
@MainActor
final class PgpSendService {
    private let client: PgpSendClient
    private let securePairingStore: SecurePairingStore

    /// Nil until a successful load: unknown, not "no identity". Compose shows
    /// no toggle while it is nil — better no toggle than one that lies.
    private(set) var custody: PgpKeyCustody?

    /// Bootstrap's raw answers, kept so the compose state can be re-derived.
    private(set) var hasIdentity: Bool?
    private(set) var protection: String?

    /// Bootstrap's `sendingAddresses[0]`, or empty when the account has no
    /// mail address configured — in which case no delivery `From` can be built.
    private(set) var accountAddress = ""

    /// All of bootstrap's `sendingAddresses`: the account address and its
    /// send-as aliases. Empty until a successful load.
    private(set) var accountAddresses: [String] = []

    /// Bumped by `forgetAccount`: a bootstrap that answers after it is the
    /// account just left, and is dropped.
    private var accountGeneration = 0

    init(client: PgpSendClient, securePairingStore: SecurePairingStore) {
        self.client = client
        self.securePairingStore = securePairingStore
    }

    /// Which controls compose may offer.
    ///
    /// **Derived on every call, never cached.** Custody is fixed when the key
    /// is created, so the bootstrap response is worth caching — but enrollment
    /// can change while the app is running, and a state computed once at
    /// launch would keep offering an on-device send after the key was wiped,
    /// or keep hiding it after the user enrolled.
    func composeState(deviceEnrolled: Bool) -> PgpComposeState {
        pgpComposeState(
            hasIdentity: hasIdentity,
            protection: protection,
            deviceEnrolled: deviceEnrolled,
            accountAddress: accountAddress
        )
    }

    /// Installs a bootstrap answer without a network call, and marks the
    /// session loaded so `loadIfNeeded` leaves it alone. Only the DEBUG
    /// screenshot build uses this (SingletonGraph, DemoContent.isEnabled) —
    /// nothing in a shipping build may decide custody locally.
    func preload(hasIdentity: Bool, protection: String, accountAddress: String) {
        self.hasIdentity = hasIdentity
        self.protection = protection
        self.accountAddress = accountAddress
        accountAddresses = [accountAddress]
        custody = pgpKeyCustody(hasIdentity: hasIdentity, protection: protection)
    }

    /// Loads key custody once per session. Cheap to call from every compose
    /// window's `.task`.
    func loadIfNeeded() async {
        // Before the pairing is read, so a load cannot pair the old
        // account's credentials with the new generation.
        let generation = accountGeneration
        guard custody == nil, let credentials = pairingCredentials else { return }
        do {
            let response = try await client.fetchBootstrap(
                serverUrl: credentials.serverUrl,
                auth: credentials.auth
            )
            guard generation == accountGeneration else { return }
            hasIdentity = response.hasIdentity
            protection = response.protection
            accountAddress = response.sendingAddresses.first ?? ""
            accountAddresses = response.sendingAddresses
            custody = pgpKeyCustody(
                hasIdentity: response.hasIdentity,
                protection: response.protection
            )
        } catch {
            // .error, not .debug: this failure silently disables every PGP
            // toggle with no visible sign to the user, so it must be the kind
            // of thing a customer sysdiagnose actually captures.
            //
            // The *shape* is public, the description is not. `.decoding`
            // interpolates the failing key path and `.conflict` carries the
            // relay's response body — recipient addresses among them — and
            // `.public` wrote all of it into the unified log, which persists
            // and travels in every sysdiagnose.
            Log.mail.error(
                "PGP bootstrap failed: \(String(describing: type(of: error)), privacy: .public) \(error.localizedDescription, privacy: .private)"
            )
        }
    }

    /// Drops the cached bootstrap (an `AccountTeardown` step): custody and the
    /// aliases replies leave out belong to the account being left. A load in
    /// flight is voided, and the next one fetches for whichever account is
    /// paired then.
    func forgetAccount() {
        // Before the generation moves, as `MailRepository.forgetAccount` does:
        // a load under the new generation must not read the old pairing.
        securePairingStore.retireCurrentPairing()
        accountGeneration += 1
        custody = nil
        hasIdentity = nil
        protection = nil
        accountAddress = ""
        accountAddresses = []
    }

    /// Every address of ours that a reply leaves out: the pairing's sub, plus
    /// the account address and aliases once bootstrap has loaded. Before then
    /// it is the sub alone, which is all Reply All ever excluded.
    var ownAddresses: [String] {
        let sub = (try? securePairingStore.loadActivePairing())?.sub
        return (sub.map { [$0] } ?? []) + accountAddresses
    }

    /// The account's addresses, fetched fresh rather than from this
    /// session's cache: an RSVP names one of them as the attendee, and a cache
    /// filled before an unpair and re-pair would answer as the old account.
    /// Nil when unpaired or the fetch failed.
    func fetchAccountAddresses() async -> [String]? {
        guard let credentials = pairingCredentials else { return nil }
        guard let response = try? await client.fetchBootstrap(
            serverUrl: credentials.serverUrl,
            auth: credentials.auth
        ) else { return nil }
        return response.sendingAddresses
    }

    /// Addresses among `addresses` with no usable key **in the user's
    /// contacts**.
    ///
    /// A lower bound, never a promise: the send path also runs WKD and
    /// keyserver discovery, so an address returned here may still be encrypted
    /// to successfully. Word the warning as "no key on file", never as "this
    /// will be sent as a plaintext link".
    ///
    /// Asks as `account` or not at all: the addresses are the message's.
    func keylessRecipients(among addresses: [String], as account: MailAccount?) async -> [String] {
        guard !addresses.isEmpty, let credentials = pairingCredentials,
              credentials.account == account else { return [] }
        do {
            let results = try await client.checkRecipients(
                addresses,
                serverUrl: credentials.serverUrl,
                auth: credentials.auth
            )
            return keylessAddresses(in: results)
        } catch {
            Log.mail.debug("PGP recipient preflight failed: \(error.localizedDescription, privacy: .private)")
            return []
        }
    }

    private var pairingCredentials: (serverUrl: String, auth: RelayAuth, account: MailAccount)? {
        guard let pairing = try? securePairingStore.loadActivePairing(), !pairing.srv.isEmpty else {
            return nil
        }
        return (pairing.srv, RelayAuth(pairing: pairing), MailAccount(pairing))
    }
}
