import Foundation
import Testing
@testable import QuietCastCore

/// The hashing port (docs/android/shared-code.md §3). A wrong MD5 is every
/// Navidrome sign-in refused; a wrong SHA-256 is every pinned server
/// distrusted, or worse, a pin that matches the wrong certificate.
@Suite("The hashing port")
struct HashingTests {

    /// Each adapter Core can be built with: the platform's (CryptoKit on
    /// iOS) and Core's own, which is Android's.
    enum Adapter: String, CaseIterable, CustomTestStringConvertible {
        case platform, swift
        var testDescription: String { rawValue }

        func md5(_ data: Data) -> [UInt8] {
            self == .platform ? Hashing.md5(data) : SwiftDigests.md5(Array(data))
        }
        func sha256(_ data: Data) -> [UInt8] {
            self == .platform ? Hashing.sha256(data) : SwiftDigests.sha256(Array(data))
        }
    }

    private static let millionA = Data(repeating: UInt8(ascii: "a"), count: 1_000_000)

    @Test("MD5 gives RFC 1321's answers", arguments: Adapter.allCases)
    func md5Vectors(_ adapter: Adapter) {
        let vectors: [(String, String)] = [
            ("", "d41d8cd98f00b204e9800998ecf8427e"),
            ("a", "0cc175b9c0f1b6a831c399e269772661"),
            ("abc", "900150983cd24fb0d6963f7d28e17f72"),
            ("message digest", "f96b697d7cb7938d525a2f31aaf161d0"),
            ("abcdefghijklmnopqrstuvwxyz", "c3fcd3d76192e4007dfb496cca67e13b"),
            ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "d174ab98d277d9f5a5611c2c9f419d9f"),
            (String(repeating: "1234567890", count: 8), "57edf4a22be3c955ac49da2e2107b67a"),
        ]
        for (input, expected) in vectors {
            #expect(Hashing.hex(adapter.md5(Data(input.utf8))) == expected, "md5(\"\(input)\")")
        }
    }

    @Test("SHA-256 gives FIPS 180's answers", arguments: Adapter.allCases)
    func sha256Vectors(_ adapter: Adapter) {
        let vectors: [(Data, String)] = [
            (Data(), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            (Data("abc".utf8), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            (Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8),
             "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"),
            (Self.millionA, "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"),
        ]
        for (input, expected) in vectors {
            #expect(Hashing.hex(adapter.sha256(input)) == expected, "sha256 of \(input.count) bytes")
        }
    }

    /// Padding is where a hand-written digest goes wrong: 55, 56 and 64 bytes
    /// fall either side of a block's length field.
    @Test("Core's own digests agree with the platform's at every length a block can end on")
    func swiftMatchesPlatform() {
        var generator = SystemRandomNumberGenerator()
        for length in 0...200 {
            let data = Data((0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) })
            #expect(SwiftDigests.md5(Array(data)) == Hashing.md5(data), "md5, \(length) bytes")
            #expect(SwiftDigests.sha256(Array(data)) == Hashing.sha256(data), "sha256, \(length) bytes")
        }
    }

    @Test("A pin reads as openssl prints it, and a token as Subsonic's documentation does")
    func formats() {
        #expect(Hashing.hex([0x0a, 0xff, 0x10], uppercase: true, separator: ":") == "0A:FF:10")
        #expect(Hashing.hex([]) == "")
        // The worked example in Subsonic's API documentation.
        #expect(SubsonicAuth.token(password: "sesame", salt: "c19b2d") == "26719a1196d2a940705a59634eb18eab")
    }
}
