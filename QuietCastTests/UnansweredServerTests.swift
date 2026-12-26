import Foundation
import Testing
@testable import QuietCastCore

/// A server that does not answer is not a server with nothing in it.
/// state-of-the-app.md §3.100.
@Suite("A server that does not answer")
@MainActor
struct UnansweredServerTests {

    /// Twenty albums, ten to a page, until told to fail or to hang.
    private actor Server: MediaServer {
        nonisolated let descriptor: ServerDescriptor
        var fails = false
        var hangs = false
        init(_ kind: ServerKind) {
            descriptor = ServerDescriptor(kind: kind, displayName: kind.rawValue, baseURL: URL(string: "https://example.test")!, username: "jacob")
        }
        func set(fails: Bool = false, hangs: Bool = false) { self.fails = fails; self.hangs = hangs }
        private func answer() async throws {
            // As a request joined to someone else's does: deaf to cancellation.
            if hangs { await Task.detached { try? await Task.sleep(for: .seconds(6)) }.value }
            if fails { throw ServerError.network(detail: "down") }
        }
        private func album(_ index: Int) -> MediaEntry {
            MediaEntry(id: MediaID(serverID: descriptor.id, kind: descriptor.kind == .navidrome ? .music : .audiobook, remoteID: "\(index)"),
                       role: descriptor.kind == .navidrome ? .album : .book, title: "Fables \(index)")
        }
        var capabilities: ServerCapabilities { get async { .navidrome() } }
        var persistableCredential: ServerCredential { get async throws { .password("secret") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage {
            try await answer()
            let range = request.offset..<min(20, request.offset + min(10, request.limit))
            return BrowsePage(entries: range.map(album), offset: request.offset, totalCount: 20, hasMore: range.upperBound < 20)
        }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults {
            try await answer()
            return SearchResults(entries: [album(0)])
        }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { URLRequest(url: descriptor.baseURL) }
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { URLRequest(url: descriptor.baseURL) }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    private func cache() -> LibraryCache {
        LibraryCache(directory: URL.temporaryDirectory.appending(path: "quietcast-tests-\(UUID().uuidString)"))
    }
    private func defaults() -> any KeyValueStore { TestDefaults.named("quietcast.tests.\(UUID().uuidString)") }

    private func settle(_ store: SearchStore) async {
        try? await Task.sleep(for: .milliseconds(320))
        let deadline = ContinuousClock.now + .seconds(5)
        while store.isSearching, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test("A failed search is not 'No Results'")
    func searchFails() async {
        let music = Server(.navidrome), books = Server(.audiobookshelf)
        await books.set(fails: true)
        let store = SearchStore(defaults: defaults())
        store.attach(servers: [.audiobook: books])
        store.search("fables")
        await settle(store)
        #expect(store.state(for: "fables") == .failed)
        #expect(store.unansweredServers == ["Audiobookshelf"])

        store.attach(servers: [.music: music, .audiobook: books])
        store.search("fables")
        await settle(store)
        #expect(store.state(for: "fables") == .found, "the other server's answer still counts")
        #expect(store.failedKinds == [.audiobook])

        await books.set()
        store.search("fables")
        await settle(store)
        #expect(store.failedKinds.isEmpty)
        #expect(store.results.count == 2)
    }

    @Test("One server that never answers does not hold up the other")
    func searchHangs() async {
        let music = Server(.navidrome), books = Server(.audiobookshelf)
        await books.set(hangs: true)
        let store = SearchStore(defaults: defaults())
        store.searchLimit = .milliseconds(200)
        store.attach(servers: [.music: music, .audiobook: books])
        store.search("fables")
        let start = ContinuousClock.now
        await settle(store)
        #expect(ContinuousClock.now - start < .seconds(3))
        #expect(store.results.count == 1 && store.failedKinds == [.audiobook])
    }

    @Test("A limit is kept over work that cannot be cancelled")
    func limitIsKept() async {
        let start = ContinuousClock.now
        let shared = Task.detached { try? await Task.sleep(for: .seconds(5)); return 1 }
        let late = await AppServices.answer(within: .milliseconds(100)) { await shared.value }
        #expect(late == nil)
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(await AppServices.answer(within: .seconds(5)) { 2 } == 2)
    }

    @Test("A page that fails can be asked for again")
    func pagingFails() async {
        let server = Server(.navidrome)
        let store = MusicLibraryStore(pageSize: 10, cache: cache(), defaults: defaults())
        store.attach(servers: [.music: server])
        store.select(.albums)
        await store.load()
        #expect(store.entries.count == 10)
        await server.set(fails: true)
        await store.loadMore()
        #expect(store.hasPagingFailed && store.hasMore && store.entries.count == 10)
        await server.set()
        await store.loadMore()
        #expect(!store.hasPagingFailed && !store.hasMore && store.entries.count == 20)
    }

    @Test("A refresh that fails leaves Home's shelves, and a slow one shows the last")
    func homeKeepsItsShelves() async {
        let server = Server(.navidrome), cache = cache()
        let home = HomeStore(cache: cache)
        home.attach(servers: [.music: server])
        await home.load(progress: [:])
        #expect(home.recentlyAdded.count == 1 && home.played.count == 2)
        await server.set(fails: true)
        await home.load(progress: [:], force: true)
        #expect(home.recentlyAdded.count == 1 && home.played.count == 2)

        await server.set(hangs: true)
        let relaunched = HomeStore(cache: cache)
        relaunched.attach(servers: [.music: server])
        let load = Task { await relaunched.load(progress: [:], force: true) }
        try? await Task.sleep(for: .milliseconds(500))
        #expect(relaunched.recentlyAdded.count == 1 && !relaunched.isLoading)
        load.cancel()
    }
}
