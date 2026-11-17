import Foundation
import Testing
@testable import QuietCastCore

/// The strip both apps show for a server that isn't connected: what it says
/// and which button it offers. Was iOS's `ServerFailureBanner`; Android
/// showed nothing at all.
@Suite("Server failure notice")
struct ServerFailureNoticeTests {
    private let descriptor = ServerDescriptor(
        kind: .navidrome,
        displayName: "Navidrome",
        baseURL: URL(string: "https://music.example.test")!,
        username: "demo"
    )

    private func connection(_ status: ServerStore.Status) -> ServerStore.Connection {
        ServerStore.Connection(descriptor: descriptor, status: status, capabilities: nil, libraries: [])
    }

    @Test("Nothing to say about a server that is connected or connecting")
    func onlyFailures() {
        #expect(ServerFailureNotice(connection(.connected(at: Date()))) == nil)
        #expect(ServerFailureNotice(connection(.connecting)) == nil)
        #expect(ServerFailureNotice(connection(.idle)) == nil)
    }

    @Test("A server that stopped answering is retried, and named")
    func networkFailureRetries() throws {
        let notice = try #require(ServerFailureNotice(connection(.failed(.network(detail: "timed out")))))
        #expect(!notice.needsSignIn)
        #expect(notice.id == descriptor.id)
        #expect(notice.kind == .navidrome)
        #expect(notice.title.contains("Navidrome"))
        #expect(notice.message == ServerErrorText.message(for: .network(detail: "timed out")))
    }

    @Test("A rejected password goes to the server's page, and says the sign-in expired")
    func rejectedSignInAsksAgain() throws {
        let notice = try #require(ServerFailureNotice(connection(.failed(.credentialsRejected))))
        #expect(notice.needsSignIn)
        #expect(notice.message != ServerErrorText.message(for: .credentialsRejected))
    }

    @Test("A changed certificate goes to the server's page, with its own message")
    func changedCertificateIsLookedAt() throws {
        let error = ServerError.certificateChanged(host: "music.example.test")
        let notice = try #require(ServerFailureNotice(connection(.failed(error))))
        #expect(notice.needsSignIn, "retrying cannot help: only the listener can look at it")
        #expect(notice.message == ServerErrorText.message(for: error))
        #expect(notice.actionTitle != ServerFailureNotice(connection(.failed(.network(detail: "")))).map(\.actionTitle))
    }
}
