#if !canImport(CryptoKit)
import Foundation

/// The hashing port where there is no CryptoKit (Android): Core's own.
enum PlatformHashing {
    static func md5(_ data: Data) -> [UInt8] { SwiftDigests.md5(Array(data)) }
    static func sha256(_ data: Data) -> [UInt8] { SwiftDigests.sha256(Array(data)) }
}
#endif
