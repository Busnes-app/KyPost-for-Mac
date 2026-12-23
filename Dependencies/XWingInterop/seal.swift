// Compiled with KyPost/Domain/Security/XWingCrypto.swift by scripts/check-xwing-interop.sh:
// seals the message in arguments 2 and 3 (info, text) to the hex public key in argument 1.
import Foundation

enum EnrollmentVaultError: Error { case unavailable }

@main enum Seal {
    static func main() throws {
        let arguments = CommandLine.arguments
        let hex = Array(arguments[1])
        let key = Data(stride(from: 0, to: hex.count, by: 2).map { UInt8(String(hex[$0...$0 + 1]), radix: 16)! })
        let sealed = try XWingCrypto.seal(publicKey: key, info: Data(arguments[2].utf8), plaintext: Data(arguments[3].utf8))
        print(sealed.map { String(format: "%02x", $0) }.joined())
    }
}
