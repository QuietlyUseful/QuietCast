import Foundation
import Testing
@testable import QuietCastCore

/// Search's "Load more": past the server's first page of artists, albums or
/// songs.
///
/// **The report** (Android feedback, 2026-10-25): "on search can you make it
/// so you can load more from artist or album". Navidrome's `search3` was asked
/// for 20 artists and 20 albums, once, and "Show all" only opened out what
/// that one page held, so a search for a common word ended at 20 with no way
/// to the rest.

/// A music server holding `albums` that match everything, handed out
/// `pageSize` at a time, as `search3` pages.
private actor PagingServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private let albums: [MediaEntry]
    private let pageSize: Int
    private let failsPaging: Bool
    private(set) var offsets: [Int] = []

    init(descriptor: ServerDescriptor, albums: [MediaEntry], pageSize: Int, failsPaging: Bool = false) {
        self.descriptor = descriptor
        self.albums = albums
        self.pageSize = pageSize
        self.failsPaging = failsPaging
    }

    var capabilities: ServerCapabilities { get async { .navidrome() } }
    var persistableCredential: ServerCredential { get async throws { .password("secret") } }
    func authenticate() async throws {}
    func libraries() async throws -> [RemoteLibrary] { [] }
    func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }

    func search(_ query: String, scope: SearchScope) async throws -> SearchResults {
        page(from: 0)
    }

    func search(_ query: String, more group: SearchLayout.Group, offset: Int) async throws -> SearchResults {
        offsets.append(offset)
        if failsPaging { throw ServerError.network(detail: "down") }
        return group == .albums ? page(from: offset) : .empty
    }

    private func page(from offset: Int) -> SearchResults {
        let slice = Array(albums.dropFirst(offset).prefix(pageSize))
        return SearchResults(entries: slice, more: slice.count == pageSize ? [.albums] : [])
    }

    func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
    func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
    func pushProgress(_ progress: [LocalProgress]) async throws {}
    func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
}

private let musicDescriptor = ServerDescriptor(
    kind: .navidrome,
    displayName: "Music",
    baseURL: URL(string: "https://music.example.test")!,
    username: "jacob"
)

private func album(_ title: String, role: MediaEntry.Role = .album) -> MediaEntry {
    MediaEntry(
        id: MediaID(serverID: musicDescriptor.id, kind: .music, remoteID: title),
        role: role,
        title: title
    )
}

/// "Glove 1" … "Glove n": each contains "love" but none starts a word with
/// it, so no top result is lifted out of the group and counts are easy to read.
private func albums(_ count: Int) -> [MediaEntry] {
    (1...count).map { album("Glove \($0)") }
}

@Suite("Search: load more")
@MainActor
struct SearchLoadMoreTests {

    private func settle(_ store: SearchStore) async {
        try? await Task.sleep(for: .milliseconds(320))
        let deadline = ContinuousClock.now + .seconds(10)
        while store.isSearching, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func store(over server: PagingServer) -> SearchStore {
        let store = SearchStore(defaults: TestDefaults.named("quietcast.tests.\(UUID().uuidString)"))
        store.attach(servers: [.music: server])
        return store
    }

    private func albumTitles(_ store: SearchStore) -> [String] {
        store.layout.sections.first { $0.group == .albums }?.entries.map(\.title) ?? []
    }

    @Test("A whole first page offers more, and the next page starts where it ended")
    func loadsTheNextPage() async {
        let server = PagingServer(descriptor: musicDescriptor, albums: albums(45), pageSize: 20)
        let store = store(over: server)

        store.search("love")
        await settle(store)
        #expect(albumTitles(store).count == 20)
        #expect(store.moreAvailable == [.albums])

        #expect(await store.loadMore(.albums))
        #expect(await server.offsets == [20])
        #expect(albumTitles(store).count == 40)
        #expect(store.results.count == 40)
        #expect(store.moreAvailable == [.albums], "a second whole page: there may be more still")

        #expect(await store.loadMore(.albums))
        #expect(await server.offsets == [20, 40])
        #expect(albumTitles(store).count == 45)
        #expect(store.moreAvailable.isEmpty, "a short page is the end")
        #expect(store.loadingMore.isEmpty)
    }

    @Test("What was shown stays where it was; the new page goes below it")
    func keepsTheRowsAlreadyShown() async {
        // Page two holds an exact match, which `arrange` would rank first.
        let server = PagingServer(descriptor: musicDescriptor, albums: albums(20) + [album("Lover Come Back"), album("Love")], pageSize: 20)
        let store = store(over: server)

        store.search("love")
        await settle(store)
        let before = albumTitles(store)
        let topBefore = store.layout.topResult

        await store.loadMore(.albums)

        let after = albumTitles(store)
        #expect(Array(after.prefix(before.count)) == before)
        #expect(after.suffix(2) == ["Love", "Lover Come Back"], "best first among the new page")
        #expect(store.layout.topResult == topBefore)
    }

    @Test("A result the server sends again is not shown twice")
    func skipsRepeats() {
        let layout = SearchLayout.arrange([album("Glove 1"), album("Glove 2")], query: "love")
        let grown = layout.appending([album("Glove 2"), album("Glove 3")], query: "love")
        #expect(grown.topResult == nil)
        #expect(grown.sections.first?.entries.map(\.title) == ["Glove 1", "Glove 2", "Glove 3"])
    }

    @Test("A short first page offers nothing more, and asking does not reach the server")
    func shortPageHasNoMore() async {
        let server = PagingServer(descriptor: musicDescriptor, albums: albums(7), pageSize: 20)
        let store = store(over: server)

        store.search("love")
        await settle(store)
        #expect(store.moreAvailable.isEmpty)

        await store.loadMore(.albums)
        #expect(await server.offsets.isEmpty)
    }

    @Test("A page that fails says so and leaves the button for another try")
    func failureKeepsTheButton() async {
        let server = PagingServer(descriptor: musicDescriptor, albums: albums(45), pageSize: 20, failsPaging: true)
        let store = store(over: server)

        store.search("love")
        await settle(store)

        #expect(await store.loadMore(.albums) == false)
        #expect(store.moreAvailable == [.albums])
        #expect(store.loadingMore.isEmpty)
        #expect(albumTitles(store).count == 20)
    }

    @Test("A new query forgets the last one's pages")
    func newQueryResets() async {
        let server = PagingServer(descriptor: musicDescriptor, albums: albums(45), pageSize: 20)
        let store = store(over: server)

        store.search("love")
        await settle(store)
        await store.loadMore(.albums)

        store.search("song")
        #expect(store.moreAvailable.isEmpty, "nothing to load more of until the new answer arrives")
        await settle(store)
        #expect(albumTitles(store).count == 20)

        await store.loadMore(.albums)
        #expect(await server.offsets == [20, 20], "the new query's second page, not the old one's third")
    }
}

/// What `search3` is actually asked. Below the HTTP layer, as
/// `NavidromePlaylistSearchTests` is, because the fault was in the request.
@Suite("Navidrome search paging", .serialized)
struct NavidromeSearchPagingTests {

