//
//  SignInKeysRecordTests.swift
//  KyPost Tests
//
//  The keys a Krotri Account sign-in leaves in the vault: how the record is
//  read, reported, opened and erased, and that a browser delivery never
//  replaces it.
//

import Foundation
import Testing
@testable import KyPost

@Suite(.serialized) struct SignInKeysRecordTests {
    private let crypto = GopenPGPCrypto()
    private let recordKey = "enrollment.vaultRecord"
    private let ring: PgpKeyring
    private let keys: SignInKeys

    init() throws {
        ring = try #require(reopenPgpKeyring(V3Fixtures.ringBytes, inspector: GopenPGPCrypto()))
        keys = SignInKeys(
            account: SignInAccount(
                issuer: "https://id.krotri.app", orgId: "org-ü", userId: "user \"1\"", clientId: "kypost"
            ),
            keyringVersion: "0b0c6a4e-7f1e-4d55-9a3c-2f5d1c1f0a11",
            keyVersion: 2_147_483_647,
            appKey: Data(0..<32),
            mailKeyring: V3Fixtures.ringBytes
        )
    }

    private func edited(_ change: (inout [String: Any]) -> Void) throws -> Data {
        var root = try #require(try JSONSerialization.jsonObject(with: keys.encoded()) as? [String: Any])
        change(&root)
        return try JSONSerialization.data(withJSONObject: root)
    }

    // MARK: The material

    @Test func theMaterialReadsBackExactly() throws {
        #expect(try SignInKeys.decode(keys.encoded()) == keys)
        #expect(try SignInKeys.decode(edited { _ in }) == keys)
        #expect("\(keys)" == "SignInKeys(redacted)")
        #expect(String(reflecting: keys) == "SignInKeys(redacted)")
    }

    @Test func anythingElseIsUnreadable() throws {
        let names = [
            "v", "issuer", "org_id", "user_id", "client_id", "keyring_version", "key_version", "app_key", "mail_keyring",
        ]
        for name in names {
            #expect(try SignInKeys.decode(edited { $0[name] = nil }) == nil, "missing \(name)")
            #expect(try SignInKeys.decode(edited { $0[name] = "" }) == nil, "empty \(name)")
            #expect(try SignInKeys.decode(edited { $0[name] = NSNull() }) == nil, "null \(name)")
        }
        #expect(try SignInKeys.decode(edited { $0["extra"] = 1 }) == nil)
        for bad: Any in [2, 0, true, "1", 1.5] {
            #expect(try SignInKeys.decode(edited { $0["v"] = bad }) == nil, "version \(bad)")
        }
        for bad: Any in [0, -1, true, "1", 4_294_967_296] {
            #expect(try SignInKeys.decode(edited { $0["key_version"] = bad }) == nil, "key version \(bad)")
        }
        for length in [0, 31, 33] {
            let key = Data(count: length).base64EncodedString()
            #expect(try SignInKeys.decode(edited { $0["app_key"] = key }) == nil, "\(length)-byte key")
        }
        let twice = String(decoding: try keys.encoded(), as: UTF8.self).replacingOccurrences(of: "{\"", with: "{\"v\":1,\"", options: .anchored)
        #expect(SignInKeys.decode(Data(twice.utf8)) == nil, "a repeated field")
        #expect(SignInKeys.decode(Data()) == nil)
    }

    @Test func whatWouldNotReadBackIsNeverSealed() throws {
        var short = keys
        short.appKey = Data(count: 31)
        #expect(throws: EnrollmentVaultError.unreadableRecord) { try short.record(ring: ring) }
        var broken = keys
        broken.mailKeyring = Data([0xFF])
        #expect(throws: EnrollmentVaultError.unreadableRecord) { try broken.encoded() }
        var other = keys
        other.mailKeyring = Data("{}".utf8)
        #expect(throws: EnrollmentVaultError.unreadableRecord) { try other.record(ring: ring) }
    }

    // MARK: The record

