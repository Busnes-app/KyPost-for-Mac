//
//  PhoneRemovalStore.swift
//  KyPost
//
//  Which phones the Mail server must still forget: one Keychain item for each
//  device this phone signed in as and then left. Design: KyIdentity-server
//  docs/superpowers/specs/2026-12-22-ios-keyring-signin-design.md, section 2,
//  step 10, "the revocation record".
//
//  An erase writes these before it deletes anything and never deletes them. They
//  are not a pairing: only `PhoneRemoval` reads a secret here, to give it up.
//

import Foundation

/// The four fields and nothing else.
nonisolated struct PhoneRemovalRecord: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let deviceId: String
    /// Nil while the secret is still behind "Require unlock for notifications".
    let deviceSecret: String?
    let origin: String
    /// The server refuses the device from then on, so nothing is owed any more.
    let endsAt: Date

    /// For a phone whose end the server did not say readably: its own limit is 30 days, and this clock may be wrong.
    static let longestLife: TimeInterval = 32 * 86_400

    var description: String { "PhoneRemovalRecord(redacted)" }
    var debugDescription: String { description }
}

nonisolated protocol ListableItemStoring: SecureItemStoring {
    func allKeys() throws -> Set<String>
}

extension KeychainStorage: ListableItemStoring {}

nonisolated final class PhoneRemovalStore: Sendable {
    /// A Keychain service of its own: every item in it is a record.
    private let items: any ListableItemStoring

    init(items: any ListableItemStoring) {
        self.items = items
    }

    /// Repeating an erase changes nothing, except that a secret fills in a record without one.
    func save(_ record: PhoneRemovalRecord) throws {
        if let stored = try self.record(for: record.deviceId), stored.deviceSecret != nil || record.deviceSecret == nil {
            return
        }
        try items.setData(JSONEncoder().encode(record), forKey: record.deviceId)
    }

    /// From the items' names, so a damaged record still counts.
    func deviceIds() throws -> Set<String> { try items.allKeys() }

    /// Nil when there is none or it is damaged; throws when the Keychain does not answer.
    func record(for deviceId: String) throws -> PhoneRemovalRecord? {
        guard let data = try items.data(forKey: deviceId),
              let record = try? JSONDecoder().decode(PhoneRemovalRecord.self, from: data),
              record.deviceId == deviceId
        else { return nil }
        return record
    }

    func remove(_ deviceId: String) throws { try items.remove(deviceId) }
}
