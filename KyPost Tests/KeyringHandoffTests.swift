import Foundation
import Testing
@testable import KyPost

/// `keyringhandoff-vectors.json` is ky-primitives `keyringhandoff/testdata/vectors.json`, copied verbatim. The
/// servers and the web apps test the same file. Public test keys only.
struct KeyringHandoffTests {
    private struct Vectors: Decodable {
        struct Transcript: Decodable { var name: String; var parts: [Part]; var expected_utf8_hex: String }
        enum Part: Decodable {
            case text(String), number(UInt32)
            init(from decoder: Decoder) throws {
                let one = try decoder.singleValueContainer()
                if let number = try? one.decode(UInt32.self) { self = .number(number) } else { self = .text(try one.decode(String.self)) }
            }
        }
        struct Sealed: Decodable {
            var name: String, seed: String, keyring_version: String, subkey: String, sender_key: String
            var sealed: String, tampered_sealed: String
            var key_version: UInt32
            var binding: KeyringBinding
        }
        struct Envelope: Decodable {
            var app: String, org_id: String, user_id: String, purpose: String
            var subkey_hex: String, plaintext_hex: String, envelope_hex: String
            var key_version: UInt32
        }
        var canonical_transcripts: [Transcript]
        var handoff_xwing: [Sealed]
        var keyring_v1_envelopes: [Envelope]
    }

    private final class Here {}
    private let vectors: Vectors
    private let attempt: KeyringAttempt

    init() throws {
        let file = try #require(Bundle(for: Here.self).url(forResource: "keyringhandoff-vectors", withExtension: "json"))
        vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
        attempt = try KeyringAttempt(mail: .staging, seed: Data(repeating: 7, count: 32), codeVerifier: String(repeating: "v", count: 43))
    }

