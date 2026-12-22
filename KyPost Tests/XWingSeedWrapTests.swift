//
//  XWingSeedWrapTests.swift
//  KyPost Tests
//
//  The X-Wing seed at rest: wrapped by a Secure Enclave ML-KEM-768 key, no
//  software fallback off the Simulator, every stored byte authenticated, and
//  the bare seeds of earlier builds wrapped in place.
//

import CryptoKit
import LocalAuthentication
import Security
import XCTest
@testable import KyPost

final class XWingSeedWrapTests: XCTestCase {
    private let seed = Data((0..<32).map { UInt8($0 &* 7 &+ 3) })

    func testWrapHidesSeedAndRoundTrips() throws {
        let sealed = try XWingSeedWrap.seal(seed, minting: SoftwareSeedWrapKeyMinting())
        XCTAssertNil(sealed.range(of: seed))
        XCTAssertEqual(try XWingSeedWrap.open(sealed, minting: SoftwareSeedWrapKeyMinting(), context: nil), seed)
    }

    func testEveryStoredByteIsAuthenticated() throws {
        let minting = SoftwareSeedWrapKeyMinting()
        let sealed = try XWingSeedWrap.seal(seed, minting: minting)
        for index in sealed.indices {
            var changed = sealed
            changed[index] ^= 0x01
            XCTAssertThrowsError(try XWingSeedWrap.open(changed, minting: minting, context: nil), "byte \(index)")
        }
        XCTAssertThrowsError(try XWingSeedWrap.open(sealed.dropLast(), minting: minting, context: nil))
        XCTAssertThrowsError(try XWingSeedWrap.open(sealed + Data([0]), minting: minting, context: nil))
        XCTAssertThrowsError(try XWingSeedWrap.open(seed, minting: minting, context: nil))
    }

    func testEnclaveWrapRefusesWithoutHardware() {
        let minting = EnclaveSeedWrapKeyMinting(isAvailable: { false }, flags: [.privateKeyUsage])
        XCTAssertThrowsError(try XWingSeedWrap.seal(seed, minting: minting)) {
            XCTAssertEqual($0 as? EnrollmentVaultError, .unavailable)
        }
    }

