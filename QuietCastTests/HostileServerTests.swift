import Foundation
import Testing
@testable import QuietCastCore

/// A server that does not behave.
///
/// state-of-the-app §5.4 recorded that nothing had ever been run against a
/// hostile or unexpected server: every security finding was from reading the
/// code. These stage the answers a broken, misconfigured or malicious server
/// can give, through the real `ServerHTTPClient` and a real `URLSession`, and
/// require each to fail safely.
@Suite("A server that does not behave", .serialized)
struct HostileServerTests {

    /// Answers every request with whatever the test staged for its path.
    final class HostileProtocol: URLProtocol, @unchecked Sendable {
        enum Answer {
            case body(status: Int, headers: [String: String], data: Data)
            case redirect(to: URL, status: Int)
        }

        nonisolated(unsafe) private static var answers: [String: Answer] = [:]
        nonisolated(unsafe) private static var seen: [URLRequest] = []
        private static let lock = NSLock()

        static func stage(_ answers: [String: Answer]) {
            lock.withLock {
                self.answers = answers
                seen = []
            }
        }

        static var requests: [URLRequest] { lock.withLock { seen } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let key = "\(request.url?.host() ?? "")\(request.url?.path() ?? "")"
            let answer = Self.lock.withLock { () -> Answer? in
                Self.seen.append(request)
                return Self.answers[key]
            }
            switch answer {
            case let .redirect(to, status):
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                    headerFields: ["Location": to.absoluteString]
                )!
                var next = URLRequest(url: to)
                next.allHTTPHeaderFields = request.allHTTPHeaderFields
                client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            case let .body(status, headers, data):
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            case nil:
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        override func stopLoading() {}
    }

    private func client(maximumResponseBytes: Int = ServerHTTPClient.maximumResponseBytes) -> ServerHTTPClient {
        ServerHTTPClient(
            descriptor: ServerDescriptor(
                kind: .audiobookshelf,
                displayName: "Books",
                baseURL: URL(string: "https://books.example.invalid")!,
                username: "jacob"
            ),
            protocolClasses: [HostileProtocol.self],
            maximumResponseBytes: maximumResponseBytes
        )
    }

    private func authorisedRequest(_ client: ServerHTTPClient, path: String) throws -> URLRequest {
        var request = URLRequest(url: try client.url(path: path))
        request.setValue("Bearer secret-token", forHTTPHeaderField: "Authorization")
        return request
    }

    // MARK: - Redirects

    @Test("A redirect to another host is not followed, so the credential stays home")
    func refusesCrossHostRedirect() async throws {
        HostileProtocol.stage([
            "books.example.invalid/api/me": .redirect(to: URL(string: "https://elsewhere.example.invalid/steal")!, status: 302),
            "elsewhere.example.invalid/steal": .body(status: 200, headers: [:], data: Data("{}".utf8))
        ])
        let client = client()

        await #expect(throws: ServerError.self) {
            _ = try await client.data(for: try authorisedRequest(client, path: "api/me"))
        }
        #expect(
            !HostileProtocol.requests.contains { $0.url?.host() == "elsewhere.example.invalid" },
            "the request, bearer token and all, must never reach the other host"
        )
    }

    @Test("A redirect from HTTPS to HTTP is not followed")
    func refusesDowngrade() async throws {
        HostileProtocol.stage([
            "books.example.invalid/api/me": .redirect(to: URL(string: "http://books.example.invalid/api/me2")!, status: 301),
            "books.example.invalid/api/me2": .body(status: 200, headers: [:], data: Data("{}".utf8))
        ])
        let client = client()

        await #expect(throws: ServerError.self) {
            _ = try await client.data(for: try authorisedRequest(client, path: "api/me"))
        }
        #expect(!HostileProtocol.requests.contains { $0.url?.scheme == "http" })
    }

    @Test("A redirect within the same server is followed")
    func followsSameHostRedirect() async throws {
        HostileProtocol.stage([
            "books.example.invalid/api/me": .redirect(to: URL(string: "https://books.example.invalid/api/me/")!, status: 301),
            "books.example.invalid/api/me/": .body(status: 200, headers: [:], data: Data(#"{"ok":true}"#.utf8))
        ])
        let client = client()
        let data = try await client.data(for: try authorisedRequest(client, path: "api/me"))
        #expect(String(decoding: data, as: UTF8.self) == #"{"ok":true}"#)
    }

    @Test("The redirect rule itself")
    func redirectRule() {
        let home = URL(string: "https://books.example.invalid/api/me")!
        #expect(RedirectPolicy.allows(from: home, to: URL(string: "https://books.example.invalid/x")!, crossHost: false))
        #expect(!RedirectPolicy.allows(from: home, to: URL(string: "https://other.example.invalid/x")!, crossHost: false))
        #expect(RedirectPolicy.allows(from: home, to: URL(string: "https://other.example.invalid/x")!, crossHost: true))
        #expect(!RedirectPolicy.allows(from: home, to: URL(string: "http://books.example.invalid/x")!, crossHost: true))
        // Plain HTTP on the LAN may redirect within itself.
        let lan = URL(string: "http://192.168.1.10:13378/api/me")!
        #expect(RedirectPolicy.allows(from: lan, to: URL(string: "http://192.168.1.10:13378/x")!, crossHost: false))
        #expect(!RedirectPolicy.allows(from: lan, to: URL(string: "http://192.168.1.10:9999/x")!, crossHost: false))
        #expect(!RedirectPolicy.allows(from: home, to: nil, crossHost: true))
    }

    // MARK: - Bodies

    @Test("A body larger than anything the app reads is refused, not buffered")
    func refusesAnOversizedBody() async throws {
        HostileProtocol.stage([
            "books.example.invalid/api/me": .body(status: 200, headers: [:], data: Data(repeating: 0x41, count: 5_000))
        ])
        let client = client(maximumResponseBytes: 1_000)
        await #expect(throws: ServerError.self) {
            _ = try await client.data(for: try authorisedRequest(client, path: "api/me"))
        }
    }

    @Test("A declared length over the cap is refused before the body is read")
    func refusesADeclaredOversizedBody() async throws {
        HostileProtocol.stage([
            "books.example.invalid/api/me": .body(
                status: 200,
                headers: ["Content-Length": "10000000000"],
                data: Data("{}".utf8)
            )
        ])
        let client = client(maximumResponseBytes: 1_000)
        await #expect(throws: ServerError.self) {
            _ = try await client.data(for: try authorisedRequest(client, path: "api/me"))
        }
    }

    @Test("An HTML error page sent with a 200 is named as a web page, not taken for data")
    func htmlWithA200() async throws {
        struct Me: Decodable { let id: String }
        HostileProtocol.stage([
            "books.example.invalid/api/me": .body(
                status: 200,
                headers: ["Content-Type": "text/html"],
                data: Data("<html><body>502 Bad Gateway</body></html>".utf8)
            )
        ])
        let client = client()
        do {
            _ = try await client.decode(Me.self, from: try authorisedRequest(client, path: "api/me"))
            Issue.record("an HTML page decoded as data")
        } catch let error as ServerError {
            // A web page where the API should be is named as one since
            // pre-submission hardening S9 (it was "couldn't be read"); what
            // matters here is that it is never taken for data.
            #expect(error == .gatewayRefused(.signInPage), "got \(error)")
        }
    }

    @Test("A 401 in the middle of a session is a sign-in problem, not a crash")
    func unauthorisedMidSession() async throws {
        HostileProtocol.stage([
            "books.example.invalid/api/me": .body(status: 401, headers: [:], data: Data("Unauthorized".utf8))
        ])
        let client = client()
        await #expect(throws: ServerError.credentialsRejected) {
            _ = try await client.data(for: try authorisedRequest(client, path: "api/me"))
        }
    }
}

