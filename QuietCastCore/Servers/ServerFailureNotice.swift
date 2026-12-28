import Foundation

/// The "this server isn't connected" strip on every screen that browses: what
/// it says and which button it offers. Moved from iOS's `ServerFailureBanner`
/// so Android's Home, Library and Search say the same thing; before, a server
/// that stopped answering on Android emptied its shelves and said nothing.
public struct ServerFailureNotice: Identifiable, Equatable, Sendable {
    /// The connection's id, which `ServerStore.reconnect(id:)` takes.
    public let id: UUID
    public let kind: ServerKind
    public let title: String
    public let message: String
    /// An expired or rejected credential needs the password again, and a
    /// changed certificate needs looking at: both on the server's own page.
    /// Anything else is worth simply retrying.
    public let needsSignIn: Bool

    public var actionTitle: String {
        needsSignIn ? CoreStrings.text("Sign in") : CoreStrings.text("Retry")
    }

    /// Nil unless the connection has failed.
    ///
    /// `signedInByKey` has no default: the sentence about a refused sign-in
    /// names what to type, and a key is not a password.
    public init?(_ connection: ServerStore.Connection, signedInByKey: Bool) {
        guard case let .failed(error) = connection.status else { return nil }
        id = connection.id
        kind = connection.descriptor.kind
        needsSignIn = error.needsServerPage
        title = CoreStrings.text("\(kind.displayName) isn't connected")
        message = if needsSignIn, error.isAuthenticationFailure {
            signedInByKey
                ? ServerErrorText.rejectedKey
                : CoreStrings.text("Your sign-in expired. Enter your password to reconnect.")
        } else {
            ServerErrorText.message(for: error)
        }
    }
}

extension ServerStore {
    /// Every server that is configured and not answering.
    ///
    /// On the store rather than on one view, because three screens need the
    /// same answer and the one that had it was the one where it mattered least.
    public var failedConnections: [Connection] {
        connections.filter {
            if case .failed = $0.status { return true }
            return false
        }
    }

    /// A strip for each of them.
    public var failureNotices: [ServerFailureNotice] {
        connections.compactMap { ServerFailureNotice($0, signedInByKey: signsInByAPIKey($0.id)) }
    }

    /// Whether a saved server is not answering at this moment, for a reason
    /// that waiting may mend: not asked yet, being asked, or tried and not
    /// reached. Not a sign-in that was refused: that server answered, and
    /// what it needs is said on the phone (`ServerFailureNotice`).
    ///
    /// A fact about now, with no patience in it: a server that takes a
    /// second to connect is "not answering" for that second. Whoever says
    /// so to a listener waits first (`CarLibrary.watchServers`).
    public var hasServerNotAnswering: Bool {
        connections.contains { connection in
            switch connection.status {
            case .connected: false
            case .idle, .connecting: true
            case let .failed(error): Self.isWorthRetrying(error)
            }
        }
    }
}
