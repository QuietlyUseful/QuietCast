#if canImport(Security)
import Foundation
import Security

/// Keychain-backed storage for server secrets.
///
/// Items are stored as `kSecClassGenericPassword` under a single service, keyed
/// by server UUID, with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`:
///
/// - *AfterFirstUnlock* because playback and sync run in the background, where a
///   `WhenUnlocked` item would be unreadable and progress would silently stop
///   uploading.
/// - *ThisDeviceOnly* because these credentials reach a server on the user's own
///   network. Syncing them to iCloud would put a home-LAN password somewhere the
///   user did not ask for it, and re-entering it on a new device is cheap.
public struct KeychainCredentialStore: CredentialStoring {
    private let service: String

    public init(service: String = "uk.co.quietlyuseful.quietcast.servers") {
        self.service = service
    }

    public func credential(for serverID: UUID) throws -> ServerCredential? {
        var query = baseQuery(for: serverID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        switch status {
        case errSecSuccess:
            guard let data = result as? Data else {
                throw KeychainError.unexpectedFormat
            }
            return try JSONDecoder().decode(ServerCredential.self, from: data)
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError.status(status)
        }
    }

    public func save(_ credential: ServerCredential, for serverID: UUID) throws {
        let data = try JSONEncoder().encode(credential)
        let query = baseQuery(for: serverID)

        let updates: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        if updateStatus == errSecSuccess { return }

        guard updateStatus == errSecItemNotFound else {
            throw KeychainError.status(updateStatus)
        }

        var insert = query
        insert.merge(updates) { _, new in new }
        let addStatus = SecItemAdd(insert as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.status(addStatus)
        }
    }

    public func delete(for serverID: UUID) throws {
        // The headers first: if the sign-in then fails to go, the next sweep
        // finds it; the other way round leaves a gateway's token with no
        // server, found only by `storedServerIDs` reading both.
        for query in [headersQuery(for: serverID), baseQuery(for: serverID)] {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainError.status(status)
            }
        }
    }

    // MARK: - Request headers (1.4, F12)

    public func requestHeaders(for serverID: UUID) throws -> [RequestHeader] {
        var query = headersQuery(for: serverID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw KeychainError.unexpectedFormat }
            return try JSONDecoder().decode([RequestHeader].self, from: data)
        case errSecItemNotFound:
            return []
        default:
            throw KeychainError.status(status)
        }
    }

    public func saveRequestHeaders(_ headers: [RequestHeader], for serverID: UUID) throws {
        let query = headersQuery(for: serverID)
        guard !headers.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainError.status(status)
            }
            return
        }
        let updates: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(headers),
            // As the sign-in: a download in the background sends them while
            // the phone is locked, and they never leave this device.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw KeychainError.status(updateStatus) }

        var insert = query
        insert.merge(updates) { _, new in new }
        let addStatus = SecItemAdd(insert as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw KeychainError.status(addStatus) }
    }

    public func storedServerIDs() throws -> Set<UUID> {
        try accounts(in: service).union(try accounts(in: headersService))
    }

    private func accounts(in service: String) throws -> Set<UUID> {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true
        ]

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            // Attributes only — `kSecReturnData` is deliberately not asked for,
            // so finding orphans never pulls a single secret into memory.
            let items = result as? [[String: Any]] ?? []
            return Set(
                items.compactMap { $0[kSecAttrAccount as String] as? String }
                    .compactMap(UUID.init(uuidString:))
            )
        case errSecItemNotFound:
            return []
        default:
            throw KeychainError.status(status)
        }
    }

    private func baseQuery(for serverID: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: serverID.uuidString
        ]
    }

    /// A service of their own, so the sign-in's item is one value as it
    /// always was and a renewal never has to carry them.
    private var headersService: String { service + ".headers" }

    private func headersQuery(for serverID: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: headersService,
            kSecAttrAccount as String: serverID.uuidString
        ]
    }

    enum KeychainError: Error, LocalizedError {
        case status(OSStatus)
        case unexpectedFormat

        var errorDescription: String? {
            switch self {
            case let .status(status):
                let message = SecCopyErrorMessageString(status, nil) as String? ?? "code \(status)"
                return CoreStrings.text("Keychain error: \(message)")
            case .unexpectedFormat:
                return CoreStrings.text("The stored credential could not be read.")
            }
        }
    }
}
#endif

#if canImport(Security)
public enum PlatformCredentials {
    public static func store() -> any CredentialStoring { KeychainCredentialStore() }
    /// Music Assistant's token. Apart from the servers', whose store clears out
    /// any id that is not a saved server's.
    public static func speakers() -> any CredentialStoring {
        KeychainCredentialStore(service: "uk.co.quietlyuseful.quietcast.musicassistant")
    }
}
#endif
