import Foundation
import Testing
@testable import QuietCastCore

/// Every Audiobookshelf request renews an expired access token once.
///
/// **The fault.** Audiobookshelf 2.26 and later can issue short-lived access
/// tokens (an hour, measured on audiobooks.dev) beside a refresh token.
/// `perform` renews on a 401, and four requests did not go through it: the play
/// session, which every play and every download of a book or episode starts
/// with; the progress push; and both bookmark writes. So on a server that
/// withholds the legacy long-lived token, an hour after signing in, browsing
/// carried on working while playing, downloading and syncing all failed with
/// "Sign-in expired".
@Suite("Audiobookshelf token renewal", .serialized)
struct AudiobookshelfTokenRenewalTests {

    /// A server whose access token has expired: it refuses `Bearer old`,
    /// hands out `new` at `/auth/refresh`, and accepts `Bearer new`.
    final class ExpiringTokenProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) private static var log: [String] = []
        private static let lock = NSLock()

        static func reset() { lock.withLock { log = [] } }
        static var requests: [String] { lock.withLock { log } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let path = request.url?.path() ?? ""
            let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
            Self.lock.withLock { Self.log.append("\(request.httpMethod ?? "GET") \(path) \(auth)") }

            let (status, body): (Int, String)
            if path == "/api/libraries" {
                // Answered on any token, so a test can fill the library cache
                // the way connecting does, before the token runs out.
                (status, body) = (200, #"{"libraries":[{"id":"lib-1","name":"Audiobooks","mediaType":"book"}]}"#)
            } else if path == "/auth/refresh" {
                (status, body) = (200, #"{"user":{"accessToken":"new","refreshToken":"refresh-2"}}"#)
            } else if auth != "Bearer new" {
                (status, body) = (401, "Unauthorized")
            } else if path.hasSuffix("/play") {
                (status, body) = (200, #"""
                {"id":"s1","duration":600,"audioTracks":[{"index":0,"startOffset":0,"duration":600,"contentUrl":"/file/0.m4b"}],"chapters":[]}
                """#)
            } else {
                (status, body) = (200, "{}")
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func server() -> AudiobookshelfServer {
        ExpiringTokenProtocol.reset()
        return AudiobookshelfServer(
            descriptor: ServerDescriptor(
                kind: .audiobookshelf,
                displayName: "Books",
                baseURL: URL(string: "https://books.example.invalid")!,
                username: "jacob"
            ),
            credential: .audiobookshelfTokens(access: "old", refresh: "refresh-1"),
            protocolClasses: [ExpiringTokenProtocol.self]
        )
    }

    private let book = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book-1")

    @Test("Opening a play session renews an expired token, and its file URLs carry the new one")
    func playSessionRenews() async throws {
        let server = server()
        let item = try await server.playbackItem(for: book)

        let url = try #require(item.timeline.part(at: 0)?.source.url)
        #expect(url.query()?.contains("token=new") == true, "the stream must carry the token that worked")
        #expect(ExpiringTokenProtocol.requests.contains { $0.hasPrefix("POST /auth/refresh") })
    }

    @Test("A progress push renews an expired token")
    func progressPushRenews() async throws {
        let server = server()
        // Filed under this server's own id: `pushProgress` sends only its own
        // entries, and a random id is silently skipped (the first draft of this
        // test did exactly that and asserted on a request never made).
        let mine = MediaID(serverID: server.descriptor.id, kind: .audiobook, remoteID: "book-1")
        // **Libraries first, as connecting does.** The first draft skipped
        // this, and the push then passed against the unfixed code: with the
        // cache empty, `pushProgress` fetches the finish rules through
        // `perform`, which renews the token as a side effect before the PATCH
        // goes out. In use the cache is always full by then.
        _ = try await server.libraries()
        try await server.pushProgress([
            LocalProgress(id: mine, position: 120, duration: 600, isFinished: false, updatedAt: Date())
        ])
        #expect(ExpiringTokenProtocol.requests.contains { $0.hasPrefix("PATCH /api/me/progress/book-1 Bearer new") })
    }

    @Test("Adding and removing a bookmark renew an expired token")
    func bookmarksRenew() async throws {
        let server = server()
        _ = try await server.addBookmark(book, at: 60, title: "Here")
        #expect(ExpiringTokenProtocol.requests.contains { $0.hasPrefix("POST /api/me/item/book-1/bookmark Bearer new") })

        let again = self.server()
        try await again.removeBookmark(book, at: 60)
        #expect(ExpiringTokenProtocol.requests.contains { $0.hasPrefix("DELETE /api/me/item/book-1/bookmark/60 Bearer new") })
    }
}
