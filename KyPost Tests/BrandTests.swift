//
//  BrandTests.swift
//  KyPost Tests
//
//  The display names come from Brand (generated from Brand/brand-build.json);
//  the identifiers stay Ky, because renaming one orphans installs, keys or
//  pairings. The suite runs hosted in the app, so Bundle.main is the product.
//

import Foundation
import Testing
@testable import KyPost

private let legacyEncryptedSubject = "[Encrypted] Email Sent by KyPost"

private func info(_ key: String) -> Any? { Bundle.main.object(forInfoDictionaryKey: key) }

struct BrandDisplayTests {
    @Test func theAppIsNamedFromTheBrand() throws {
        // The macOS menu bar and About panel read CFBundleName.
        #expect(info("CFBundleName") as? String == Brand.name)
        #if os(iOS)
        // Under the Home Screen icon only the short label fits.
        #expect(info("CFBundleDisplayName") as? String == Brand.launcherLabel)
        #else
        #expect(info("CFBundleDisplayName") as? String == Brand.name)
        #endif
    }

    @Test func everyPermissionPromptNamesTheBrand() throws {
        let prompts = Bundle.main.infoDictionary?.filter { $0.key.hasSuffix("UsageDescription") } ?? [:]
        #expect(prompts.count >= 4, "found \(prompts.keys.sorted())")
        for (key, value) in prompts {
            let text = try #require(value as? String)
            #expect(text.contains(Brand.name), "\(key): \(text)")
            #expect(!text.contains("KyPost"), "\(key): \(text)")
        }
    }

    @Test func thePairingURLTypeIsNamedFromTheBrandAndKeepsItsScheme() throws {
        let types = try #require(info("CFBundleURLTypes") as? [[String: Any]])
        let pairing = try #require(types.first { ($0["CFBundleURLSchemes"] as? [String]) == ["kypost"] })
        #expect(pairing["CFBundleURLName"] as? String == "\(Brand.name) Pairing")
    }
}

/// Spec §6: the identifiers a rename must not touch.
struct BrandStaysKyTests {
    @Test func bundleIdentityStaysKy() {
        #expect(Bundle.main.bundleIdentifier == "org.kysecurity.mail")  // also the keychain service prefix
        #expect(info("CFBundleExecutable") as? String == "KyPost")  // PRODUCT_NAME; release.yml packs KyPost.app
        #expect(SignOnHandoff.consumer == "org.kysecurity.mail")
        #expect(SignOnHandoff.appGroup == "group.org.kysecurity.signon")
    }

    @Test func schemesTasksAndMarkersStayKy() {
        #expect(Config.deepLinkScheme == "kypost")
        #expect(Config.backgroundPullTaskId == "org.kysecurity.mail.pull")
        #expect((info("BGTaskSchedulerPermittedIdentifiers") as? [String]) == ["org.kysecurity.mail.pull"])
        #expect(Contact.createdInKyPost == "kypost")
    }

    @Test func vaultKeyLabelsStayKy() {
        #expect(HPKEKeySealing.info == Data("kypost-vault-record/v1".utf8))
        #expect(XWingKeySealing.info == Data("kypost-vault-record/v2".utf8))
    }
}

/// New mail carries the brand's outer subject; mail already sent keeps the
/// old one. Both must read the same: the protected subject once decrypted, the
/// placeholder as delivered before.
struct EncryptedSubjectTests {
    @Test func newMailIsWrittenWithTheNewSubject() {
        #expect(outerPlaceholderSubject == Brand.encryptedMailSubject)
        let message = PgpMimeWriter.wrapAsPgpMime(
            envelope: OutgoingEnvelope(from: "me@example.com", to: ["to@example.com"], cc: [], date: "Thu, 09 Oct 2025 08:53:20 +0000"),
            armoredMessage: "ARMORED",
            boundaryToken: { "T" }
        )
        #expect(message.contains("\r\nSubject: [Encrypted] Email sent by Zentri.me Mail\r\n"))
        #expect(!message.contains(legacyEncryptedSubject))
    }

    @Test(arguments: [legacyEncryptedSubject, "[Encrypted] Email sent by Zentri.me Mail"])
    func eitherOuterSubjectShowsTheProtectedSubject(outer: String) throws {
        let content = PgpMimeWriter.buildProtectedContent(
            contentType: "text/plain; charset=utf-8", body: "hello", subject: "the real subject", boundaryToken: { "T" }
        )
        let body = try #require(PgpMimeReader.read(Data(content.utf8)))
        #expect(shownSubject(outer: outer, decrypted: body) == "the real subject")
        #expect(body.plain?.contains("hello") == true)
        // Not decrypted yet: the placeholder shows as delivered, as before.
        #expect(shownSubject(outer: outer, decrypted: nil) == outer)
    }
}
