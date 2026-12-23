//
//  KeyringSignInCoordinator.swift
//  KyPost
//
//  "Sign in with Krotri Account" on iPhone, from the button to the saved phone.
//  Contract: KyIdentity-server docs/superpowers/specs/
//  2026-12-22-ios-keyring-signin-design.md, sections 2 and 3.
//
//  App scope, like `KyIdentitySignOnCoordinator`: leaving to approve the sign-in
//  can lock the app and tear every screen down. It never holds the graph.
//
//  - One attempt at a time, with a number. Everything that erases, replaces or
//    cancels raises the number, and late work of an older one saves nothing.
//  - While the app is gated the callback stays in memory unread, and nothing is
//    sent, opened or saved.
//  - A phone the server created is on record from that moment (`SignInCommit`). It
//    ends saved or removed.
//

import Foundation
import Observation

@Observable
@MainActor
final class KeyringSignInCoordinator {
    enum Phase: Equatable {
        case idle
        case starting
        case inBrowser
        case finishing
    }

    enum Outcome: Equatable {
        case signedIn
        case signedInWithoutKey(NoMailKey)
    }

    private(set) var phase: Phase = .idle
    /// Why the last attempt failed. Nil when the person cancelled it.
    private(set) var status: String?
    /// How the last finished sign-in ended, until a screen took it in.
    var outcome: Outcome?

    var isWorking: Bool { phase != .idle }

    /// Longer than the server and the page allow an approval to take.
    static let limit: TimeInterval = 18 * 60
    /// Android stores the same. No request a signed-in phone makes carries it.
    static let pairingToken = "native-oidc"

    private enum Stop: Error {
        /// Another attempt, an erase or Cancel ended this one, and whoever did said so.
        case superseded
        case cancelledInBrowser
        case message(String)
    }

    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var attempt: KeyringAttempt?
    @ObservationIgnored private var deadline = Date.distantPast
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var gateWaiter: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var observations: [NotificationObservation] = []

    // Seams. Each reads the current graph when called.
    @ObservationIgnored var mail = HostedMail.current
    @ObservationIgnored var makeClient: @MainActor (HostedMail) -> KeyringSignInClient = { mail in
        KeyringSignInClient(mail: mail, transport: KyIdentitySignOnClient.sessionTransport(SingletonGraph.shared.relaySession))
    }
    @ObservationIgnored var makeCommit: @MainActor () -> SignInCommit = { SingletonGraph.shared.makeSignInCommit() }
    @ObservationIgnored var vault: @MainActor () -> EnrollmentVault = { SingletonGraph.shared.enrollmentVault }
    @ObservationIgnored var isHostileLocation: @MainActor () -> Bool = { SingletonGraph.shared.hostileLocationProtectionStore.enabled }
    @ObservationIgnored var hasPasscode: @MainActor () -> Bool = { SingletonGraph.shared.enrollmentVault.hasDeviceCredential }
    @ObservationIgnored var isGated: @MainActor () -> Bool = { AppEnvironment.shared.isGated }
    /// The callback's address, or nil when the person closed the sheet.
    @ObservationIgnored var openSheet: @MainActor (URL, HostedMail) async throws -> URL? = { _, _ in nil }
    @ObservationIgnored var closeSheet: @MainActor () -> Void = {}
    /// Right after saving: push, the key report, the old phone.
    @ObservationIgnored var onSaved: @MainActor () -> Void = {}
    @ObservationIgnored var now: @MainActor () -> Date = { Date() }
    @ObservationIgnored var deviceName: @MainActor () -> String = { "iPhone" }

    init(notificationCenter: NotificationCenter = .default) {
        // An erase or unpair, and Hostile Location Protection being switched.
        observations = [.kyPostSessionReset, .kyPostCloseComposeWindows].map { name in
            NotificationObservation(center: notificationCenter, name: name) { [weak self] in self?.reset() }
        }
    }

    // MARK: What a screen does

