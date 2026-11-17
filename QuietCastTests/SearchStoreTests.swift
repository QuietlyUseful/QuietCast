import Foundation
import Testing
@testable import QuietCastCore

/// A server that answers a fixed set of results per kind, and records queries.
private actor SearchServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private let entries: [MediaEntry]
    private let fails: Bool
    /// What `browse` answers, for the "download an album from search"
    /// children lookup. Not related to `entries`, which is what `search`
    /// answers — the two are different questions in the real adapters too.
    private let browseEntries: [MediaEntry]
    private(set) var queries: [String] = []
    private(set) var favouriteCalls: [(id: MediaID, favourite: Bool)] = []

    init(
        descriptor: ServerDescriptor,
        entries: [MediaEntry] = [],
        browseEntries: [MediaEntry] = [],
        fails: Bool = false
    ) {
        self.descriptor = descriptor
        self.entries = entries
        self.browseEntries = browseEntries
        self.fails = fails
    }

    var capabilities: ServerCapabilities {
        get async { descriptor.kind == .navidrome ? .navidrome() : .audiobookshelf() }
    }
    var persistableCredential: ServerCredential { get async throws { .password("secret") } }
    func authenticate() async throws {}
    func libraries() async throws -> [RemoteLibrary] { [] }
    func browse(_ request: BrowseRequest) async throws -> BrowsePage {
        BrowsePage(entries: browseEntries, offset: 0, totalCount: browseEntries.count, hasMore: false)
    }

    func search(_ query: String, scope: SearchScope) async throws -> SearchResults {
        queries.append(query)
        if fails { throw ServerError.network(detail: "down") }
        return SearchResults(entries: entries)
    }

    func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
    func playbackItem(for entry: MediaEntry) async throws -> PlaybackItem {
        PlaybackItem(id: entry.id, title: entry.title, duration: 100, timeline: .single(duration: 100, source: .remote(descriptor.baseURL)))
    }
    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
    func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
    func pushProgress(_ progress: [LocalProgress]) async throws {}
    func setFavourite(_ id: MediaID, favourite: Bool) async throws {
        favouriteCalls.append((id, favourite))
    }
}

private func descriptor(_ kind: ServerKind) -> ServerDescriptor {
    ServerDescriptor(
        kind: kind,
        displayName: kind.rawValue,
        baseURL: URL(string: "https://example.test")!,
        username: "jacob"
    )
}

private func isolatedDefaults() -> any KeyValueStore {
    let name = "quietcast.tests.\(UUID().uuidString)"
    let defaults = TestDefaults.named(name)
    return defaults
}

private func entry(_ title: String, kind: MediaKind, server: UUID) -> MediaEntry {
    MediaEntry(
        id: MediaID(serverID: server, kind: kind, remoteID: title),
        role: kind == .music ? .album : .book,
        title: title
    )
}

/// Search moved out of the Library and became its own destination and its own
/// store. The behaviour that had to survive the move is here, plus the recents
/// that only exist because it has a screen of its own now.
@Suite("Search store")
@MainActor
struct SearchStoreTests {

