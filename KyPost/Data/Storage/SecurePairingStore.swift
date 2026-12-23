//
//  SecurePairingStore.swift
//  KyPost
//
//  Keychain-backed store for relay pairing credentials (spec §1).
//  Keys are a binding contract: sub, deviceSecret, srv, registrationUrl,
//  pairingToken, lastDeviceId, pairedAtTimestamp.
//

import Foundation

/// What a pairing made by a Krotri Account sign-in adds: whose it is, and which phone the server must forget
/// when it goes.
nonisolated struct PairedSignIn: Codable, Equatable, Sendable {
    var account: SignInAccount
    var deviceId: String
    /// The server refuses the phone from then on (`hardExpiresAt`).
    var endsAt: Date
}

/// Credentials produced by a successful native-pair registration.
struct Pairing: Equatable, Sendable {
    var sub: String
    /// Per-device pairing secret, minted once at registration and returned
    /// only in that response — never carried in the pairing deep link/QR.
    /// May be empty for a pairing created before this field existed
    /// (pre-migration); that's not an error, see DeregisterDeviceUseCase.
    var deviceSecret: String
    /// Relay server URL; sourced from pairing, never edited by the user.
    var srv: String
    var registrationUrl: String?
    var pairingToken: String
    var lastDeviceId: String?
    var pairedAt: Date
    /// Nil for a pairing by QR or link.
    var signIn: PairedSignIn?
}

/// Hooks the credential gate installs on SecurePairingStore. While
/// installed, the device secret lives behind user presence instead of in
/// the plain pairing item; nil (the default) is today's ungated behavior.
protocol PairingSecretGate: AnyObject {
    /// Throws MailSourceError.credentialUnavailable while the app is locked.
    func read() throws -> String
    /// `phone` as in `GatedCredentialStoring`: the pairing being written, not the stored one.
    func write(_ secret: String, phone: String?) throws
    /// The pairing is being cleared (unpair) — drop the gated copy too.
    /// Returns the names of anything it could not remove, so a security wipe
    /// can report an incomplete erasure rather than a clean one. An ordinary
    /// unpair discards the result.
    @discardableResult
    func removeAll() -> [String]
}

/// Reached from every background task that talks to the relay (MailRepository,
/// PushRepository, ContactSyncRepository) while `secretGate` is written from
/// the main actor by CredentialGateService. That made an unsynchronised `weak
/// var` racy in a way that is not a torn read but a `swift_weakLoadStrong`
/// race — a crash or a resurrected object, not a stale value. The lock is
/// recursive because `clear()` calls into the gate, whose `removeAll()` unwires
/// itself by assigning `secretGate = nil` back through this same lock.
final class SecurePairingStore: @unchecked Sendable {
    private let lock = NSRecursiveLock()

    private nonisolated enum Key {
        static let sub = "sub"
        static let deviceSecret = "deviceSecret"
        static let srv = "srv"
        static let registrationUrl = "registrationUrl"
        static let pairingToken = "pairingToken"
        static let lastDeviceId = "lastDeviceId"
        static let pairedAtTimestamp = "pairedAtTimestamp"
        static let pinnedSpkiHash = "pinnedSpkiHash"
        /// The lowercased host `pinnedSpkiHash` was captured on. A pin stored
        /// before this key existed has none and belongs to the stored srv.
        static let pinnedSpkiHost = "pinnedSpkiHost"
        static let signIn = "signIn"
        /// `signIn` goes last: while it is here, a removal record for its phone says the erase is unfinished.
        static let all = [
            sub, deviceSecret, srv, registrationUrl, pairingToken,
            lastDeviceId, pairedAtTimestamp, pinnedSpkiHash, pinnedSpkiHost, signIn,
        ]
    }

    /// The pin stored for `host`, or nil when none is stored for it. Static
    /// and nonisolated because the pinned session's delegate reads it straight
    /// off KeychainStorage on every handshake, off the main actor.
    ///
    /// Throws on any Keychain error other than "not found". The caller must
    /// treat that as "cannot check", never as "no pin" — the second reading
    /// silently hands a pinned host to system trust.
    nonisolated static func pinnedSpkiHash(in keychain: KeychainStorage, forHost host: String) throws -> String? {
        guard let pin = try keychain.string(forKey: Key.pinnedSpkiHash), !pin.isEmpty,
              let pinnedHost = try pinnedHost(in: keychain),
              pinnedHost == host.lowercased()
        else { return nil }
        return pin
    }