    func start() {
        guard phase == .idle, !isGated() else { return }
        outcome = nil
        guard makeCommit().accepts(nil) else {
            status = Self.anotherAccount
            return
        }
        do {
            attempt = try KeyringAttempt(mail: mail)
        } catch {
            status = KeyringSignInError.unfinished.message
            return
        }
        epoch += 1
        status = nil
        phase = .starting
        deadline = now().addingTimeInterval(Self.limit)
        let mine = epoch
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.limit))
            guard !Task.isCancelled else { return }
            self?.stop(mine, KeyringSignInError.unfinished.message)
        }
        Task { await run(mine) }
    }

    func cancel() { stop(epoch, nil) }

    func clearStatus() { status = nil }

    /// What a screen may offer. Only a staging build, until hosted Mail has passed its tests there.
    var isOffered: Bool { mail == .staging }

    /// Everything this holds goes, whatever state it is in.
    func reset() {
        stop(epoch, nil)
        status = nil
        outcome = nil
    }

    /// Call when the lock or the startup check may have cleared.
    func gateChanged() {
        gateWaiter?.resume()
        gateWaiter = nil
    }

    // MARK: The attempt

    private func run(_ mine: Int) async {
        // From the exchange until it is saved or given up.
        var unsaved: CreatedPhone?
        do {
            // Before anything of this person can be stored beside it.
            guard await makeCommit().eraseUnowned() else { throw Stop.message(Self.couldNotErase) }
            let client = makeClient(mail)
            let opened = try await client.start(try live(mine))
            _ = try live(mine)
            phase = .inBrowser
            guard let callback = try await openSheet(opened.url, mail) else { throw Stop.cancelledInBrowser }
            _ = try live(mine)
            phase = .finishing

            let attempt = try await unlocked(mine)
            guard case .code(let code, let sealed) = KeyringHandoff.parseCallback(callback, state: opened.state, mail: mail)
            else { throw KeyringSignInError.unfinished }
            let reply = try await client.exchange(
                code: code, state: opened.state, attempt: attempt, deviceName: deviceName(), appVersion: Self.appVersion
            )
            // Nothing may come between the answer and the record, not even a check that this still counts.
            unsaved = reply.phone
            try makeCommit().began(reply.phone, origin: mail.origin)
            guard let device = reply.device else { throw KeyringSignInError.unfinished }
            guard let delivered = device.keyDelivered else { throw Stop.message(Self.serverTooOld) }

            _ = try await unlocked(mine)
            let binding = try await client.claimBinding(device)
            _ = try await unlocked(mine)
            guard KeyringHandoff.isOwn(binding, attempt: attempt, code: code, nonce: opened.nonce),
                  KeyringHandoff.isComplete(sealed, binding: binding, delivered: delivered)
            else { throw KeyringSignInError.unfinished }
            let account = SignInAccount(
                issuer: binding.issuer, orgId: binding.orgId, userId: binding.userId, clientId: binding.clientId
            )
            guard makeCommit().accepts(account) else { throw Stop.message(Self.anotherAccount) }

            let (keys, missing) = try await mailKeys(
                mine, client: client, device: device, account: account, sealed: sealed, binding: binding, seed: attempt.seed
            )
            _ = try await unlocked(mine)
            do {
                try await makeCommit().save(pairing(device, account), keys: keys) { epoch == mine && !isGated() }
            } catch SignInCommit.Failure.couldNotSave {
                // Both phones are already on their way out. Leaving the account ended this attempt without a word.
                if phase == .idle { status = Self.couldNotSave }
                return
            }
            unsaved = nil
            end(mine, nil)
            outcome = missing.map(Outcome.signedInWithoutKey) ?? .signedIn
            onSaved()
        } catch {
            stop(mine, Self.message(for: error))
            if let unsaved { await makeCommit().gaveUp(unsaved, origin: mail.origin) }
        }
    }

    /// The keys to store, or why there are none.
    private func mailKeys(
        _ mine: Int, client: KeyringSignInClient, device: SignedInDevice, account: SignInAccount,
        sealed: SealedAppKey?, binding: KeyringBinding, seed: Data
    ) async throws -> (SignInCommit.Keys, NoMailKey?) {
        if isHostileLocation() { return (.none, .hostileLocationProtection) }
        guard hasPasscode() else { return (.none, .noPasscode) }
        let stored = try await client.mailKeys(device)
        _ = try await unlocked(mine)
        guard MailKeyOpener.isSetUp(stored) else { return (.none, .setupUnfinished) }
        let opener = MailKeyOpener(crypto: GopenPGPCrypto())

        if let sealed {
            // A key that came and does not fit is a failed sign-in, never one without a key.
            guard let appKey = KeyringHandoff.open(sealed, binding: binding, seed: seed),
                  let keys = try await Self.offMain({ try opener.open(
                      stored, appKey: appKey, account: account, keyringVersion: sealed.keyringVersion,
                      keyVersion: sealed.keyVersion, deviceId: device.deviceId
                  ) })
            else { throw KeyringSignInError.unfinished }
            return (keys, nil)
        }

        // Signing in again keeps the key that is here, if it still is this account's current one. This asks for
        // Face ID; declining leaves the old sign-in as it was.
        let vault = vault()
        let record: VaultRecord?
        do {
            record = try await Self.offMain { try vault.storedHeader()?.kind == .signInKeys ? vault.openRecord() : nil }
        } catch EnrollmentVaultError.unreadableRecord, EnrollmentVaultError.notEnrolled {
            record = nil
        }
        guard let here = record.flatMap({ SignInKeys.decode($0.material) }) else { return (.none, .notGiven) }
        guard here.account == account else { throw Stop.message(Self.anotherAccount) }
        guard let keys = try await Self.offMain({ try opener.open(
            stored, appKey: here.appKey, account: account, keyringVersion: here.keyringVersion,
            keyVersion: here.keyVersion, deviceId: device.deviceId
        ) }) else { return (.none, .notGiven) }
        return (keys, nil)
    }

    private func pairing(_ device: SignedInDevice, _ account: SignInAccount) -> Pairing {
        Pairing(
            sub: device.subscriberId, deviceSecret: device.deviceSecret, srv: mail.origin, registrationUrl: nil,
            pairingToken: Self.pairingToken, lastDeviceId: device.deviceId, pairedAt: now(),
            signIn: PairedSignIn(account: account, deviceId: device.deviceId, endsAt: device.hardExpiresAt)
        )
    }

    // MARK: Whether it still counts

    private func live(_ mine: Int) throws -> KeyringAttempt {
        guard epoch == mine, let attempt else { throw Stop.superseded }
        guard now() < deadline else { throw KeyringSignInError.unfinished }
        return attempt
    }

    /// `live`, and not before the app is open.
    private func unlocked(_ mine: Int) async throws -> KeyringAttempt {
        while epoch == mine, isGated() {
            await withCheckedContinuation { gateWaiter = $0 }
        }
        return try live(mine)
    }

    private func stop(_ which: Int, _ message: String?) {
        guard epoch == which, phase != .idle else { return }
        end(which, message)
        closeSheet()
    }

    private func end(_ which: Int, _ message: String?) {
        guard epoch == which else { return }
        epoch += 1
        if let count = attempt?.seed.count { attempt?.seed.resetBytes(in: 0..<count) }
        attempt = nil
        expiry?.cancel()
        expiry = nil
        gateWaiter?.resume()
        gateWaiter = nil
        phase = .idle
        status = message
    }

    // MARK: Words

    static let anotherAccount =
        "This phone is set up for another account. Remove it in Settings first, then sign in."
    static let couldNotSave =
        "This phone could not save the sign-in, so it was signed out and its mail was removed. Try again."

    static let couldNotErase =
        "This phone still has data from an earlier account and could not erase it. Restart the phone and try again."

    static let serverTooOld =
        "The \(Brand.name) server can't sign in this app yet. Try again later."

    private static func message(for error: any Error) -> String? {
        switch error {
        case Stop.superseded, Stop.cancelledInBrowser: nil
        case Stop.message(let text): text
        case SignInCommit.Failure.anotherAccount: anotherAccount
        case let error as KeyringSignInError: error.message
        default: KeyringSignInError.unfinished.message
        }
    }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    private static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: work).value
    }
}

extension NoMailKey {
    /// Why a signed-in device has no key now. The last sign-in's own answer is only in memory, and what the
    /// device's settings forbid comes before it.
    static func now(after outcome: KeyringSignInCoordinator.Outcome?, isHostileLocation: Bool, hasPasscode: Bool) -> NoMailKey {
        if isHostileLocation { return .hostileLocationProtection }
        if !hasPasscode { return .noPasscode }
        return outcome == .signedInWithoutKey(.setupUnfinished) ? .setupUnfinished : .notGiven
    }
}
