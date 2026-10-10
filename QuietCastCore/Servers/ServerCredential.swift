import Foundation

/// The secret half of a server connection.
///
/// Kept separate from `ServerDescriptor` on purpose: the descriptor is safe to
/// persist in plain storage, log, and show in a diagnostics screen. This is not,
/// and only ever lives in the Keychain.
public enum ServerCredential: Hashable, Codable, Sendable {
    /// Subsonic classic auth. The password is stored, not a derived token,
    /// because the protocol re-salts on every request.
    case password(String)
    /// OpenSubsonic API key, where the server advertises the extension.
    case apiKey(String)
    /// Audiobookshelf bearer token from `POST /login`.
    ///
    /// Long-lived on older servers. Kept as its own case so credentials saved
    /// before refresh support still decode.
    case bearerToken(String)

    /// Audiobookshelf 2.26+, where the access token is short-lived (hours) and
    /// comes with a refresh token.
    ///
    /// Storing only the access token is what broke sign-in a day after
    /// connecting: it expired, nothing could renew it, and every request began
    /// returning 401.
    case audiobookshelfTokens(access: String, refresh: String?)

    /// Never include the secret, **or anything measured from it**. Used in logs
    /// and diagnostics, and logged as `.public` by `ServerStore.commit`.
    ///
    /// It gave the secret's length, "password (12 characters)", which is not
    /// the password but is a clue to it: it fixes the one thing a guesser
    /// otherwise has to search over, in a line any sysdiagnose carries. The
    /// kind of credential is all a log has ever needed.
    public var redactedDescription: String {
        switch self {
        case .password: "password"
        case .apiKey: "API key"
        case .bearerToken: "bearer token"
        case let .audiobookshelfTokens(_, refresh):
            "access token\(refresh == nil ? ", no refresh" : " with refresh")"
        }
    }

    public var secret: String {
        switch self {
        case let .password(value), let .apiKey(value), let .bearerToken(value): value
        case let .audiobookshelfTokens(access, _): access
        }
    }

    /// The token to send as `Authorization: Bearer`, if this credential has one.
    public var accessToken: String? {
        switch self {
        case let .bearerToken(token): token
        case let .audiobookshelfTokens(access, _): access
        case .password, .apiKey: nil
        }
    }

    public var refreshToken: String? {
        if case let .audiobookshelfTokens(_, refresh) = self { return refresh }
        return nil
    }
}

/// Storage for server secrets.
///
/// A protocol so tests can run against an in-memory double — the real Keychain
/// needs an entitled, signed process and is not available to `swift test`.
public protocol CredentialStoring: Sendable {
    func credential(for serverID: UUID) throws -> ServerCredential?
    func save(_ credential: ServerCredential, for serverID: UUID) throws
    func delete(for serverID: UUID) throws
    /// Every server id this store currently holds a secret for.
    ///
    /// Exists so orphans can be found. **Keychain items outlive the app** —
    /// deleting QuietCast from a phone does not remove them, and neither does
    /// anything that loses the descriptor list while the secrets stay behind.
    /// Without a way to enumerate, a password for a server the user removed
    /// (or for an install they deleted months ago) sits on the device with
    /// nothing able to name it, let alone clear it. See
    /// `ServerStore.discardOrphanedCredentials`.
    func storedServerIDs() throws -> Set<UUID>
}

/// In-memory double for tests and previews.
public final class InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
    private var storage: [UUID: ServerCredential] = [:]
    private let lock = NSLock()

    public init(seed: [UUID: ServerCredential] = [:]) {
        storage = seed
    }

    public func credential(for serverID: UUID) throws -> ServerCredential? {
        lock.lock()
        defer { lock.unlock() }
        return storage[serverID]
    }

    public func save(_ credential: ServerCredential, for serverID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[serverID] = credential
    }

    public func delete(for serverID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: serverID)
    }

    public func storedServerIDs() throws -> Set<UUID> {
        lock.lock()
        defer { lock.unlock() }
        return Set(storage.keys)
    }
}
