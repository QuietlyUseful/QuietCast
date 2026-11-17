import Foundation

/// The two digests Core takes: MD5 for Subsonic's token (`md5(password +
/// salt)`, which the protocol fixes) and SHA-256 for a certificate's pin.
/// The hashing port (docs/android/shared-code.md §3): CryptoKit on Apple
/// platforms, `SwiftDigests` on Android, which has no CryptoKit and this
/// project takes no swift-crypto. `HashingTests` holds the two to each other
/// byte for byte, and both to the published test vectors.
public enum Hashing {
    public static func md5(_ data: Data) -> [UInt8] { PlatformHashing.md5(data) }
    public static func sha256(_ data: Data) -> [UInt8] { PlatformHashing.sha256(data) }

    /// Two hex digits a byte, optionally joined (`AB:CD`, as `openssl x509
    /// -fingerprint` prints a pin). Not `String(format:)`: the same answer on
    /// every platform and locale.
    public static func hex(_ bytes: [UInt8], uppercase: Bool = false, separator: String = "") -> String {
        let digits = Array(uppercase ? "0123456789ABCDEF" : "0123456789abcdef")
        return bytes.map { String([digits[Int($0 >> 4)], digits[Int($0 & 0x0f)]]) }
            .joined(separator: separator)
    }
}
