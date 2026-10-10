import Foundation
import Testing
@testable import QuietCastCore

/// Audiobookshelf's listening session is used the way its own apps use it
/// (pre-submission hardening C2).
///
/// Every play opened a session (`POST api/items/{id}/play`) and nothing ever
/// spoke to it again. Audiobookshelf counts listening time only through a
/// session's `sync`, and saves a session only once it has some, so listening
/// in QuietCast never reached the listener's stats or history. Downloads
/// opened sessions too, closing the one being listened in.
@Suite("Audiobookshelf listening sessions", .serialized)
struct ListeningSessionTests {

    /// Opens session "s-42" at 100 s for `book-1`, records every request, and
    /// can be told to have forgotten the session.
    final class SessionProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var log: [(method: String, path: String, body: [String: Any])] = []
        nonisolated(unsafe) static var sessionGone = false
        private static let lock = NSLock()

        static func reset() { lock.withLock { log = []; sessionGone = false } }
        static var requests: [(method: String, path: String, body: [String: Any])] { lock.withLock { log } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let path = request.url?.path() ?? ""
            var data = request.httpBody
            if data == nil, let stream = request.httpBodyStream {
                stream.open()
                var collected = Data()
                var buffer = [UInt8](repeating: 0, count: 4_096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    collected.append(buffer, count: count)
                }
                stream.close()
                data = collected
            }
            let body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            let gone = Self.lock.withLock { () -> Bool in
                Self.log.append((request.httpMethod ?? "GET", path, body))
                return Self.sessionGone
            }
            let (status, answer): (Int, String) = if path.hasSuffix("/play") {
                (200, #"{"id":"s-42","duration":3600,"currentTime":100,"audioTracks":[{"index":0,"startOffset":0,"duration":3600,"contentUrl":"/api/items/book-1/file/1"}],"chapters":[]}"#)
            } else if path.hasPrefix("/api/session/") {
                gone ? (404, "Not Found") : (200, "OK")
            } else if path == "/api/libraries" {
                (200, #"{"libraries":[{"id":"lib-1","name":"Audiobooks","mediaType":"book"}]}"#)
            } else {
                (200, "{}")
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(answer.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func books() -> (AudiobookshelfServer, MediaID) {
        SessionProtocol.reset()
        let server = AudiobookshelfServer(
            descriptor: ServerDescriptor(kind: .audiobookshelf, displayName: "Books", baseURL: URL(string: "https://books.example.test")!, username: "jacob"),
            credential: .bearerToken("legacy"),
            protocolClasses: [SessionProtocol.self]
        )
        return (server, MediaID(serverID: server.descriptor.id, kind: .audiobook, remoteID: "book-1"))
    }

    private func position(_ id: MediaID, _ seconds: TimeInterval, finished: Bool = false) -> LocalProgress {
        LocalProgress(id: id, position: seconds, duration: 3600, isFinished: finished, updatedAt: Date())
    }

    @Test("Progress for the item being listened to goes through its session, with the time listened")
    func progressSyncsTheSession() async throws {
        let (server, book) = books()
        _ = try await server.libraries()
        _ = try await server.playbackItem(for: book)

        try await server.pushProgress([position(book, 160)])

        let sync = try #require(SessionProtocol.requests.first { $0.path == "/api/session/s-42/sync" })
        #expect(sync.method == "POST")
        #expect((sync.body["currentTime"] as? Double) == 160)
        #expect(sync.body["timeListened"] != nil, "listening time is what the server's stats are made of")
        #expect(!SessionProtocol.requests.contains { $0.method == "PATCH" }, "one report, not two")
    }

    @Test("Marking something finished still says so outright")
    func finishedGoesTheOrdinaryWay() async throws {
        let (server, book) = books()
        _ = try await server.libraries()
        _ = try await server.playbackItem(for: book)

        try await server.pushProgress([position(book, 3600, finished: true)])

        #expect(SessionProtocol.requests.contains { $0.method == "PATCH" && $0.path == "/api/me/progress/book-1" })
        #expect(!SessionProtocol.requests.contains { $0.path.hasSuffix("/sync") })
    }

    @Test("A session the server has forgotten falls back to the ordinary push, and is forgotten too")
    func goneSessionFallsBack() async throws {
        let (server, book) = books()
        _ = try await server.libraries()
        _ = try await server.playbackItem(for: book)
        SessionProtocol.sessionGone = true

        try await server.pushProgress([position(book, 160)])
        try await server.pushProgress([position(book, 170)])

        let syncs = SessionProtocol.requests.filter { $0.path.hasSuffix("/sync") }
        let patches = SessionProtocol.requests.filter { $0.method == "PATCH" }
        #expect(syncs.count == 1, "asked once, then not again")
        #expect(patches.count == 2, "the position still reached the server both times")
    }

    @Test("Ending playback closes the session")
    func endingClosesTheSession() async throws {
        let (server, book) = books()
        _ = try await server.playbackItem(for: book)

        await server.endListening(for: book)
        await server.endListening(for: book)

        #expect(SessionProtocol.requests.filter { $0.path == "/api/session/s-42/close" }.count == 1)
    }

    @Test("Time listened is how far playback moved, never more than the clock allows")
    func timeListenedRule() {
        let then = Date(timeIntervalSince1970: 1_000)
        let now = then.addingTimeInterval(10)
        #expect(AudiobookshelfServer.timeListened(from: 100, to: 110, since: then, now: now) == 10)
        #expect(AudiobookshelfServer.timeListened(from: 100, to: 125, since: then, now: now) == 25, "at 2.5x")
        #expect(AudiobookshelfServer.timeListened(from: 100, to: 700, since: then, now: now) == 30, "a seek forward counts no faster than 3x")
        #expect(AudiobookshelfServer.timeListened(from: 100, to: 40, since: then, now: now) == 0, "a jump back is not listening")
        #expect(AudiobookshelfServer.timeListened(from: 100, to: .nan, since: then, now: now) == 0)
    }

    /// Records what the coordinator told it.
    private actor EndRecordingServer: MediaServer {
        nonisolated let descriptor: ServerDescriptor
        private(set) var ended: [MediaID] = []
        init(descriptor: ServerDescriptor) { self.descriptor = descriptor }

        var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
        var persistableCredential: ServerCredential { get async throws { .bearerToken("x") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { URLRequest(url: descriptor.baseURL) }
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { URLRequest(url: descriptor.baseURL) }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
        func endListening(for id: MediaID) async { ended.append(id) }
    }

    @Test("The coordinator closes a session when playback ends or moves to something else")
    @MainActor
    func coordinatorEndsListening() async throws {
        let directory = URL.temporaryDirectory.appending(path: "qc-listening-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = ProgressCoordinator(store: ProgressStore(directory: directory))
        let server = EndRecordingServer(descriptor: ServerDescriptor(kind: .audiobookshelf, displayName: "Books", baseURL: URL(string: "https://books.example.test")!, username: "jacob"))
        await coordinator.attach(servers: [.audiobook: server, .podcast: server])
        let first = MediaID(serverID: server.descriptor.id, kind: .audiobook, remoteID: "book-1")
        let second = MediaID(serverID: server.descriptor.id, kind: .audiobook, remoteID: "book-2")

        coordinator.beginPlayback(of: first)
        coordinator.beginPlayback(of: second)
        coordinator.endPlayback()

        for _ in 0..<100 where await server.ended.count < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await server.ended == [first, second])
    }
}
