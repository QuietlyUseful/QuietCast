import Foundation
import Testing
@testable import QuietCastCore

/// Keeping what is next on the device (§3.104).
@Suite("Keep what's next downloaded")
@MainActor
struct NextListenTests {

    nonisolated private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private actor Shelf: MediaServer {
        nonisolated let descriptor = ServerDescriptor(
            kind: .audiobookshelf, displayName: "Books",
            baseURL: URL(string: "https://books.example.test")!, username: "jacob"
        )
        private let after: [String: [String]]
        private(set) var asked = 0
        var isDown = false
        init(after: [String: [String]] = [:]) { self.after = after }
        func setDown(_ down: Bool) { isDown = down }

        private func entry(_ name: String, like id: MediaID) -> MediaEntry {
            let next = id.kind == .podcast
                ? MediaID(serverID: descriptor.id, kind: .podcast, remoteID: id.remoteID, subID: name)
                : MediaID(serverID: descriptor.id, kind: .audiobook, remoteID: name)
            return MediaEntry(id: next, role: id.kind == .podcast ? .episode : .book, title: name)
        }
        func following(_ id: MediaID) async throws -> [MediaEntry] {
            asked += 1
            if isDown { throw ServerError.network(detail: "down") }
            return (after[id.subID ?? id.remoteID] ?? []).map { entry($0, like: id) }
        }
        func entry(for id: MediaID) async throws -> MediaEntry {
            if isDown { throw ServerError.network(detail: "down") }
            return entry(id.subID ?? id.remoteID, like: id)
        }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem {
            PlaybackItem(id: id, title: "Item", timeline: .single(duration: 36_000, source: .remote(descriptor.baseURL)))
        }
        var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
        var persistableCredential: ServerCredential { get async throws { .bearerToken("t") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { URLRequest(url: descriptor.baseURL) }
        // Refused, so nothing reaches the network: whether it was queued is the question.
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { throw ServerError.notAuthenticated }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    private struct Setup {
        let next: NextListen, downloads: DownloadManager, root: URL
        var here: Set<String> { get async { await MainActor.run { Set(downloads.manifests.map { $0.id.subID ?? $0.id.remoteID }) } } }
    }

    private func make(_ server: Shelf, defaults: (any KeyValueStore)? = nil) -> Setup {
        let root = URL.temporaryDirectory.appending(path: "qc-next-\(UUID().uuidString)")
        let downloads = DownloadManager(store: DownloadStore(rootDirectory: root), sessionIdentifier: "quietcast.tests.next.\(UUID().uuidString)")
        downloads.attach(servers: [.audiobook: server, .podcast: server])
        return Setup(
            next: NextListen(downloads: downloads, defaults: defaults ?? TestDefaults.named("quietcast.tests.\(UUID().uuidString)")),
            downloads: downloads, root: root
        )
    }

    private func heard(
        _ server: Shelf, _ name: String, show: String? = nil,
        at share: Double, finished: Bool = false, daysAgo: Double = 0
    ) -> LocalProgress {
        LocalProgress(
            id: show.map { MediaID(serverID: server.descriptor.id, kind: .podcast, remoteID: $0, subID: name) }
                ?? MediaID(serverID: server.descriptor.id, kind: .audiobook, remoteID: name),
            position: 36_000 * share, duration: 36_000, isFinished: finished,
            updatedAt: Self.now.addingTimeInterval(-daysAgo * 86_400)
        )
    }

    private func positions(_ all: LocalProgress...) -> [MediaID: LocalProgress] {
        Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
    }

    @Test("A book part way through is kept, and the next in its series only near the end")
    func bookThenNext() async {
        let server = Shelf(after: ["one": ["two", "three"]])
        let setup = make(server)
        defer { try? FileManager.default.removeItem(at: setup.root) }

        await setup.next.run(server: server, progress: positions(heard(server, "one", at: 0.3)), now: Self.now)
        #expect(await setup.here == ["one"])

        await setup.next.run(server: server, progress: positions(heard(server, "one", at: 0.8)), now: Self.now)
        #expect(await setup.here == ["one", "two"])
    }

    @Test("A book just finished is followed by the next, and is not fetched itself")
    func finishedBook() async {
        let server = Shelf(after: ["one": ["two"]])
        let setup = make(server)
        defer { try? FileManager.default.removeItem(at: setup.root) }
        await setup.next.run(server: server, progress: positions(heard(server, "one", at: 1, finished: true)), now: Self.now)
        #expect(await setup.here == ["two"])
    }

    @Test("Two episodes ahead, passing over one already heard")
    func episodes() async {
        let server = Shelf(after: ["ep1": ["ep2", "ep3", "ep4", "ep5"]])
        let setup = make(server)
        defer { try? FileManager.default.removeItem(at: setup.root) }
        let progress = positions(
            heard(server, "ep1", show: "show", at: 0.2),
            heard(server, "ep2", show: "show", at: 1, finished: true, daysAgo: 1)
        )
        await setup.next.run(server: server, progress: progress, now: Self.now)
        #expect(await setup.here == ["ep1", "ep3", "ep4"])
    }

    @Test("A book put down a month ago is left alone")
    func abandoned() async {
        let server = Shelf()
        let setup = make(server)
        #expect(!setup.next.isDue(progress: positions(heard(server, "one", at: 0.5, daysAgo: 30)), now: Self.now))
    }

    @Test("What the listener removes is not fetched again, even after a relaunch")
    func removedStaysRemoved() async {
        let server = Shelf()
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        let first = make(server, defaults: defaults)
        defer { try? FileManager.default.removeItem(at: first.root) }
        let progress = positions(heard(server, "one", at: 0.3))
        await first.next.run(server: server, progress: progress, now: Self.now)
        #expect(await first.here == ["one"])

        let relaunched = make(server, defaults: defaults)
        defer { try? FileManager.default.removeItem(at: relaunched.root) }
        #expect(await relaunched.next.run(server: server, progress: progress, now: Self.now) == 0)
        #expect(await relaunched.here.isEmpty)
    }

    @Test("Never past the storage limit, which would remove something chosen")
    func leavesRoom() async {
        // Ten hours is about 576 MB; the limit is 2 GB, so three fit and the
        // fourth does not.
        let server = Shelf(after: ["ep1": ["ep2", "ep3"], "one": ["two"]])
        let setup = make(server)
        defer { try? FileManager.default.removeItem(at: setup.root) }
        setup.downloads.storageLimit = .twoGigabytes
        let progress = positions(heard(server, "one", at: 0.9), heard(server, "ep1", show: "show", at: 0.2))
        #expect(await setup.next.run(server: server, progress: progress, now: Self.now) == 3)
    }

    @Test("Without Pro nothing is asked")
    func needsPro() async {
        let server = Shelf(after: ["one": ["two"]])
        let setup = make(server)
        setup.downloads.admits = { $0 == .listener }
        await setup.next.run(server: server, progress: positions(heard(server, "one", at: 0.9)), now: Self.now)
        #expect(await server.asked == 0)
        #expect(await setup.here.isEmpty)
    }

    /// Asked every ten seconds of playback, so it must not ask the server that often.
    @Test("The server is asked once, and again in five minutes if it did not answer")
    func paced() async {
        let server = Shelf(after: ["one": ["two"]])
        let setup = make(server)
        defer { try? FileManager.default.removeItem(at: setup.root) }
        await server.setDown(true)
        let progress = positions(heard(server, "one", at: 0.9))
        await setup.next.run(server: server, progress: progress, now: Self.now)
        #expect(!setup.next.isDue(progress: progress, now: Self.now.addingTimeInterval(10)))
        #expect(setup.next.isDue(progress: progress, now: Self.now.addingTimeInterval(301)))

        await server.setDown(false)
        await setup.next.run(server: server, progress: progress, now: Self.now.addingTimeInterval(301))
        #expect(await setup.here == ["one", "two"])
        let further = positions(heard(server, "one", at: 0.95))
        #expect(!setup.next.isDue(progress: further, now: Self.now.addingTimeInterval(900)))
    }

    // MARK: - What Audiobookshelf says comes next

    private final class SeriesProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let path = request.url!.path
            // Shapes from Audiobookshelf 3.0.1: an expanded item's `series` is
            // a list, and one in a listing filtered by series is an object.
            let answer = switch path {
            case let path where path.hasSuffix("/items/b2"):
                #"{"id":"b2","libraryId":"second","mediaType":"book","media":{"metadata":{"title":"Two","series":[{"id":"s1","name":"Saga","sequence":"2"}]}}}"#
            case let path where path.hasSuffix("/items/alone"):
                #"{"id":"alone","libraryId":"second","mediaType":"book","media":{"metadata":{"title":"Alone","series":[]}}}"#
            case let path where path.hasSuffix("/libraries/second/items"):
                #"{"results":["# + (1...4).map { #"{"id":"b\#($0)","mediaType":"book","media":{"numAudioFiles":1,"metadata":{"title":"Book \#($0)","series":{"id":"s1","name":"Saga","sequence":"\#($0)"}}}}"# }.joined(separator: ",") + #"],"total":4}"#
            case let path where path.hasSuffix("/items/show"):
                #"{"id":"show","mediaType":"podcast","media":{"metadata":{"title":"Show"},"episodes":[{"id":"e1","title":"1","publishedAt":1000},{"id":"e3","title":"3","publishedAt":3000},{"id":"e2","title":"2","publishedAt":2000}]}}"#
            default: "{}"
            }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(answer.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    @Test("The rest of the series in its order, from the book's own library, and later episodes oldest first")
    func following() async throws {
        let server = AudiobookshelfServer(
            descriptor: ServerDescriptor(kind: .audiobookshelf, displayName: "Books", baseURL: URL(string: "https://books.example.test")!, username: "jacob"),
            credential: .bearerToken("legacy"), protocolClasses: [SeriesProtocol.self]
        )
        func book(_ id: String) -> MediaID { MediaID(serverID: server.descriptor.id, kind: .audiobook, remoteID: id) }
        #expect(try await server.following(book("b2")).map(\.id.remoteID) == ["b3", "b4"])
        #expect(try await server.following(book("alone")).isEmpty)
        let episode = MediaID(serverID: server.descriptor.id, kind: .podcast, remoteID: "show", subID: "e1")
        #expect(try await server.following(episode).map(\.id.subID) == ["e2", "e3"])
    }
}
