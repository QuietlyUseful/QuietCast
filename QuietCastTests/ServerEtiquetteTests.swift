import Foundation
import Testing
@testable import QuietCastCore

/// How the app behaves towards someone else's small server
/// (pre-submission hardening C5).
@Suite("Server etiquette", .serialized)
struct ServerEtiquetteTests {

    @Test("The User-Agent names the real version and where to find the app")
    func userAgentIsHonest() {
        let agent = ServerHTTPClient.userAgent
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        #expect(agent.hasPrefix("QuietCast/\(version ?? "1") "))
        #expect(agent.contains("+https://quietlyuseful.co.uk/quietcast/"))
        #expect(!agent.contains("0.1"), "the first build's placeholder")
    }

    @Test("A short Retry-After on a 429 or 503 is waited for; a long one, or any other status, is not")
    func retryAfterParsing() {
        func response(_ status: Int, _ header: String?) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string: "https://music.example.test")!, statusCode: status, httpVersion: "HTTP/1.1",
                            headerFields: header.map { ["Retry-After": $0] } ?? [:])!
        }
        #expect(ServerHTTPClient.retryAfter(response(503, "2")) == 2)
        #expect(ServerHTTPClient.retryAfter(response(429, "0")) == 0)
        #expect(ServerHTTPClient.retryAfter(response(503, "120")) == nil)
        #expect(ServerHTTPClient.retryAfter(response(500, "2")) == nil)
        #expect(ServerHTTPClient.retryAfter(response(503, nil)) == nil)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(ServerHTTPClient.retryAfter(response(503, "Fri, 15 Jan 2027 08:00:05 GMT"), now: now) == 5)
    }

    /// Answers 503 with `Retry-After: 1` the first time, then 200.
    final class BusyProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var requests = 0
        private static let lock = NSLock()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let count = Self.lock.withLock { () -> Int in Self.requests += 1; return Self.requests }
            let busy = count == 1
            let response = HTTPURLResponse(
                url: request.url!, statusCode: busy ? 503 : 200, httpVersion: "HTTP/1.1",
                headerFields: busy ? ["Retry-After": "1"] : ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data((busy ? "busy" : "{}").utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func client() -> ServerHTTPClient {
        BusyProtocol.requests = 0
        return ServerHTTPClient(
            descriptor: ServerDescriptor(kind: .audiobookshelf, displayName: "Books", baseURL: URL(string: "https://books.example.test")!, username: "jacob"),
            protocolClasses: [BusyProtocol.self]
        )
    }

    @Test("A busy server is asked once more, after the wait it named")
    func busyServerIsAskedAgain() async throws {
        let client = client()
        let started = Date()
        let body = try await client.data(for: URLRequest(url: try client.url(path: "api/libraries")))
        #expect(String(decoding: body, as: UTF8.self) == "{}")
        #expect(BusyProtocol.requests == 2)
        #expect(Date().timeIntervalSince(started) >= 0.9, "it waited as long as it was asked")
    }

    @Test("A request that changes something is never sent twice")
    func postIsNotRepeated() async throws {
        let client = client()
        var request = URLRequest(url: try client.url(path: "api/me/progress/1"))
        request.httpMethod = "PATCH"
        await #expect(throws: ServerError.self) { _ = try await client.data(for: request) }
        #expect(BusyProtocol.requests == 1)
    }
}
