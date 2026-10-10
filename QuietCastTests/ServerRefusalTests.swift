import Foundation
import Testing
@testable import QuietCastCore

/// What a listener is told when the server says no.
///
/// Subsonic answers a refused request with HTTP 200 and a `failed` envelope,
/// so the refusal is only found while the body is being decoded, and it is
/// thrown from there as the `ServerError` it is. `ServerHTTPClient.decode`
/// caught everything thrown during decoding and reported it as a body that
/// could not be read, so every such refusal reached the screen as
///
///     The server's response couldn't be read. credentialsRejected
///
/// which is the name of a Swift enum case, said to a person, about a
/// response that was read perfectly well (seen on an artist's page against
/// Navidrome's public demo, 2026-10-02). The tests that covered the mapping
/// decoded with a bare `JSONDecoder` and never went through the client, so
/// they passed throughout.
@Suite("What the server refused", .serialized)
struct ServerRefusalTests {

    /// Answers one canned body per path. Anything else is a 404.
    final class RefusingProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) private static var bodies: [String: String] = [:]
        private static let lock = NSLock()

        static func install(_ bodies: [String: String]) {
            lock.withLock { self.bodies = bodies }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let path = request.url?.path() ?? ""
            let body = Self.lock.withLock { Self.bodies[path] }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: body == nil ? 404 : 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data((body ?? "{}").utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func server() -> NavidromeServer {
        NavidromeServer(
            descriptor: ServerDescriptor(
                kind: .navidrome,
                displayName: "Test",
                baseURL: URL(string: "https://example.invalid")!,
                username: "demo"
            ),
            credential: .password("demo"),
            protocolClasses: [RefusingProtocol.self]
        )
    }

    private func refusal(code: Int, message: String) -> String {
        #"""
        {"subsonic-response":{"status":"failed","version":"1.16.1",
         "error":{"code":\#(code),"message":"\#(message)"}}}
        """#
    }

    @Test("Rejected credentials are reported as rejected credentials")
    func credentialRefusalSurvivesDecoding() async {
        RefusingProtocol.install([
            "/rest/getArtist.view": refusal(code: 40, message: "Wrong username or password")
        ])
        let server = server()

        await #expect(throws: ServerError.credentialsRejected) {
            _ = try await server.browse(BrowseRequest(target: .artist(id: "ar1"), offset: 0, limit: 60))
        }
    }

    @Test("Any other refusal keeps its code and the server's own words")
    func otherRefusalsKeepTheServersWords() async {
        RefusingProtocol.install([
            "/rest/getArtist.view": refusal(code: 70, message: "Artist not found")
        ])
        let server = server()

        await #expect(throws: ServerError.remote(code: 70, message: "Artist not found")) {
            _ = try await server.browse(BrowseRequest(target: .artist(id: "gone"), offset: 0, limit: 60))
        }
    }

    /// The guard on the other side: a body that really is not what was asked
    /// for must still say so.
    @Test("A body in the wrong shape is still reported as unreadable")
    func malformedBodiesAreStillDecodingFailures() async {
        RefusingProtocol.install([
            "/rest/getArtist.view": #"{"subsonic-response":{"status":"ok","version":"1.16.1","artist":42}}"#
        ])
        let server = server()

        do {
            _ = try await server.browse(BrowseRequest(target: .artist(id: "ar1"), offset: 0, limit: 60))
            Issue.record("A malformed body decoded")
        } catch let error as ServerError {
            guard case .decoding = error else {
                Issue.record("Expected a decoding failure, got \(error)")
                return
            }
        } catch {
            Issue.record("Expected a ServerError, got \(error)")
        }
    }
}
