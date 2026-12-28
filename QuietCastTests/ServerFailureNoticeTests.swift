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
        #expect(ServerFailureNotice(connection(.connected(at: Date())), signedInByKey: false) == nil)
        #expect(ServerFailureNotice(connection(.connecting), signedInByKey: false) == nil)
        #expect(ServerFailureNotice(connection(.idle), signedInByKey: false) == nil)
    }

    @Test("A server that stopped answering is retried, and named")
    func networkFailureRetries() throws {
        let notice = try #require(ServerFailureNotice(connection(.failed(.network(detail: "timed out"))), signedInByKey: false))
        #expect(!notice.needsSignIn)
        #expect(notice.id == descriptor.id)
        #expect(notice.kind == .navidrome)
        #expect(notice.title.contains("Navidrome"))
        #expect(notice.message == ServerErrorText.message(for: .network(detail: "timed out")))
    }

    @Test("A rejected password goes to the server's page, and says the sign-in expired")
    func rejectedSignInAsksAgain() throws {
        let notice = try #require(ServerFailureNotice(connection(.failed(.credentialsRejected)), signedInByKey: false))
        #expect(notice.needsSignIn)
        #expect(notice.message != ServerErrorText.message(for: .credentialsRejected))
    }

    @Test("A key that was refused is not called a password")
    func rejectedKeyIsCalledAKey() throws {
        let refused = connection(.failed(.credentialsRejected))
        let byKey = try #require(ServerFailureNotice(refused, signedInByKey: true))
        let byPassword = try #require(ServerFailureNotice(refused, signedInByKey: false))
        #expect(byKey.needsSignIn)
        #expect(byKey.message == ServerErrorText.rejectedKey)
        #expect(byKey.message != byPassword.message)
        // Only a refusal: a server that is not answering says the same either way.
        let away = connection(.failed(.network(detail: "timed out")))
        #expect(ServerFailureNotice(away, signedInByKey: true)?.message
            == ServerFailureNotice(away, signedInByKey: false)?.message)
        #expect(ServerConnectionSummary.text(for: refused, signedInByKey: true) == ServerErrorText.rejectedKey)
        #expect(ServerConnectionSummary.text(for: refused, signedInByKey: false)
            == ServerErrorText.message(for: .credentialsRejected))
    }

    @Test("A changed certificate goes to the server's page, with its own message")
    func changedCertificateIsLookedAt() throws {
        let error = ServerError.certificateChanged(host: "music.example.test")
        let notice = try #require(ServerFailureNotice(connection(.failed(error)), signedInByKey: false))
        #expect(notice.needsSignIn, "retrying cannot help: only the listener can look at it")
        #expect(notice.message == ServerErrorText.message(for: error))
        #expect(notice.actionTitle != ServerFailureNotice(connection(.failed(.network(detail: ""))), signedInByKey: false).map(\.actionTitle))
    }
}