    @Test func theRecordKeepsItsGenerationAndVersion() throws {
        let store = MemoryItemStore()
        let vault = testVault(store)
        let record = try keys.record(ring: ring)
        try vault.store(record, signInProof: "PROOF")
        #expect(try vault.openRecord() == record)
        #expect(try vault.storedHeader() == VaultRecordHeader(
            kind: .signInKeys, identityFingerprint: V3Fixtures.active, materialGeneration: 2, envelopeVersion: 6
        ))
        let raw = try #require(try store.data(forKey: recordKey))
        #expect(raw.range(of: keys.appKey) == nil)
        #expect(raw.range(of: Data(keys.appKey.base64EncodedString().utf8)) == nil)
    }

    @Test func aRecordWithoutAGenerationOrWithAnotherVersionIsUnreadable() throws {
        var noGeneration = try keys.record(ring: ring)
        noGeneration.materialGeneration = nil
        #expect(VaultRecord.decode(noGeneration.encoded()) == nil)
        for version in [nil, 5] as [Int?] {
            var header = try keys.record(ring: ring).header
            header.envelopeVersion = version
            #expect(VaultRecord.parse(VaultRecord.encode(header, format: VaultRecord.sealedFormat, tail: Data([1]))) == nil)
        }
    }

    // MARK: The report

    @Test func theReportNeedsTheProofAndNoPrompt() throws {
        let sealing = FakeKeySealing()
        let vault = testVault(sealing: sealing)
        try vault.store(keys.record(ring: ring), signInProof: "PROOF")
        let summary = try #require(try vault.recordSummary())
        #expect(enrollmentReportFor(summary, tornDown: false)
            == .signInKeys(materialGeneration: 2, fingerprint: V3Fixtures.active, proof: "PROOF"))
        #expect(sealing.prompts == 0)

        try vault.store(keys.record(ring: ring))
        #expect(vault.signInProof == nil, "never the proof of an earlier record")
        #expect(enrollmentReportFor(try vault.recordSummary(), tornDown: false) == nil, "never claimed without one")
    }

    @Test func aProofThatCannotBeWrittenLeavesTheRecordAsItWas() throws {
        let store = MemoryItemStore()
        let vault = testVault(store)
        try vault.store(privateKey: Data("OLD".utf8), identityFingerprint: "AB")
        store.failWrites = true
        #expect(throws: (any Error).self) { try vault.store(keys.record(ring: ring), signInProof: "PROOF") }
        store.failWrites = false
        #expect(try vault.openRecord()?.material == Data("OLD".utf8))
    }

    // MARK: Opening and erasing

    @Test func theOpenerTakesOutTheMailKeyring() async throws {
        let vault = testVault()
        let opener = DeviceVaultOpener(vault: vault, inspector: crypto)
        try vault.store(keys.record(ring: ring), signInProof: "PROOF")
        #expect(await opener.open() == .opened(.keyring(ring)))

        var damaged = try keys.record(ring: ring)
        damaged.material = V3Fixtures.ringBytes
        try vault.store(damaged)
        #expect(await opener.open() == .failed("the keys stored on this device could not be read"))
    }

    @Test func erasingRemovesTheKeysAndTheProof() throws {
        let store = MemoryItemStore()
        let vault = testVault(store)
        try vault.store(keys.record(ring: ring), signInProof: "PROOF")
        #expect(vault.destroyReportingFailures().isEmpty)
        #expect(store.keys.isEmpty)
        #expect(!vault.mayHoldKey)
    }

    // MARK: A browser delivery

    @Test func aDeliveryNeverReplacesThem() throws {
        let previous = try keys.record(ring: ring)
        for (version, plaintext) in [(5, V3Fixtures.ringBytes), (4, Data(V3Fixtures.memberArmor(0).utf8))] {
            var delivery = V3Fixtures.delivery
            delivery.version = version
            #expect(decideVaultImport(
                version: version, plaintext: plaintext, identityFingerprint: V3Fixtures.active,
                delivery: delivery, previous: previous, inspector: crypto
            ) == .refusedIncomparable, "v\(version)")
        }
    }

    @Test func settingUpFromTheBrowserIsRefusedBeforeItStarts() throws {
        let store = MemoryItemStore()
        let vault = testVault(store)
        let sealer = VaultSealer(
            vault: vault, deviceId: "dev", inspector: crypto, session: EnrollmentSession(), pairingIsCurrent: { true }
        )
        try vault.store(keys.record(ring: ring), signInProof: "PROOF")
        #expect(throws: EnrollmentSealerError.keysFromSignIn) { try sealer.deviceRawPublicKey() }
    }

    /// The sign-in's keys land after the delivery was opened and compared.
    @Test func keysStoredWhileADeliveryIsOpenedAreKept() throws {
        let store = MemoryItemStore()
        let vault = testVault(store)
        let session = EnrollmentSession()
        let record = try keys.record(ring: ring)
        let looked = Box(false)
        // Runs inside the write, after the last look at the record before it.
        let sealer = VaultSealer(vault: vault, deviceId: "dev", inspector: crypto, session: session) {
            if !looked.value {
                looked.value = true
                try? vault.store(record, signInProof: "PROOF")
            }
            return true
        }
        #expect(throws: EnrollmentSealerError.keysFromSignIn) {
            try sealer.importOpened(
                version: 3, plaintext: V3Fixtures.ringBytes, identityFingerprint: V3Fixtures.active,
                delivery: V3Fixtures.delivery, epoch: session.epoch
            )
        }
        #expect(looked.value)
        #expect(try vault.openRecord() == record)
        #expect(!session.isHeld)
    }
}