    /// Waits for the 300ms debounce and the request behind it.
    ///
    /// Until the store says it is done, not for a fixed time: a flat 450ms
    /// missed the request behind the debounce whenever the whole suite loaded
    /// the machine (13 issues on the Android emulator, 2026-10-16; clean
    /// alone). The debounce itself is still waited out first, so a query that
    /// never starts a request is not mistaken for one that finished.
    private func settle(_ store: SearchStore) async {
        try? await Task.sleep(for: .milliseconds(320))
        let deadline = ContinuousClock.now + .seconds(10)
        while store.isSearching, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("A query shorter than the minimum is never sent")
    func shortQueryIsNotSent() async {
        let music = descriptor(.navidrome)
        let server = SearchServer(descriptor: music)
        let store = SearchStore(defaults: isolatedDefaults())
        store.attach(servers: [.music: server])

        store.search("a")
        await settle(store)

        #expect(await server.queries.isEmpty, "one character must not reach the server")
        #expect(store.results.isEmpty)
        #expect(!store.isSearching)
    }

    /// Scoping search to one medium meant a listener had to already know which
    /// tab their content was in, and a wrong guess said "no results" — which is
    /// indistinguishable from the thing not existing.
    @Test("Every connected server is asked, and results are grouped by kind")
    func searchesEveryServer() async {
        let music = descriptor(.navidrome)
        let books = descriptor(.audiobookshelf)
        let musicServer = SearchServer(
            descriptor: music,
            entries: [entry("Frozen", kind: .music, server: music.id)]
        )
        let bookServer = SearchServer(
            descriptor: books,
            entries: [entry("Frozen in Time", kind: .audiobook, server: books.id)]
        )

        let store = SearchStore(defaults: isolatedDefaults())
        store.attach(servers: [.music: musicServer, .audiobook: bookServer])

        store.search("frozen")
        await settle(store)

        #expect(await musicServer.queries == ["frozen"])
        #expect(await bookServer.queries == ["frozen"])
        #expect(store.sections.count == 2)
        #expect(store.sections.map(\.kind) == [.music, .audiobook], "in the Library's reading order")
        #expect(store.results.count == 2)
    }

    /// One server being down must not empty a screen the others can fill.
    @Test("A server that fails does not take the other's results with it")
    func oneFailingServerDoesNotEmptyTheScreen() async {
        let music = descriptor(.navidrome)
        let books = descriptor(.audiobookshelf)
        let store = SearchStore(defaults: isolatedDefaults())
        store.attach(servers: [
            .music: SearchServer(
                descriptor: music,
                entries: [entry("Aladdin", kind: .music, server: music.id)]
            ),
            .audiobook: SearchServer(descriptor: books, fails: true)
        ])

        store.search("aladdin")
        await settle(store)

        #expect(store.sections.map(\.kind) == [.music])
        #expect(store.results.count == 1)
    }

    @Test("Typing does not fire a request per keystroke")
    func debounces() async {
        let music = descriptor(.navidrome)
        let server = SearchServer(descriptor: music)
        let store = SearchStore(defaults: isolatedDefaults())
        store.attach(servers: [.music: server])

        for query in ["fr", "fro", "froz", "froze", "frozen"] {
            store.search(query)
        }
        await settle(store)

        #expect(await server.queries == ["frozen"], "only the query that survived the debounce")
    }

    // MARK: - Recent searches

    /// Recording every query would fill the list with the prefixes of the one
    /// someone actually meant, because search runs as they type.
    /// The developer's recents, 2026-09-27: "Sch", "Schmi", "Schmig", "Come
    /// from", "Come from away". Real typing pauses longer than the debounce
    /// between letters, every pause is a completed search, and every one of
    /// those found something, so each was remembered.
    @Test("Pausing while typing does not record the prefixes")
    func typingIsNotRemembered() async {
        let music = descriptor(.navidrome)
        let store = SearchStore(defaults: isolatedDefaults())
        store.attach(servers: [
            .music: SearchServer(
                descriptor: music,
                entries: [entry("Schmigadoon!", kind: .music, server: music.id)]
            )
        ])

        for query in ["Sch", "Schmi", "Schmig"] {
            store.search(query)
            await settle(store)
        }

        #expect(store.results.count == 1, "each pause did search")
        #expect(store.recents.isEmpty, "a pause while typing is not a search someone chose")
    }

    @Test("A chosen search is remembered only if it found something")
    func remembersOnlyProductiveSearches() async {
        let music = descriptor(.navidrome)
        let store = SearchStore(defaults: isolatedDefaults())
        store.attach(servers: [
            .music: SearchServer(
                descriptor: music,
                entries: [entry("Frozen", kind: .music, server: music.id)]
            )
        ])

        store.search("frozen")
        await settle(store)
        store.commit("frozen")
        #expect(store.recents == ["frozen"])

        // A *different* descriptor, or `attach` correctly treats this as the
        // same server and keeps the one that has results.
        store.attach(servers: [.music: SearchServer(descriptor: descriptor(.navidrome))])
        store.search("nothing here")
        await settle(store)
        store.commit("nothing here")
        #expect(store.recents == ["frozen"], "a search with no results is not worth offering again")
    }

    @Test("Repeating a search moves it to the top rather than duplicating it")
    func recentsDeduplicate() async {
        let music = descriptor(.navidrome)
        let store = SearchStore(defaults: isolatedDefaults())
        store.attach(servers: [
            .music: SearchServer(
                descriptor: music,
                entries: [entry("x", kind: .music, server: music.id)]
            )
        ])

        for query in ["aladdin", "frozen", "Aladdin"] {
            store.search(query)
            await settle(store)
            store.commit(query)
        }

        #expect(store.recents == ["Aladdin", "frozen"], "case-insensitive, newest first")
    }

    @Test("The list of recents is capped")
    func recentsAreCapped() async {
        let music = descriptor(.navidrome)
        let store = SearchStore(defaults: isolatedDefaults())
        store.attach(servers: [
            .music: SearchServer(
                descriptor: music,
                entries: [entry("x", kind: .music, server: music.id)]
            )
        ])

        for index in 0..<(SearchStore.maximumRecents + 4) {
            store.search("query \(index)")
            await settle(store)
            store.commit("query \(index)")
        }

        #expect(store.recents.count == SearchStore.maximumRecents)
        #expect(store.recents.first == "query \(SearchStore.maximumRecents + 3)")
    }

    @Test("Recents survive a relaunch, and clearing them is honoured")
    func recentsPersist() async {
        let defaults = isolatedDefaults()
        let music = descriptor(.navidrome)
        let store = SearchStore(defaults: defaults)
        store.attach(servers: [
            .music: SearchServer(
                descriptor: music,
                entries: [entry("x", kind: .music, server: music.id)]
            )
        ])

        store.search("frozen")
        await settle(store)
        store.commit("frozen")
        #expect(SearchStore(defaults: defaults).recents == ["frozen"])

        store.clearRecents()
        #expect(store.recents.isEmpty)
        #expect(SearchStore(defaults: defaults).recents.isEmpty, "clearing has to reach the disk")
    }

    /// Results belonging to a server that has gone away are not results.
    @Test("Losing a server clears what it answered")
    func detachingClearsResults() async {
        let music = descriptor(.navidrome)
        let store = SearchStore(defaults: isolatedDefaults())
        store.attach(servers: [
            .music: SearchServer(
                descriptor: music,
                entries: [entry("Frozen", kind: .music, server: music.id)]
            )
        ])
        store.search("frozen")
        await settle(store)
        #expect(!store.results.isEmpty)

        store.attach(servers: [:])

        #expect(store.results.isEmpty)
        #expect(store.sections.isEmpty)
        #expect(!store.isConnected)
    }

    // MARK: - Favourites and downloads

    /// Search never had this at all — `QuietEntryMenu`'s `toggleFavourite`
    /// and `toggleDownload` closures were simply never passed at the one
    /// call site that draws it, so long-pressing any search result silently
    /// had no favourite and no download option, unlike every other list in
    /// the app. Pinned here at the level that was actually missing: the
    /// store had no way to do it, not just the view forgetting to ask.
    @Test("Toggling a favourite updates both the flat results and the grouped sections")
    func toggleFavouriteUpdatesResultsAndSections() async {
        let music = descriptor(.navidrome)
        let server = SearchServer(
            descriptor: music,
            entries: [entry("Frozen", kind: .music, server: music.id)]
        )
        let store = SearchStore(defaults: isolatedDefaults())
        store.attach(servers: [.music: server])
        store.search("frozen")
        await settle(store)

        guard let target = store.results.first else {
            Issue.record("Expected a result to toggle")
            return
        }
        #expect(!target.isFavourite)

        await store.toggleFavourite(target)

        #expect(await server.favouriteCalls.map(\.favourite) == [true])
        #expect(store.results.first?.isFavourite == true)
        #expect(store.sections.first?.entries.first?.isFavourite == true)
    }

    @Test("The entry's own server is asked, not any other connected one")
    func toggleFavouriteAsksTheOwningServer() async {
        let music = descriptor(.navidrome)
        let books = descriptor(.audiobookshelf)
        let musicServer = SearchServer(
            descriptor: music,
            entries: [entry("Frozen", kind: .music, server: music.id)]
        )
        let bookServer = SearchServer(descriptor: books)
        let store = SearchStore(defaults: isolatedDefaults())
        store.attach(servers: [.music: musicServer, .audiobook: bookServer])
        store.search("frozen")
        await settle(store)

        guard let target = store.results.first else {
            Issue.record("Expected a result to toggle")
            return
        }
        await store.toggleFavourite(target)

        #expect(await musicServer.favouriteCalls.count == 1)
        #expect(await bookServer.favouriteCalls.isEmpty, "a music result must never reach Audiobookshelf")
    }

    @Test("A container's children can be listed, for downloading an album from search")
    func childrenListsAContainersContents() async throws {
        let music = descriptor(.navidrome)
        let serverID = music.id
        let album = MediaEntry(
            id: MediaID(serverID: serverID, kind: .music, remoteID: "alb-1"),
            role: .album,
            title: "Frozen (Soundtrack)"
        )
        let track = MediaEntry(
            id: MediaID(serverID: serverID, kind: .music, remoteID: "trk-1"),
            role: .track,
            title: "Let It Go"
        )
        let server = SearchServer(descriptor: music, browseEntries: [track])
        let store = SearchStore(defaults: isolatedDefaults())
        store.attach(servers: [.music: server])

        let children = try await store.children(of: album)

        #expect(children.map(\.id) == [track.id])
    }

    // MARK: - What the screen shows

    @Test("The screen moves from idle through searching to what was found")
    func stateFollowsTheField() async {
        let music = descriptor(.navidrome)
        let server = SearchServer(descriptor: music, entries: [entry("Frozen", kind: .music, server: music.id)])
        let store = SearchStore(defaults: isolatedDefaults())
        store.attach(servers: [.music: server])

        #expect(store.state(for: "") == .idle)
        #expect(store.state(for: "   ") == .idle, "spaces are not a query")
        #expect(store.state(for: "f") == .tooShort)

        store.search("frozen")
        #expect(store.state(for: "frozen") == .searching)
        await settle(store)
        #expect(store.state(for: "frozen") == .found)
    }

    @Test("A search that finds nothing says so rather than showing an empty list")
    func nothingFound() async {
        let music = descriptor(.navidrome)
        let store = SearchStore(defaults: isolatedDefaults())
        store.attach(servers: [.music: SearchServer(descriptor: music)])

        store.search("zzz")
        await settle(store)
        #expect(store.state(for: "zzz") == .nothingFound)
    }

    @Test("Browse offers each connected tab's first filter, in the Library's order")
    func browseFollowsWhatIsConnected() {
        let store = SearchStore(defaults: isolatedDefaults())
        #expect(store.browseFilters.isEmpty)

        store.attach(servers: [
            .podcast: SearchServer(descriptor: descriptor(.audiobookshelf)),
            .music: SearchServer(descriptor: descriptor(.navidrome))
        ])
        #expect(store.browseFilters == [.albums, .shows])
    }
}