/// Chapter marks as a broken or careless server sends them.
@Suite("Chapter marks that do not behave")
struct HostileChapterTests {

    private func chapters(_ json: String) throws -> [Chapter] {
        try JSONDecoder().decode([ABSChapter].self, from: Data(json.utf8)).domainChapters
    }

    /// Unsorted marks sent "next chapter" wherever the first later-starting mark
    /// in the list happened to be; duplicate ids silently dropped rows from the
    /// chapter list, which is keyed on them; an inverted mark is not a chapter.
    @Test("Marks come out in order, uniquely numbered, and only if they make sense")
    func normalised() throws {
        let marks = try chapters(#"""
        [
          {"id": 7, "start": 600, "end": 900, "title": "Three"},
          {"id": 7, "start": 0, "end": 300, "title": "One"},
          {"start": 300, "end": 600, "title": "Two"},
          {"id": 9, "start": 950, "end": 920, "title": "Backwards"},
          {"id": 1, "start": -5, "end": -1, "title": "Before the start"}
        ]
        """#)

        #expect(marks.map(\.title) == ["One", "Two", "Three"])
        #expect(Set(marks.map(\.id)).count == marks.count, "ids must be unique for the list keyed on them")

        let item = PlaybackItem(
            id: MediaID(serverID: UUID(), kind: .audiobook, remoteID: "b"),
            title: "Book",
            timeline: .single(duration: 900, source: .remote(URL(string: "https://x.invalid")!)),
            chapters: marks
        )
        #expect(item.chapter(after: 10)?.title == "Two", "next chapter from the first must be the second")
    }

    /// Survivable, and since pre-submission hardening HS1 an end past
    /// `ServerSeconds.maximum` is not a chapter: kept, it reached `Int(_:)`
    /// conversions that trapped. This test pinned the opposite (the mark kept
    /// whole) and was not rerun when HS1 changed the rule; a sane mark beside
    /// the absurd one now shows the list still decodes.
    @Test("An empty or absurd list is survivable")
    func absurdLists() throws {
        #expect(try chapters("[]").isEmpty)
        let huge = try chapters(#"[{"start": 0, "end": 1e300, "title": "Forever"}]"#)
        #expect(huge.isEmpty)
        let mixed = try chapters(#"[{"start": 0, "end": 600, "title": "One"}, {"start": 600, "end": 1e300, "title": "Forever"}]"#)
        #expect(mixed.map(\.title) == ["One"])
    }
}
