import CryptoKit
import Foundation

/// Lint’s per-process llama-server key. 32 random bytes in base64url (43 characters).
///
/// Printing one never shows it, so a key that ends up in a log line or an error by mistake does not leak.
public struct LocalServerKey: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let value: String

    public init(value: String) {
        self.value = value
    }

    public static func generate() -> LocalServerKey {
        let bytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let base64URL = bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return LocalServerKey(value: base64URL)
    }

    public var description: String { "LocalServerKey(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}
