import Foundation

/// Seals and opens a secret with a key that never leaves the platform's key
/// store: on Android an AES-GCM key in the Android Keystore
/// (`:platform`, `KeystoreSealing`). Authenticated: what was tampered with
/// does not open.
public protocol CredentialSealing: Sendable {
    func seal(_ plaintext: Data) throws -> Data
    /// `nil` for anything that does not open: tampered, sealed under another
    /// key, or not sealed at all.
    func open(_ sealed: Data) -> Data?
}

/// A server's secret, one sealed file per server in `directory`.
///
/// Android's counterpart to `KeychainCredentialStore`: the directory is the
/// app's no-backup files, so a backup cannot carry a password off the device,
/// and the key that seals it lives in the Keystore, so the file alone is no
/// use to anyone. Written for every platform, so the shared suite can hold it
/// to `CredentialStoring`'s contract with a stand-in sealer.
public final class EncryptedFileCredentialStore: CredentialStoring, @unchecked Sendable {
    private let directory: URL
    private let sealing: any CredentialSealing
    private let lock = NSLock()
    private let log = QuietLog(category: "credentials")

    public init(directory: URL, sealing: any CredentialSealing) {
        self.directory = directory
        self.sealing = sealing
    }

    public func credential(for serverID: UUID) throws -> ServerCredential? {
        lock.lock()
        defer { lock.unlock() }
        guard let sealed = try? Data(contentsOf: file(for: serverID)) else { return nil }
        // A file that will not open or decode is a sign-in to ask for again,
        // not a crash: the key can be lost (a restore onto another device,
        // the Keystore cleared) and the file left behind.
        guard let opened = sealing.open(sealed),
              let credential = try? JSONDecoder().decode(ServerCredential.self, from: opened)
        else {
            log.error("A saved sign-in would not open; it will be asked for again")
            return nil
        }
        return credential
    }

    public func save(_ credential: ServerCredential, for serverID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sealed = try sealing.seal(try JSONEncoder().encode(credential))
        try sealed.write(to: file(for: serverID), options: .atomic)
    }

    public func delete(for serverID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        for url in [file(for: serverID), headersFile(for: serverID)]
        where FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: url)
        }
    }

    public func requestHeaders(for serverID: UUID) throws -> [RequestHeader] {
        lock.lock()
        defer { lock.unlock() }
        guard let sealed = try? Data(contentsOf: headersFile(for: serverID)),
              let opened = sealing.open(sealed),
              let headers = try? JSONDecoder().decode([RequestHeader].self, from: opened)
        else { return [] }
        return headers
    }

    public func saveRequestHeaders(_ headers: [RequestHeader], for serverID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        let url = headersFile(for: serverID)
        guard !headers.isEmpty else {
            if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                try FileManager.default.removeItem(at: url)
            }
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sealed = try sealing.seal(try JSONEncoder().encode(headers))
        try sealed.write(to: url, options: .atomic)
    }

    public func storedServerIDs() throws -> Set<UUID> {
        lock.lock()
        defer { lock.unlock() }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return Set(names.compactMap { name in
            // Headers left with no sign-in are swept as a sign-in is.
            for suffix in [".headers.sealed", ".sealed"] where name.hasSuffix(suffix) {
                return UUID(uuidString: String(name.dropLast(suffix.count)))
            }
            return nil
        })
    }

    private func file(for serverID: UUID) -> URL {
        directory.appending(path: "\(serverID.uuidString).sealed")
    }

    private func headersFile(for serverID: UUID) -> URL {
        directory.appending(path: "\(serverID.uuidString).headers.sealed")
    }
}
