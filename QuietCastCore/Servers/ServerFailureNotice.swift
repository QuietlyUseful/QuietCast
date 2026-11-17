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
    public init?(_ connection: ServerStore.Connection) {
        guard case let .failed(error) = connection.status else { return nil }
        id = connection.id
        kind = connection.descriptor.kind
        needsSignIn = error.needsServerPage
        title = CoreStrings.text("\(kind.displayName) isn't connected")
        message = needsSignIn && error.isAuthenticationFailure
            ? CoreStrings.text("Your sign-in expired. Enter your password to reconnect.")
            : ServerErrorText.message(for: error)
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
        connections.compactMap(ServerFailureNotice.init)
    }
}
