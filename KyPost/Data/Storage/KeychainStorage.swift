//
//  KeychainStorage.swift
//  KyPost
//
//  Generic-password Keychain wrapper (spec §1 Secure Storage). Items are
//  stored in the data-protection keychain, this-device-only.
//
//  ponytail: spec suggests .biometryCurrentSet access control, but background
//  pull polling (spec §3) must read sub/hash without user presence. Using
//  kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly instead; upgrade path is
//  splitting biometry-gated items into a separate access group in v2.
//

import Foundation
import Security

nonisolated final class KeychainStorage: Sendable {
    struct KeychainError: Error, CustomStringConvertible {
        let status: OSStatus
        var description: String { "Keychain error (OSStatus \(status))" }
    }

    /// This device only, either way. `whenUnlocked` is for items no background work reads.
    enum Accessible { case afterFirstUnlock, whenUnlocked }

    private let service: String
    private let accessible: Accessible
    /// Set by tests only, to fail or stop at any single write.
    private let items: (any ListableItemStoring)?

    init(
        service: String = (Bundle.main.bundleIdentifier ?? "org.kysecurity.mail") + ".secure",
        accessible: Accessible = .afterFirstUnlock
    ) {
        self.service = service
        self.accessible = accessible
        items = nil
    }

    init(items: any ListableItemStoring) {
        service = ""
        accessible = .afterFirstUnlock
        self.items = items
    }

    /// A separate service beside this one.
    func sibling(_ name: String, accessible: Accessible) -> KeychainStorage {
        items.map(KeychainStorage.init(items:)) ?? KeychainStorage(service: "\(service).\(name)", accessible: accessible)
    }

    func set(_ value: String, forKey key: String) throws {
        try setData(Data(value.utf8), forKey: key)
    }

    func string(forKey key: String) throws -> String? {
        guard let data = try data(forKey: key) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func setData(_ data: Data, forKey key: String) throws {
        if let items { return try items.setData(data, forKey: key) }
        var query = baseQuery(forKey: key)
        let attributes: [CFString: Any] = [kSecValueData: data]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        switch updateStatus {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            query[kSecValueData] = data
            query[kSecAttrAccessible] = accessible == .whenUnlocked
                ? kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(query as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError(status: addStatus) }
        default:
            throw KeychainError(status: updateStatus)
        }
    }

    func data(forKey key: String) throws -> Data? {
        if let items { return try items.data(forKey: key) }
        var query = baseQuery(forKey: key)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            return result as? Data
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError(status: status)
        }
    }

    /// Removes an item; missing items are not an error.
    func remove(_ key: String) throws {
        if let items { return try items.remove(key) }
        let status = SecItemDelete(baseQuery(forKey: key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
    }

    /// The names of every item in this service. No value is read.
    func allKeys() throws -> Set<String> {
        if let items { return try items.allKeys() }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecUseDataProtectionKeychain: true,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let found = result as? [[CFString: Any]] else {
            throw KeychainError(status: status)
        }
        return Set(found.compactMap { $0[kSecAttrAccount] as? String })
    }

    // MARK: - Private

    private func baseQuery(forKey key: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: key,
            kSecUseDataProtectionKeychain: true,
        ]
    }
}