    final class StubProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) private static var body = ""
        nonisolated(unsafe) private static var searches: [[String: String]] = []
        private static let lock = NSLock()

        static func install(_ body: String) {
            lock.withLock {
                self.body = body
                searches = []
            }
        }

        static var asked: [[String: String]] { lock.withLock { searches } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let url = request.url!
            let isSearch = url.path().hasSuffix("search3.view")
            let body = Self.lock.withLock { () -> String in
                if isSearch {
                    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                    Self.searches.append(Dictionary(items.map { ($0.name, $0.value ?? "") }) { $1 })
                }
                return isSearch ? Self.body : #"{"subsonic-response":{"status":"ok","version":"1.16.1","playlists":{}}}"#
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    /// `albums` albums and three songs.
    private static func body(albums: Int) -> String {
        let list = (0..<albums).map { #"{"id":"al-\#($0)","name":"Album \#($0)","artist":"Someone"}"# }.joined(separator: ",")
        let songs = (0..<3).map { #"{"id":"tr-\#($0)","title":"Song \#($0)","album":"A","artist":"B","duration":200}"# }.joined(separator: ",")
        return #"{"subsonic-response":{"status":"ok","version":"1.16.1","searchResult3":{"album":[\#(list)],"song":[\#(songs)]}}}"#
    }

    private func server() -> NavidromeServer {
        NavidromeServer(descriptor: musicDescriptor, credential: .password("secret"), protocolClasses: [StubProtocol.self])
    }

    @Test("A whole page of albums is reported as having more; a short page of songs is not")
    func firstPageReportsMore() async throws {
        StubProtocol.install(Self.body(albums: 20))

        let results = try await server().search("love", scope: .kind(.music))

        #expect(results.more == [.albums])
        let asked = try #require(StubProtocol.asked.first)
        #expect(asked["artistCount"] == "20")
        #expect(asked["albumCount"] == "20")
        #expect(asked["songCount"] == "50")
        #expect(asked["albumOffset"] == "0")
    }

    @Test("The next page asks for that group alone, from the offset")
    func nextPageAsksForOneGroup() async throws {
        StubProtocol.install(Self.body(albums: 20))

        let page = try await server().search("love", more: .albums, offset: 20)

        let asked = try #require(StubProtocol.asked.first)
        #expect(asked["query"] == "love")
        #expect(asked["albumCount"] == "20")
        #expect(asked["albumOffset"] == "20")
        #expect(asked["artistCount"] == "0")
        #expect(asked["songCount"] == "0")
        // Only the group asked for, even if the server sent others anyway.
        #expect(page.entries.count == 20)
        #expect(page.entries.allSatisfy { $0.role == .album })
        #expect(page.more == [.albums])
    }

    @Test("Playlists are matched whole, so they have no next page")
    func playlistsDoNotPage() async throws {
        StubProtocol.install(Self.body(albums: 0))

        let page = try await server().search("love", more: .playlists, offset: 4)

        #expect(page.entries.isEmpty)
        #expect(StubProtocol.asked.isEmpty)
    }
}
