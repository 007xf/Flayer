import CryptoKit
import Foundation
import Security

/// Random values for sign-in: PKCE verifier, `state`, and the account key.
enum CloudRandom {
    static func bytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max, using: &generator) }
        }
        return bytes
    }

    /// Base64 with the URL-safe alphabet and no padding (RFC 7636, section 3).
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// An unguessable `state` value (128 bits).
    static func state() -> String { base64URL(Data(bytes(16))) }

    /// The random identifier of one signed-in account (128 bits, lowercase hex). It is the only thing about an account that may
    /// appear in the preferences file, the database or a log.
    static func accountKey() -> String { bytes(16).map { String(format: "%02x", $0) }.joined() }
}

/// A PKCE pair (RFC 7636) with the S256 method.
struct CloudPKCEPair: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let verifier: String
    let challenge: String
    static let method = "S256"

    /// A fresh pair: a 64-character verifier from 48 random bytes.
    static func generate() -> CloudPKCEPair {
        let verifier = CloudRandom.base64URL(Data(CloudRandom.bytes(48)))
        return CloudPKCEPair(verifier: verifier, challenge: challenge(forVerifier: verifier))
    }

    /// `BASE64URL(SHA256(ASCII(verifier)))`.
    static func challenge(forVerifier verifier: String) -> String {
        CloudRandom.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    var description: String { "CloudPKCEPair" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}
