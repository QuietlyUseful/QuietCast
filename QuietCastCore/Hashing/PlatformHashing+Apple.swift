#if canImport(CryptoKit)
import CryptoKit
import Foundation

/// The hashing port on Apple platforms: CryptoKit.
enum PlatformHashing {
    static func md5(_ data: Data) -> [UInt8] { Array(Insecure.MD5.hash(data: data)) }
    static func sha256(_ data: Data) -> [UInt8] { Array(SHA256.hash(data: data)) }
}
#endif
