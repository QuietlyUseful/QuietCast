import Foundation
import Testing
@testable import QuietCastCore

/// Android's credential store (docs/android/shared-code.md §3), held to
/// `CredentialStoring`'s contract on both platforms with a stand-in for the
/// Keystore's sealing. The Kotlin sealing itself is the device's.
@Suite("Sign-ins kept sealed in files")
struct EncryptedFileCredentialStoreTests {

    /// Authenticated like AES-GCM: a marker, the bytes turned over, and a
    /// checksum, so an altered file does not open.
    struct StandInSealing: CredentialSealing {
        static let marker = Data("SEALED1".utf8)

        func seal(_ plaintext: Data) throws -> Data {
            let turned = Data(plaintext.map { $0 ^ 0x5A })
            return Self.marker + turned + Data([Self.checksum(turned)])
        }

        func open(_ sealed: Data) -> Data? {
            guard sealed.count > Self.marker.count, sealed.prefix(Self.marker.count) == Self.marker else { return nil }
            let body = sealed.dropFirst(Self.marker.count).dropLast()
            guard sealed.last == Self.checksum(Data(body)) else { return nil }
            return Data(body.map { $0 ^ 0x5A })
        }

        static func checksum(_ data: Data) -> UInt8 { data.reduce(0) { $0 &+ $1 } }
    }

    private func make() -> (EncryptedFileCredentialStore, URL) {
        let directory = URL.temporaryDirectory.appending(path: "qc-credentials-\(UUID().uuidString)")
        return (EncryptedFileCredentialStore(directory: directory, sealing: StandInSealing()), directory)
    }

    @Test("Every kind of sign-in comes back as it went in")
    func roundTrip() throws {
        let (store, directory) = make()
        defer { try? FileManager.default.removeItem(at: directory) }
        let credentials: [ServerCredential] = [.password("correct horse"), .apiKey("key-123"), .bearerToken("eyJ.token")]
        var ids: [UUID] = []
        for credential in credentials {
            let id = UUID()
            ids.append(id)
            try store.save(credential, for: id)
        }
        for (id, credential) in zip(ids, credentials) {
            #expect(try store.credential(for: id) == credential)
        }
        #expect(try store.storedServerIDs() == Set(ids))
    }

    @Test("What is on disk is sealed: the password is not in the file")
    func sealedOnDisk() throws {
        let (store, directory) = make()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        try store.save(.password("correct horse battery staple"), for: id)

        let file = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let bytes = try Data(contentsOf: file)
        #expect(bytes.range(of: Data("correct horse".utf8)) == nil)
        #expect(bytes.prefix(StandInSealing.marker.count) == StandInSealing.marker)
    }

    @Test("Saving again replaces, and deleting forgets")
    func replaceAndDelete() throws {
        let (store, directory) = make()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        try store.save(.password("old"), for: id)
        try store.save(.password("new"), for: id)
        #expect(try store.credential(for: id) == .password("new"))

        try store.delete(for: id)
        #expect(try store.credential(for: id) == nil)
        #expect(try store.storedServerIDs().isEmpty)
        try store.delete(for: id)  // twice is fine
    }

    /// The key can be lost, by a restore onto another device or the Keystore
    /// being cleared, with the file left behind. That is a sign-in to ask for
    /// again, never a crash.
    @Test("A file that will not open reads as no sign-in")
    func tamperedFileIsNoCredential() throws {
        let (store, directory) = make()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        try store.save(.password("secret"), for: id)
        let file = directory.appending(path: "\(id.uuidString).sealed")
        var bytes = try Data(contentsOf: file)
        bytes[bytes.count / 2] ^= 0xFF
        try bytes.write(to: file)

        #expect(try store.credential(for: id) == nil)
    }

    /// Only what the key sealed is trusted: a sign-in written into the
    /// folder in the clear, by anything else, is not one.
    @Test("A file that was never sealed is not taken for a sign-in")
    func unsealedFileIsNoCredential() throws {
        let (store, directory) = make()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        try store.save(.password("real"), for: id)
        try JSONEncoder().encode(ServerCredential.password("planted"))
            .write(to: directory.appending(path: "\(id.uuidString).sealed"))

        #expect(try store.credential(for: id) == nil)
    }

    @Test("Nothing saved is nothing found, before the folder exists")
    func emptyStore() throws {
        let (store, _) = make()
        #expect(try store.credential(for: UUID()) == nil)
        #expect(try store.storedServerIDs().isEmpty)
    }

    @Test("Files that are not sign-ins are not counted as servers")
    func strayFilesIgnored() throws {
        let (store, directory) = make()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        try store.save(.apiKey("k"), for: id)
        try Data("x".utf8).write(to: directory.appending(path: "notes.txt"))
        try Data("x".utf8).write(to: directory.appending(path: "not-a-uuid.sealed"))
        try Data("x".utf8).write(to: directory.appending(path: "\(UUID().uuidString).backup"))
        #expect(try store.storedServerIDs() == [id])
    }
}