    private func hex(_ text: String) -> Data {
        let digits = Array(text)
        return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...($0 + 1)]), radix: 16)! })
    }

    private func bytes(_ text: String) -> Data {
        let standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: standard + String(repeating: "=", count: (4 - standard.count % 4) % 4))!
    }

    // MARK: Formats

    @Test func transcriptsMatchTheOtherApps() {
        #expect(vectors.canonical_transcripts.count == 4)
        for vector in vectors.canonical_transcripts {
            let fields = vector.parts.map { part -> KeyringHandoff.Field in
                switch part {
                case .text(let text): .text(text)
                case .number(let number): .number(number)
                }
            }
            #expect(KeyringHandoff.transcript(fields) == hex(vector.expected_utf8_hex), "\(vector.name)")
        }
    }

    @Test func aKeySealedByTheBrowserOpens() throws {
        #expect(vectors.handoff_xwing.count >= 2)
        for vector in vectors.handoff_xwing {
            let binding = vector.binding
            func open(_ sealed: String, _ version: UInt32, _ ring: String, _ binding: KeyringBinding, _ seed: Data) -> Data? {
                KeyringHandoff.open(SealedAppKey(packet: bytes(sealed), keyVersion: version, keyringVersion: ring), binding: binding, seed: seed)
            }
            let seed = bytes(vector.seed)
            #expect(open(vector.sealed, vector.key_version, vector.keyring_version, binding, seed) == bytes(vector.subkey), "\(vector.name)")
            #expect(open(vector.tampered_sealed, vector.key_version, vector.keyring_version, binding, seed) == nil)
            #expect(open(vector.sealed, vector.key_version + 1, vector.keyring_version, binding, seed) == nil)
            #expect(open(vector.sealed, vector.key_version, UUID().uuidString.lowercased(), binding, seed) == nil)
            #expect(open(vector.sealed, vector.key_version, vector.keyring_version, binding, Data(repeating: 1, count: 32)) == nil)
            for name in ["issuer", "org_id", "user_id", "client_id", "redirect_uri", "code", "nonce", "keyring_pk"] {
                let changed = try change(binding, name, "other")
                #expect(open(vector.sealed, vector.key_version, vector.keyring_version, changed, seed) == nil, "\(name)")
            }
        }
    }

    /// The transcript is both the label and the additional data. A sealed key must need each of them.
    @Test func theTranscriptIsAlsoAuthenticated() throws {
        let vector = try #require(vectors.handoff_xwing.first)
        let b = vector.binding
        let transcript = KeyringHandoff.transcript([
            .text("ky-keyring/1"), .text("handoff-xwing/2"), .text(b.issuer), .text(b.orgId), .text(b.userId),
            .text(vector.keyring_version), .text(b.clientId), .number(vector.key_version), .text(b.code),
            .text(b.redirectURI), .text(b.keyringPK), .text(b.nonce),
        ])
        let info = Data("kyidentity/keyring-handoff/2\0".utf8) + transcript
        func open(_ aad: Data) -> Data? { XWingCrypto.open(seed: bytes(vector.seed), info: info, aad: aad, sealed: bytes(vector.sealed)) }
        #expect(open(transcript) == bytes(vector.subkey))
        #expect(open(Data()) == nil)
        #expect(open(transcript + [0]) == nil)
    }

    @Test func mailKeyringEnvelopeOpens() throws {
        let vector = try #require(vectors.keyring_v1_envelopes.first { $0.app == "kypost" })
        let envelope = hex(vector.envelope_hex)
        func open(
            _ envelope: Data, purpose: String? = nil, org: String? = nil, user: String? = nil, version: UInt32? = nil, prefix: String = "keyring/1:", key: Data? = nil
        ) -> Data? {
            KeyringHandoff.openEnvelope(
                prefix + envelope.base64EncodedString(), purpose: purpose ?? vector.purpose, orgId: org ?? vector.org_id,
                userId: user ?? vector.user_id, keyVersion: version ?? vector.key_version, appKey: key ?? hex(vector.subkey_hex)
            )
        }
        #expect(open(envelope) == hex(vector.plaintext_hex))
        #expect(open(envelope, purpose: "mail-recovery") == nil)
        #expect(open(envelope, org: "other") == nil)
        #expect(open(envelope, user: "other") == nil)
        #expect(open(envelope, version: 2) == nil)
        #expect(open(envelope, prefix: "") == nil)
        #expect(open(envelope, key: Data(count: 32)) == nil)
        // A zero byte would let two different accounts share one label.
        #expect(open(envelope, org: "\(vector.org_id)\0\(vector.user_id)", user: "x") == nil)
        for index in envelope.indices {
            var changed = envelope
            changed[index] ^= 1
            #expect(open(changed) == nil, "byte \(index)")
        }
        for length in 0..<envelope.count { #expect(open(envelope.prefix(length)) == nil) }
        // The version is part of the seal, not only of the header.
        var newer = envelope
        newer[4] = 2
        #expect(open(newer, version: 2) == nil)
    }

    /// Another app's envelope never opens here, even with its key.
    @Test func otherAppsEnvelopesDoNotOpen() {
        for vector in vectors.keyring_v1_envelopes where vector.app != "kypost" {
            #expect(KeyringHandoff.openEnvelope(
                "keyring/1:" + hex(vector.envelope_hex).base64EncodedString(), purpose: vector.purpose, orgId: vector.org_id,
                userId: vector.user_id, keyVersion: vector.key_version, appKey: hex(vector.subkey_hex)
            ) == nil, "\(vector.app)")
        }
    }

    // MARK: The address to open

    private func authorizeQuery() -> [(String, String)] {
        [("client_id", "kypost"), ("code_challenge", attempt.codeChallenge), ("code_challenge_method", "S256"),
         ("keyring_pk", attempt.publicKey), ("nonce", "the-nonce"),
         ("redirect_uri", "https%3A%2F%2Fmail.staging.krotri.app%2Fauth%2Fios%2Fcallback"),
         ("response_type", "code"), ("scope", "openid+profile+email"), ("state", "the-state")]
    }

    private func authorize(_ query: [(String, String)], front: String = "https://id.staging.krotri.app/oauth/authorize?", end: String = "") -> String {
        front + query.map { "\($0.0)=\($0.1)" }.joined(separator: "&") + end
    }

    private func check(_ raw: String, state: String = "the-state") -> (url: URL, nonce: String)? {
        KeyringHandoff.checkAuthorizeURL(raw, state: state, attempt: attempt)
    }

    @Test func theServersOwnAddressIsAccepted() throws {
        let raw = authorize(authorizeQuery())
        let checked = try #require(check(raw))
        #expect(checked.nonce == "the-nonce")
        #expect(checked.url.absoluteString == raw)
        #expect(check(raw, state: "other") == nil)
        #expect(check(authorize(authorizeQuery().map { $0.0 == "state" ? ("state", "") : $0 }), state: "") == nil)
    }

    @Test func otherAddressesAreRefused() {
        let good = authorizeQuery()
        for front in [
            "http://id.staging.krotri.app/oauth/authorize?", "https://id.krotri.app/oauth/authorize?",
            "https://id.staging.krotri.app:444/oauth/authorize?", "https://id.staging.krotri.app:443/oauth/authorize?",
            "https://a@id.staging.krotri.app/oauth/authorize?", "https://id.staging.krotri.app.evil.example/oauth/authorize?",
            "https://id.staging.krotri.app/oauth/authorize/?", "https://id.staging.krotri.app/oauth/../authorize?",
            "https://id.staging.krotri.app/?", "https://evil.example/?https://id.staging.krotri.app/oauth/authorize?",
        ] { #expect(check(authorize(good, front: front)) == nil, "\(front)") }

        let needed = ["client_id", "code_challenge", "code_challenge_method", "keyring_pk", "nonce", "redirect_uri", "state"]
        for name in needed {
            let value = good.first { $0.0 == name }!.1
            #expect(check(authorize(good.filter { $0.0 != name })) == nil, "no \(name)")
            #expect(check(authorize(good + [(name, value)])) == nil, "\(name) twice")
            #expect(check(authorize(good.map { $0.0 == name ? (name, "") : $0 })) == nil, "empty \(name)")
            // An encoded name would hide a second value from a simpler check.
            #expect(check(authorize(good + [("%" + String(format: "%02x", name.utf8.first!) + name.dropFirst(), "x")])) == nil)
            if name != "nonce" {
                #expect(check(authorize(good.map { $0.0 == name ? (name, "other") : $0 })) == nil, "other \(name)")
            }
        }
        #expect(check(authorize(good + [("scope", "openid")])) == nil)
        #expect(check(authorize(good, end: "#x")) == nil)
        let nonceLast = good.filter { $0.0 != "nonce" } + good.filter { $0.0 == "nonce" }
        #expect(check(authorize(nonceLast)) != nil)
        #expect(check(authorize(nonceLast, end: "#x")) == nil, "it would become part of the nonce")
        #expect(check(authorize(good, end: "&")) == nil)
        #expect(check(authorize(good, end: "&x")) == nil)
        #expect(check(authorize(good, end: "&x=%zz")) == nil)
        #expect(check(authorize(good, end: "&x=%ff")) == nil)
        #expect(check(authorize(good, end: "&prompt=none")) == nil)
        #expect(check(authorize(good, end: "&prompt=login+none")) == nil)
        #expect(check(authorize(good, end: "&prompt=login")) != nil)
    }

    // MARK: The callback

    private static let version = "26142ca4-a93c-4dc3-b314-dad35b7fb82f"
    private func fragment(kh: String? = nil, pk: String = "xwing%3A1", kv: String = "1", rv: String = version) -> String {
        "kh=\(kh ?? vectors.handoff_xwing[0].sealed)&kh_pk=\(pk)&kh_kv=\(kv)&kh_rv=\(rv)"
    }

    private func parse(_ raw: String, state: String = "the-state") throws -> KeyringCallback? {
        KeyringHandoff.parseCallback(try #require(URL(string: raw)), state: state, mail: .staging)
    }

    private let front = "https://mail.staging.krotri.app/auth/ios/callback?"
    private var good: String { front + "code=a%2Bb&state=the-state" }

    @Test func theCallbackIsRead() throws {
        #expect(try parse(good) == .code("a+b", key: nil))
        #expect(try parse(good + "#") == .code("a+b", key: nil))
        let key = SealedAppKey(packet: bytes(vectors.handoff_xwing[0].sealed), keyVersion: 1, keyringVersion: Self.version)
        #expect(try parse(good + "#" + fragment()) == .code("a+b", key: key))
        #expect(try parse(front + "error=login_required&state=the-state") == .ended("login_required"))
    }

    @Test func otherCallbacksAreRefused() throws {
        for raw in [
            "http://mail.staging.krotri.app/auth/ios/callback?code=c&state=the-state",
            "https://mail.krotri.app/auth/ios/callback?code=c&state=the-state",
            "https://mail.staging.krotri.app:444/auth/ios/callback?code=c&state=the-state",
            "https://mail.staging.krotri.app/auth/android/callback?code=c&state=the-state",
            "https://mail.staging.krotri.app/auth/ios/callback/?code=c&state=the-state",
            "https://a@mail.staging.krotri.app/auth/ios/callback?code=c&state=the-state",
            front + "code=c", front + "code=c&state=other", front + "state=the-state", front + "code=&state=the-state",
            front + "code=c&code=d&state=the-state", front + "code=c&state=the-state&state=other",
            front + "code=c&error=x&state=the-state", front + "error=x", front + "error=&state=the-state",
            front + "error=x&state=the-state#" + fragment(), front,
        ] { #expect(try parse(raw) == nil, "\(raw.prefix(110))") }
        #expect(try parse(front + "code=c&state=", state: "") == nil)
    }

    /// A damaged key is refused. Treating it as "signed in without a key" would hide an attack.
    @Test func damagedKeysAreRefused() throws {
        let sealed = vectors.handoff_xwing[0].sealed
        let otherVersion = SignOnHandoff.base64url(Data([2]) + bytes(sealed).dropFirst())
        for bad in [
            fragment(pk: "xwing%3A2"), fragment(pk: "xwing"), fragment(pk: ""),
            fragment(kh: String(sealed.dropLast(4))), fragment(kh: sealed + "AAAA"), fragment(kh: sealed + "="), fragment(kh: ""),
            fragment(kh: otherVersion), fragment(kh: "%2B" + sealed.dropFirst()), fragment(kh: String(sealed.dropLast()) + "_"),
            fragment(kv: "0"), fragment(kv: "01"), fragment(kv: "%2B1"), fragment(kv: "-1"), fragment(kv: "2147483648"), fragment(kv: ""), fragment(kv: "1.0"),
            fragment(rv: "x"), fragment(rv: ""), fragment(rv: Self.version.uppercased()),
            fragment() + "&kh_kv=1", fragment() + "&extra=1", fragment() + "&", "kh=\(sealed)", "x", fragment() + "#x",
        ] { #expect(try parse(good + "#" + bad) == nil, "\(bad.suffix(90))") }
    }

    // MARK: Who signed in

    private func change(_ binding: KeyringBinding, _ name: String, _ value: Any?) throws -> KeyringBinding {
        var object: [String: Any] = [
            "handoff_expected": binding.handoffExpected, "issuer": binding.issuer, "org_id": binding.orgId, "user_id": binding.userId,
            "client_id": binding.clientId, "redirect_uri": binding.redirectURI, "code": binding.code, "nonce": binding.nonce, "keyring_pk": binding.keyringPK,
        ]
        object[name] = value
        return try JSONDecoder().decode(KeyringBinding.self, from: JSONSerialization.data(withJSONObject: object))
    }

    @Test func onlyThisAttemptsBindingIsAccepted() throws {
        let mine = KeyringBinding(
            handoffExpected: true, issuer: "https://id.staging.krotri.app", orgId: "org", userId: "user", clientId: "kypost",
            redirectURI: "https://mail.staging.krotri.app/auth/ios/callback", code: "code", nonce: "nonce", keyringPK: attempt.publicKey
        )
        func own(_ binding: KeyringBinding, code: String = "code", nonce: String = "nonce") -> Bool {
            KeyringHandoff.isOwn(binding, attempt: attempt, code: code, nonce: nonce)
        }
        #expect(own(mine))
        for name in ["issuer", "client_id", "redirect_uri", "code", "nonce", "keyring_pk"] {
            #expect(try !own(change(mine, name, "other")), "\(name)")
        }
        for name in ["org_id", "user_id"] {
            for bad in ["", "a\0b", String(repeating: "x", count: 513)] { #expect(try !own(change(mine, name, bad)), "\(name)") }
            #expect(throws: DecodingError.self) { try change(mine, name, nil) }
        }
        #expect(try !own(change(mine, "code", ""), code: ""))
        #expect(try !own(change(mine, "nonce", ""), nonce: ""))
    }

    /// Half of a surrogate pair must be refused, never replaced: a replacement could match another account.
    @Test func aBrokenNameInTheBindingIsRefused() {
        for broken in ["\\ud800", "\\udfff", "a\\ud83db", "\\udc00\\ud800"] {
            let json = #"{"handoff_expected":true,"issuer":"i","org_id":"o","user_id":"\#(broken)","client_id":"c","redirect_uri":"r","code":"c","nonce":"n","keyring_pk":"k"}"#
            #expect(throws: (any Error).self, "\(broken)") { try JSONDecoder().decode(KeyringBinding.self, from: Data(json.utf8)) }
        }
    }

    @Test func eachAttemptHasItsOwnSecrets() throws {
        let one = try KeyringAttempt(mail: .production), two = try KeyringAttempt(mail: .production)
        #expect(one.seed != two.seed && one.codeVerifier != two.codeVerifier && one.publicKey != two.publicKey)
        #expect(one.seed.count == 32 && one.codeVerifier.count == 43 && one.publicKey.count == 1622)
        // RFC 7636, appendix B.
        let known = try KeyringAttempt(mail: .production, seed: one.seed, codeVerifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        #expect(known.codeChallenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }
}
