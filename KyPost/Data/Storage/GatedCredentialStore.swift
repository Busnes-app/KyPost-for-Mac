//
//  GatedCredentialStore.swift
//  KyPost
//
//  Access-controlled Keychain item for the device secret (security-
//  hardening plan, Task 6). `.userPresence` — not `.biometryCurrentSet` —
//  for parity with the LAContext.deviceOwnerAuthentication decision, so a
//  Mac with no biometric hardware still gets password-gated protection.
//  Reads prompt for user presence; writes and deletes do not.
//

import Foundation
import LocalAuthentication
import Security

/// Seam over the access-controlled item — real access control cannot run
/// headless, so tests stub this.
/// `phone` is the device ID of a Krotri Account sign-in, which gets an item of its own: an erase may have to
/// leave it for `PhoneRemoval` while another phone's secret is stored. Nil for a pairing by QR or link.
protocol GatedCredentialStoring {
    func store(_ secret: String, phone: String?) throws
    /// Nil when absent or when the user declines the presence prompt.
    func load(phone: String?) throws -> String?
    /// Certain that there is none. Never prompts.
    func isMissing(phone: String?) -> Bool
    func remove(phone: String?) throws
}

nonisolated final class GatedCredentialStore: GatedCredentialStoring, Sendable {
    struct AccessControlError: Error {}

    private static let account = "gatedDeviceSecret"
    private let service: String

    init(service: String = (Bundle.main.bundleIdentifier ?? "org.kysecurity.mail") + ".gated") {
        self.service = service
    }

    func store(_ secret: String, phone: String?) throws {
        try remove(phone: phone)
        guard let access = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            .userPresence,
            nil
        ) else { throw AccessControlError() }
        var query = baseQuery(phone)
        query[kSecAttrAccessControl] = access
        query[kSecValueData] = Data(secret.utf8)
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainStorage.KeychainError(status: status)
        }
    }

    func load(phone: String?) throws -> String? {
        var query = baseQuery(phone)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            return (result as? Data).map { String(decoding: $0, as: UTF8.self) }
        case errSecItemNotFound, errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
            return nil
        default:
            throw KeychainStorage.KeychainError(status: status)
        }
    }

    func isMissing(phone: String?) -> Bool {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query = baseQuery(phone)
        query[kSecUseAuthenticationContext] = context
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecItemNotFound
    }

    func remove(phone: String?) throws {
        let status = SecItemDelete(baseQuery(phone) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainStorage.KeychainError(status: status)
        }
    }

    private func baseQuery(_ phone: String?) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: phone.map { "\(Self.account).\($0)" } ?? Self.account,
            kSecUseDataProtectionKeychain: true,
        ]
    }
}