    func testDeviceBuildsNeverUseSoftwareWrap() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Simulator builds may use the software wrap")
        #else
        XCTAssertTrue(defaultSeedWrapKeyMinting() is EnclaveSeedWrapKeyMinting)
        #endif
    }

    /// The real enclave, without `.userPresence` so it runs headless.
    func testEnclaveWrapRoundTrips() throws {
        try XCTSkipUnless(SecureEnclave.isAvailable, "no Secure Enclave on this host")
        let minting = EnclaveSeedWrapKeyMinting(flags: [.privateKeyUsage])
        let sealed = try XWingSeedWrap.seal(seed, minting: minting)
        XCTAssertNil(sealed.range(of: seed))
        XCTAssertEqual(try XWingSeedWrap.open(sealed, minting: minting, context: nil), seed)
        var changed = sealed
        changed[changed.count - 1] ^= 1
        XCTAssertThrowsError(try XWingSeedWrap.open(changed, minting: minting, context: nil))
    }

    // MARK: - The Keychain store

    private func keychainStore() throws -> (XWingKeyStore, String) {
        let service = "kypost.tests." + UUID().uuidString
        let store = XWingKeyStore(service: service, wrapping: SoftwareSeedWrapKeyMinting(), seedFlags: [])
        addTeardownBlock { try? store.delete() }
        return (store, service + ".xwing.v1")
    }

    private func seedItem(_ service: String) throws -> Data? {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecAttrAccount: "seed", kSecUseDataProtectionKeychain: true, kSecReturnData: true]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw EnrollmentVaultError.keychain(status) }
        return item as? Data
    }

    private func skipWithoutKeychain(_ body: () throws -> Void) throws {
        do { try body() } catch EnrollmentVaultError.keychain(let status)
            where status == errSecMissingEntitlement || status == errSecNotAvailable {
            throw XCTSkip("no data-protection Keychain for this test host (\(status))")
        }
    }

    func testStoreKeepsOnlyTheWrappedSeed() throws {
        let (store, service) = try keychainStore()
        try skipWithoutKeychain {
            let publicKey = try store.publicKey()
            let stored = try XCTUnwrap(try seedItem(service))
            XCTAssertNotEqual(stored.count, 32)
            let seed = try XWingSeedWrap.open(stored, minting: SoftwareSeedWrapKeyMinting(), context: nil)
            XCTAssertEqual(try XWingCrypto.publicKey(seed: seed), publicKey)
            XCTAssertEqual(try store.withSeed(context: LAContext()) { $0 }, seed)
        }
    }

    func testBareSeedIsWrappedInPlace() throws {
        let (store, service) = try keychainStore()
        try skipWithoutKeychain {
            let access = try XCTUnwrap(SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, [], nil))
            let add: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                kSecAttrAccount: "seed", kSecUseDataProtectionKeychain: true,
                kSecAttrAccessControl: access, kSecValueData: seed]
            let status = SecItemAdd(add as CFDictionary, nil)
            guard status == errSecSuccess else { throw EnrollmentVaultError.keychain(status) }
            XCTAssertEqual(try store.withSeed(context: LAContext()) { $0 }, seed)
            let stored = try XCTUnwrap(try seedItem(service))
            XCTAssertNil(stored.range(of: seed))
            XCTAssertEqual(try XWingSeedWrap.open(stored, minting: SoftwareSeedWrapKeyMinting(), context: nil), seed)
            XCTAssertEqual(try store.withSeed(context: LAContext()) { $0 }, seed)
        }
    }

    private func deleteItem(_ account: String, _ service: String) {
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecAttrAccount: account, kSecUseDataProtectionKeychain: true] as CFDictionary)
    }

    /// Only the caller may raise the prompt the recovery needs.
    func testALostPublicHalfIsReportedAndRestored() throws {
        let (store, service) = try keychainStore()
        try skipWithoutKeychain {
            let publicKey = try store.publicKey()
            deleteItem("public", service)
            XCTAssertTrue(store.mayExist)
            let seed = try seedItem(service)
            XCTAssertThrowsError(try store.publicKey()) {
                XCTAssertEqual($0 as? EnrollmentVaultError, .publicKeyMissing)
            }
            XCTAssertEqual(try seedItem(service), seed)
            try store.restorePublicKey(publicKey)
            try store.restorePublicKey(publicKey)
            XCTAssertEqual(try store.publicKey(), publicKey)
            try store.delete()
            XCTAssertFalse(store.mayExist)
            XCTAssertNil(try seedItem(service))
        }
    }

    /// Wrapping a bare seed in place never lands on the key made after an
    /// erase.
    func testABareSeedErasedMeanwhileIsNotWrittenBack() throws {
        let service = "kypost.tests." + UUID().uuidString
        let minting = HookedSeedWrapKeyMinting()
        let store = XWingKeyStore(service: service, wrapping: minting, seedFlags: [])
        addTeardownBlock { try? store.delete() }
        try skipWithoutKeychain {
            let access = try XCTUnwrap(SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, [], nil))
            let add: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service + ".xwing.v1",
                kSecAttrAccount: "seed", kSecUseDataProtectionKeychain: true,
                kSecAttrAccessControl: access, kSecValueData: seed]
            let status = SecItemAdd(add as CFDictionary, nil)
            guard status == errSecSuccess else { throw EnrollmentVaultError.keychain(status) }
            var next: Data?
            minting.onMake = {
                minting.onMake = nil
                try store.delete()
                next = try store.publicKey()
            }
            XCTAssertEqual(try store.withSeed(context: LAContext()) { $0 }, seed)
            XCTAssertEqual(try store.withSeed(context: LAContext()) { try XWingCrypto.publicKey(seed: $0) }, next)
        }
    }
}

private nonisolated final class HookedSeedWrapKeyMinting: SeedWrapKeyMinting, @unchecked Sendable {
    private let base = SoftwareSeedWrapKeyMinting()
    var onMake: (() throws -> Void)?

    func make() throws -> (blob: Data, publicKey: MLKEM768.PublicKey) {
        try onMake?()
        return try base.make()
    }

    func decapsulate(_ blob: Data, _ enc: Data, context: LAContext?) throws -> SymmetricKey {
        try base.decapsulate(blob, enc, context: context)
    }
}