    /// The host the stored pin is bound to. A pin from before pins were
    /// bound was captured on the stored srv, which is the host it was always
    /// enforced against.
    private nonisolated static func pinnedHost(in keychain: KeychainStorage) throws -> String? {
        if let bound = try keychain.string(forKey: Key.pinnedSpkiHost), !bound.isEmpty {
            return bound.lowercased()
        }
        return try keychain.string(forKey: Key.srv).flatMap(Self.host(ofServer:))
    }

    nonisolated static func host(ofServer srv: String) -> String? {
        URL(string: srv)?.host()?.lowercased()
    }

    private let keychain: KeychainStorage
    private weak var storedSecretGate: (any PairingSecretGate)?
    /// The pairing an account teardown has started erasing
    /// (`retireCurrentPairing`), as (sub, srv, pairedAt). In memory only.
    private var retired: (sub: String, srv: String, pairedAt: Date)?

    /// Set by CredentialGateService while "Require unlock for notifications
    /// & MFA" is on; nil means the plain deviceSecret item is used.
    var secretGate: (any PairingSecretGate)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedSecretGate
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            storedSecretGate = newValue
        }
    }

    init(keychain: KeychainStorage) {
        self.keychain = keychain
    }

    /// Writes the pairing, or leaves the device unpaired.
    ///
    /// The individual Keychain writes can't be made atomic, so the failure is
    /// resolved instead of left half-applied: `loadPairing` only requires
    /// sub/srv/pairingToken, so a throw between them would otherwise leave a
    /// new subject pointing at the previous server — credentials that look
    /// valid and are silently wrong. Unwinding to "not paired" is the louder,
    /// recoverable outcome, and the caller already surfaces the error
    /// (DeviceRegistrationService.performPair).
    /// Held across the whole multi-key write so a concurrent `loadPairing`
    /// cannot observe a half-written pairing — the exact "new subject pointing
    /// at the previous server" state the unwind below exists to prevent.
    ///
    /// The certificate pin goes with the host. `pinnedSpkiHash` is stored
    /// bound to this pairing's host. Without one, a stored pin is kept only
    /// if it is bound to this same host; a pin for any other host is removed,
    /// so changing servers never leaves the old server's key in force (which
    /// locked the device out) or lets a later handshake adopt a key.
    func savePairing(_ pairing: Pairing, pinnedSpkiHash: String? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        retired = nil
        do {
            let previousPinHost = try Self.pinnedHost(in: keychain)
            try writePairing(pairing)
            try writePin(pinnedSpkiHash, for: pairing, previousPinHost: previousPinHost)
        } catch {
            try? clear()
            throw error
        }
    }

    private func writePin(_ pin: String?, for pairing: Pairing, previousPinHost: String?) throws {
        let host = Self.host(ofServer: pairing.srv)
        if let pin, !pin.isEmpty {
            guard let host else { throw PinBindingError.unreadableHost }
            try keychain.set(pin, forKey: Key.pinnedSpkiHash)
            try keychain.set(host, forKey: Key.pinnedSpkiHost)
        } else if let host, previousPinHost == host {
            // Same host: keep it, and bind a legacy unbound pin while here.
            if try keychain.string(forKey: Key.pinnedSpkiHash) != nil {
                try keychain.set(host, forKey: Key.pinnedSpkiHost)
            }
        } else {
            try keychain.remove(Key.pinnedSpkiHash)
            try keychain.remove(Key.pinnedSpkiHost)
        }
    }

    enum PinBindingError: Error {
        /// A pin was given for a pairing whose server has no readable host,
        /// so there is nothing to bind it to.
        case unreadableHost
    }

    private func writePairing(_ pairing: Pairing) throws {
        try keychain.set(pairing.sub, forKey: Key.sub)
        // Re-registration mints a fresh secret on every success; while the
        // gate is on it must land behind user presence, never in the plain
        // item.
        if let secretGate {
            try secretGate.write(pairing.deviceSecret, phone: pairing.signIn?.deviceId)
            try keychain.set("", forKey: Key.deviceSecret)
        } else {
            try keychain.set(pairing.deviceSecret, forKey: Key.deviceSecret)
        }
        try keychain.set(pairing.srv, forKey: Key.srv)
        try keychain.set(pairing.pairingToken, forKey: Key.pairingToken)
        try keychain.set(
            String(pairing.pairedAt.timeIntervalSince1970),
            forKey: Key.pairedAtTimestamp
        )
        if let registrationUrl = pairing.registrationUrl {
            try keychain.set(registrationUrl, forKey: Key.registrationUrl)
        } else {
            try keychain.remove(Key.registrationUrl)
        }
        if let lastDeviceId = pairing.lastDeviceId {
            try keychain.set(lastDeviceId, forKey: Key.lastDeviceId)
        } else {
            try keychain.remove(Key.lastDeviceId)
        }
        if let signIn = pairing.signIn {
            try keychain.setData(JSONEncoder().encode(signIn), forKey: Key.signIn)
        } else {
            try keychain.remove(Key.signIn)
        }
    }

    enum StoredSignIn: Equatable {
        case none
        /// Paired by QR or link, or a sign-in whose account cannot be read.
        case byLink
        case signIn(SignInAccount)
    }

    /// Who is signed in here, without the device secret.
    func storedSignIn() throws -> StoredSignIn {
        lock.lock()
        defer { lock.unlock() }
        if let data = try keychain.data(forKey: Key.signIn) {
            return (try? JSONDecoder().decode(PairedSignIn.self, from: data)).map { .signIn($0.account) } ?? .byLink
        }
        return try keychain.string(forKey: Key.sub) == nil && keychain.string(forKey: Key.srv) == nil ? .none : .byLink
    }

    /// The signed-in phone this pairing is; nil for one made by QR or link.
    var signedInPhone: String? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? keychain.data(forKey: Key.signIn) else { return nil }
        return (try? JSONDecoder().decode(PairedSignIn.self, from: data))?.deviceId
            ?? (try? keychain.string(forKey: Key.lastDeviceId))
    }

    /// What the server needs to forget this phone; nil when no sign-in is stored. Works on a half-erased
    /// pairing. Without a secret when the credential gate holds it and the app is locked.
    func removalRecord(now: Date = Date()) throws -> PhoneRemovalRecord? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try keychain.data(forKey: Key.signIn) else { return nil }
        // A damaged item still means a phone was signed in. The server's own limit comes no later than 30 days.
        let signIn = try? JSONDecoder().decode(PairedSignIn.self, from: data)
        let lastDeviceId = try keychain.string(forKey: Key.lastDeviceId)
        guard let deviceId = signIn?.deviceId ?? lastDeviceId, !deviceId.isEmpty else { return nil }
        let secret = secretGate == nil ? try keychain.string(forKey: Key.deviceSecret) : try? secretGate?.read()
        return PhoneRemovalRecord(
            deviceId: deviceId,
            deviceSecret: secret.flatMap { $0.isEmpty ? nil : $0 },
            origin: try keychain.string(forKey: Key.srv) ?? HostedMail.current.origin,
            endsAt: signIn?.endsAt ?? now.addingTimeInterval(30 * 86_400)
        )
    }

    /// Returns nil unless all required fields (sub, srv, pairingToken) are
    /// present. deviceSecret is deliberately NOT required: a pairing saved
    /// before that field existed must still load as "paired" (with an empty
    /// secret) rather than silently reading as unpaired.
    func loadPairing() throws -> Pairing? {
        lock.lock()
        defer { lock.unlock() }
        guard
            let sub = try keychain.string(forKey: Key.sub), !sub.isEmpty,
            let srv = try keychain.string(forKey: Key.srv), !srv.isEmpty,
            let pairingToken = try keychain.string(forKey: Key.pairingToken), !pairingToken.isEmpty
        else { return nil }

        let pairedAt = try keychain.string(forKey: Key.pairedAtTimestamp)
            .flatMap(TimeInterval.init)
            .map(Date.init(timeIntervalSince1970:)) ?? .distantPast

        let deviceSecret: String
        if let secretGate {
            deviceSecret = try secretGate.read()
        } else {
            deviceSecret = try keychain.string(forKey: Key.deviceSecret) ?? ""
        }

        return Pairing(
            sub: sub,
            deviceSecret: deviceSecret,
            srv: srv,
            registrationUrl: try keychain.string(forKey: Key.registrationUrl),
            pairingToken: pairingToken,
            lastDeviceId: try keychain.string(forKey: Key.lastDeviceId),
            pairedAt: pairedAt,
            signIn: try keychain.data(forKey: Key.signIn).flatMap { try? JSONDecoder().decode(PairedSignIn.self, from: $0) }
        )
    }

    /// The stored pairing's account (`sub`, `srv`), read without the device
    /// secret: unlike `loadPairing`, the credential gate's lock cannot make
    /// it throw, so a locked app is never mistaken for another account.
    func loadAccount() throws -> (sub: String, srv: String)? {
        lock.lock()
        defer { lock.unlock() }
        guard
            let sub = try keychain.string(forKey: Key.sub), !sub.isEmpty,
            let srv = try keychain.string(forKey: Key.srv), !srv.isEmpty,
            let pairingToken = try keychain.string(forKey: Key.pairingToken), !pairingToken.isEmpty
        else { return nil }
        return (sub, srv)
    }

    /// `loadAccount`, or nil once an account teardown retired it.
    func loadActiveAccount() throws -> MailAccount? {
        lock.lock()
        defer { lock.unlock() }
        guard let account = try loadAccount() else { return nil }
        if let retired, retired.sub == account.sub, retired.srv == account.srv,
           retired.pairedAt == storedPairedAt() {
            return nil
        }
        return MailAccount(sub: account.sub, srv: account.srv)
    }

    /// Marks the stored pairing as torn down: `loadActivePairing` refuses it
    /// until another pairing is saved. A pairing to another account stores
    /// the new pairing only after the whole teardown has run, so the old one
    /// stays readable meanwhile; work that reaches the relay with it would
    /// fetch the old account's data after the step that erased it. Every
    /// teardown step that bumps its own session or epoch calls this first, so
    /// work that starts under the new session cannot load the old pairing.
    func retireCurrentPairing() {
        lock.lock()
        defer { lock.unlock() }
        // The identifying fields only: the device secret may be behind the
        // credential gate, and a pairing whose secret is unreadable is still
        // the one being left.
        guard let sub = try? keychain.string(forKey: Key.sub), !sub.isEmpty,
              let srv = try? keychain.string(forKey: Key.srv), !srv.isEmpty
        else { return }
        retired = (sub, srv, storedPairedAt())
    }

    private func storedPairedAt() -> Date {
        (try? keychain.string(forKey: Key.pairedAtTimestamp))
            .flatMap(TimeInterval.init)
            .map(Date.init(timeIntervalSince1970:)) ?? .distantPast
    }

    /// The stored pairing, or nil when there is none or it has been retired.
    /// For work that reaches the relay on the account's behalf (mail,
    /// notification pulls, re-registration).
    func loadActivePairing() throws -> Pairing? {
        lock.lock()
        defer { lock.unlock() }
        guard let pairing = try loadPairing() else { return nil }
        if let retired, retired.sub == pairing.sub, retired.srv == pairing.srv,
           retired.pairedAt == pairing.pairedAt {
            return nil
        }
        return pairing
    }

    var isPaired: Bool {
        (try? loadPairing()) != nil
    }

    /// Restores a plain-item secret (credential gate turning off).
    func setDeviceSecret(_ secret: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try keychain.set(secret, forKey: Key.deviceSecret)
    }

    /// The pin stored for `host` (see the static form). Throws on a Keychain
    /// error; nil only when nothing is stored for that host.
    func pinnedSpkiHash(forHost host: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return try Self.pinnedSpkiHash(in: keychain, forHost: host)
    }

    /// The relay's leaf SPKI SHA-256 for the stored pairing's host, captured
    /// at pairing. Display only (Settings → Security): nil reads as "Not
    /// pinned", including when the Keychain would not answer. Cleared with the
    /// pairing, so "remove the pairing and re-pair" is the recovery path for
    /// a legitimate certificate rotation.
    var pinnedSpkiHash: String? {
        lock.lock()
        defer { lock.unlock() }
        guard let srv = try? keychain.string(forKey: Key.srv),
              let host = Self.host(ofServer: srv)
        else { return nil }
        return try? Self.pinnedSpkiHash(in: keychain, forHost: host)
    }

    /// Stores `hash` bound to `host`, or removes the pin when `hash` is nil.
    /// Pairing stores its pin through `savePairing`; this is for tests and
    /// repair.
    func setPinnedSpkiHash(_ hash: String?, forHost host: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if let hash {
            try keychain.set(hash, forKey: Key.pinnedSpkiHash)
            try keychain.set(host.lowercased(), forKey: Key.pinnedSpkiHost)
        } else {
            try keychain.remove(Key.pinnedSpkiHash)
            try keychain.remove(Key.pinnedSpkiHost)
        }
    }

    /// Unpair. Every key gets its own attempt: stopping at the first failure
    /// would leave the device secret, pairing token, and pin behind on a
    /// device the user just unpaired — `deviceSecret` is only the second entry
    /// in `Key.all`. The first error still propagates, so a partial wipe is
    /// reported rather than passing for success.
    func clear() throws {
        lock.lock()
        defer { lock.unlock() }
        secretGate?.removeAll()
        var firstError: Error?
        for key in Key.all {
            do {
                try keychain.remove(key)
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }
}
