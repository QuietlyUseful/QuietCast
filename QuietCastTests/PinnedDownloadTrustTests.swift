import Foundation
import Testing
@testable import QuietCastCore

/// A download from a server whose self-signed certificate the listener pinned
/// (pre-submission hardening S2).
///
/// The background session answered no TLS challenge, so a pinned server's
/// downloads got default validation and failed. A background session cannot
/// be driven from a test, so this does the handshake for real on an ordinary
/// session and hands the very challenge it produced to the download manager's
/// own delegate method.
@Suite("Downloads from a pinned server", .serialized)
struct PinnedDownloadTrustTests {

    @Test("A download's TLS challenge is answered with the listener's pin")
    @MainActor
    func downloadsHonourThePin() async throws {
        let server = try LocalTLSServer(identity: .first) { _ in .json("{}") }
        let port = try await server.start()
        defer { server.stop() }

        let pins = PinnedHosts()
        let manager = DownloadManager(
            store: DownloadStore(rootDirectory: URL.temporaryDirectory.appending(path: "qc-tls-\(UUID().uuidString)")),
            pins: pins
        )
        let url = URL(string: "https://127.0.0.1:\(port)/rest/download.view?id=1")!

        // Unpinned: refused by the system's handling, which is a certificate
        // error, never a cancellation.
        let unpinned = try await answer(from: manager, for: url)
        #expect(unpinned.status == nil)
        #expect(unpinned.error == URLError.serverCertificateUntrusted.rawValue)

        // Pinned: the download goes ahead.
        pins.update([PinScope(host: "127.0.0.1", port: Int(port)): try LocalTLSServer.Identity.first.fingerprint()])
        let pinned = try await answer(from: manager, for: url)
        #expect(pinned.status == 200)
    }

    /// Fetches `url` on an ordinary session whose challenges are answered by
    /// the download manager's delegate method.
    @MainActor
    private func answer(from manager: DownloadManager, for url: URL) async throws -> (status: Int?, error: Int?) {
        let engine = manager.backgroundEngine
        let forwarder = ChallengeForwarder { session, challenge, completion in
            engine.urlSession(session, didReceive: challenge, completionHandler: completion)
        }
        let session = URLSession(configuration: .ephemeral, delegate: forwarder, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (_, response) = try await session.data(from: url)
            return ((response as? HTTPURLResponse)?.statusCode, nil)
        } catch let error as URLError {
            return (nil, error.code.rawValue)
        }
    }

}

/// Hands every challenge to a closure: the download manager's delegate
/// method, in `downloadsHonourThePin`.
private final class ChallengeForwarder: NSObject, URLSessionDelegate, @unchecked Sendable {
    typealias Handler = @Sendable (
        URLSession,
        URLAuthenticationChallenge,
        @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) -> Void

    private let handler: Handler

    init(_ handler: @escaping Handler) {
        self.handler = handler
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handler(session, challenge, completionHandler)
    }
}
