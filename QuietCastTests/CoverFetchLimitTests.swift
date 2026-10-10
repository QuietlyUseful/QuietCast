import Foundation
import Testing
@testable import QuietCastCore

/// A cover fetch has an end (pre-submission hardening TR1).
///
/// `PinnedURLSession.data(from:)` read every cover with `data(for:)`, which
/// buffers whatever arrives: one endless answer from a broken or hostile
/// server and the app was killed for memory, again at the next cover. And the
/// session's resource timeout was the default seven days.
@Suite("Cover fetches are bounded", .serialized)
struct CoverFetchLimitTests {

    /// Streams a megabyte at a time, as many as it is told, declaring no length.
    final class EndlessProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var megabytes = 64
        nonisolated(unsafe) static var declaredLength: Int?
        nonisolated(unsafe) static var sent = 0
        private static let lock = NSLock()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let (count, declared) = Self.lock.withLock { (Self.megabytes, Self.declaredLength) }
            var headers = ["Content-Type": "image/jpeg"]
            if let declared { headers["Content-Length"] = String(declared) }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let chunk = Data(count: 1_024 * 1_024)
            for _ in 0..<count {
                client?.urlProtocol(self, didLoad: chunk)
                Self.lock.withLock { Self.sent += chunk.count }
            }
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EndlessProtocol.self]
        return URLSession(configuration: configuration)
    }

    @Test("An endless cover is cut off at the limit rather than read whole")
    func endlessBodyIsCutOff() async throws {
        EndlessProtocol.megabytes = 64
        EndlessProtocol.declaredLength = nil
        let session = session()
        defer { session.invalidateAndCancel() }
        await #expect(throws: URLError.self) {
            _ = try await PinnedURLSession.bounded(
                URLRequest(url: URL(string: "https://music.example.test/rest/getCoverArt.view?id=1")!),
                in: session,
                limit: 1_000_000
            )
        }
    }

    @Test("A cover that declares more than the limit is refused before it is read")
    func declaredOversizeIsRefused() async throws {
        EndlessProtocol.megabytes = 2
        EndlessProtocol.declaredLength = 2 * 1_024 * 1_024
        let session = session()
        defer { session.invalidateAndCancel() }
        await #expect(throws: URLError.self) {
            _ = try await PinnedURLSession.bounded(
                URLRequest(url: URL(string: "https://music.example.test/rest/getCoverArt.view?id=1")!),
                in: session,
                limit: 1_000_000
            )
        }
    }

    @Test("An ordinary cover is read whole")
    func ordinaryCoverIsRead() async throws {
        EndlessProtocol.megabytes = 1
        EndlessProtocol.declaredLength = nil
        let session = session()
        defer { session.invalidateAndCancel() }
        let (data, _) = try await PinnedURLSession.bounded(
            URLRequest(url: URL(string: "https://music.example.test/rest/getCoverArt.view?id=1")!),
            in: session,
            limit: 2_000_000
        )
        #expect(data.count == 1_024 * 1_024)
    }

    @Test("The shared session cannot hold a fetch for days")
    func sharedSessionHasTimeouts() {
        let configuration = PinnedURLSession.shared.configuration
        #expect(configuration.timeoutIntervalForResource <= 60)
        #expect(configuration.timeoutIntervalForRequest <= 20)
    }
}
