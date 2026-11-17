import Foundation
import Testing
@testable import QuietCastCore

/// A server that answers browses from a script, and records what it was asked.
private actor ScriptedServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    /// Every entry the library holds for a target, paged on request.
    private let catalogue: [String: [MediaEntry]]
    private(set) var requestedTargets: [BrowseRequest.Target] = []
    /// The ordering each browse asked for, in order. A sort applied to what has
    /// already arrived would leave this empty of anything but the default.
    private(set) var requestedSorts: [LibrarySort] = []

    init(descriptor: ServerDescriptor, catalogue: [String: [MediaEntry]] = [:]) {
        self.descriptor = descriptor
        self.catalogue = catalogue
    }

    var capabilities: ServerCapabilities {
        get async { descriptor.kind == .navidrome ? .navidrome() : .audiobookshelf() }
    }
    var persistableCredential: ServerCredential { get async throws { .password("secret") } }
    func authenticate() async throws {}
    func libraries() async throws -> [RemoteLibrary] { [] }

    func browse(_ request: BrowseRequest) async throws -> BrowsePage {
        requestedTargets.append(request.target)
        requestedSorts.append(request.sort)
        let all = catalogue[LibraryCache.key(serverID: descriptor.id, target: request.target)] ?? []
        guard request.offset < all.count else {
            return BrowsePage(entries: [], offset: request.offset, totalCount: all.count, hasMore: false)
        }
        let end = min(all.count, request.offset + request.limit)
        return BrowsePage(
            entries: Array(all[request.offset..<end]),
            offset: request.offset,
            totalCount: all.count,
            hasMore: end < all.count
        )
    }

    func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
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

    private(set) var favourited: [MediaID] = []

    func setFavourite(_ id: MediaID, favourite: Bool) async throws {
        // Audiobookshelf really does refuse, which is the half of this that made
        // the routing bug invisible: the star simply never changed.
        guard descriptor.kind == .navidrome else {
            throw ServerError.notSupported(capability: "Audiobookshelf has no favourites")
        }
        favourited.append(id)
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

/// Each store gets its own cache directory *and* its own defaults: both of the
/// real ones are shared, and a test that inherited another's page — or another's
/// remembered tab — would pass or fail for the wrong reason. The defaults suite
/// matters twice over now that the store persists where it was left: `.standard`
/// would write into whatever simulator ran the tests.
@MainActor
private func makeStore(
    pageSize: Int = 60,
    defaults: any KeyValueStore? = nil
) -> MusicLibraryStore {
    let directory = URL.temporaryDirectory.appending(path: "quietcast-tests-\(UUID().uuidString)")
    return MusicLibraryStore(
        pageSize: pageSize,
        cache: LibraryCache(directory: directory),
        defaults: defaults ?? isolatedDefaults()
    )
}

private func isolatedDefaults() -> any KeyValueStore {
    let name = "quietcast.tests.\(UUID().uuidString)"
    let defaults = TestDefaults.named(name)
    return defaults
}

private func episode(_ index: Int, server: UUID) -> MediaEntry {
    MediaEntry(
        id: MediaID(serverID: server, kind: .podcast, remoteID: "show", subID: "ep\(index)"),
        role: .episode,
        title: "Episode \(index)"
    )
}

/// The class of bug the suite could not see.
///
/// Every existing test calls `isConnected` directly and gets the right answer,
/// because the *value* was never wrong — what was wrong was that SwiftUI was
/// never told it had changed. `serversByKind` was `@ObservationIgnored`, and
/// `LibraryView.body` reads `isConnected` first and, when it is false, never
/// goes on to read anything that `attach` does publish. Nothing in the tracked
/// set changed, the body never re-ran, and the Library sat on "Nothing
/// connected" over a full library until something unrelated forced a
/// re-evaluation.
///
/// These tests read the store the way the view reads it — inside
/// `withObservationTracking` — so a regression fails here rather than on a
/// phone.
@Suite("Library store observation")
@MainActor
struct LibraryStoreObservationTests {

    /// `withObservationTracking`'s `onChange` is `@Sendable`, so the flag it
    /// sets cannot be a captured `var`. It fires synchronously on whichever
    /// thread performed the mutation — here always the main actor — so a plain
    /// reference box is enough.
    private final class Flag: @unchecked Sendable {
        var isSet = false
    }

    @Test("Attaching a server invalidates a view that only read isConnected")
    func attachInvalidatesIsConnected() {
        let store = makeStore()
        #expect(store.isConnected == false)

        let invalidated = Flag()
        withObservationTracking {
            // Exactly what `LibraryView.body` reads, and all it reads on this
            // branch.
            _ = store.isConnected
        } onChange: {
            invalidated.isSet = true
        }

        store.attach(servers: [.music: ScriptedServer(descriptor: descriptor(.navidrome))])

        #expect(invalidated.isSet, "attach must invalidate a body that read isConnected")
        #expect(store.isConnected)
    }

    @Test("Attaching a server invalidates a view that only read availableTabs")
    func attachInvalidatesAvailableTabs() {
        let store = makeStore()

        let invalidated = Flag()
        withObservationTracking {
            _ = store.availableTabs
        } onChange: {
            invalidated.isSet = true
        }

        store.attach(servers: [.audiobook: ScriptedServer(descriptor: descriptor(.audiobookshelf))])

        #expect(invalidated.isSet, "the filter bar must be rebuilt when tabs appear")
        #expect(store.availableTabs == [.audiobooks])
    }

    @Test("A server dropping out invalidates too")
    func detachInvalidates() {
        let store = makeStore()
        store.attach(servers: [.music: ScriptedServer(descriptor: descriptor(.navidrome))])
        #expect(store.isConnected)

        let invalidated = Flag()
        withObservationTracking {
            _ = store.isConnected
        } onChange: {
            invalidated.isSet = true
        }

        store.attach(servers: [:])

        #expect(invalidated.isSet)
        #expect(store.isConnected == false)
    }
}

@Suite("Library tabs and filters")
struct LibraryTabsTests {

    /// Home's "See all" on both apps. Podcasts go to Latest, not Shows: the
    /// shelf lists episodes, and a link that leads to something other than
    /// more of what was on screen is not "see all".
    @Test("See all leads to more of what the shelf showed, on its own kind's tab")
    func seeAllFromHome() {
        #expect(LibraryFilter.seeAll(from: .music) == .albums)
        #expect(LibraryFilter.seeAll(from: .audiobook) == .books)
        #expect(LibraryFilter.seeAll(from: .podcast) == .latestEpisodes)
        for kind in MediaKind.allCases {
            #expect(LibraryFilter.seeAll(from: kind).tab.kind == kind)
        }
    }

    @Test("Every filter belongs to the tab that offers it")
    func filtersAndTabsAgree() {
        for tab in LibraryTab.allCases {
            for filter in tab.filters {
                #expect(filter.tab == tab)
                // A filter asking a server of a different kind is how the old
                // flat section list managed to send `.artists` to Audiobookshelf.
                #expect(filter.kind == tab.kind)
            }
        }
        // Nothing is stranded: each filter is reachable from its tab.
        let offered = Set(LibraryTab.allCases.flatMap(\.filters))
        #expect(offered == Set(LibraryFilter.allCases))
    }

    @Test("Latest and Unplayed share a request and differ only in what they hide")
    func unplayedIsAViewOfLatest() {
        #expect(LibraryFilter.unplayedEpisodes.target == LibraryFilter.latestEpisodes.target)
        #expect(LibraryFilter.unplayedEpisodes.hidesFinished)
        #expect(!LibraryFilter.latestEpisodes.hidesFinished)
        // Everything else shows what the server sent.
        #expect(LibraryFilter.allCases.filter(\.hidesFinished) == [.unplayedEpisodes])
    }

    @MainActor
    @Test("Only tabs with a server behind them are offered")
    func tabsFollowConnectedServers() async {
        let store = makeStore()
        let books = ScriptedServer(descriptor: descriptor(.audiobookshelf))

        store.attach(servers: [.audiobook: books, .podcast: books])

        #expect(store.availableTabs == [.audiobooks, .podcasts])
        // Music was the default and has no server, so the store must have moved
        // rather than sitting on a tab that can only report "not connected".
        #expect(store.tab == .audiobooks)
        #expect(store.filter == .books)
    }

    @MainActor
    @Test("Each tab is returned to where it was left")
    func tabsRememberTheirFilter() async {
        let store = makeStore()
        let music = ScriptedServer(descriptor: descriptor(.navidrome))
        let spoken = ScriptedServer(descriptor: descriptor(.audiobookshelf))
        store.attach(servers: [.music: music, .audiobook: spoken, .podcast: spoken])

        store.select(LibraryFilter.artists)
        store.select(LibraryTab.audiobooks)
        #expect(store.filter == .books)

        store.select(LibraryFilter.series)
        store.select(LibraryTab.music)
        // Not `.albums`: the user was reading Artists when they left.
        #expect(store.filter == .artists)

        store.select(LibraryTab.audiobooks)
        #expect(store.filter == .series)
    }

    @MainActor
    @Test("Selecting a filter from another tab brings its tab with it")
    func selectingAFilterMovesTheTab() async {
        let store = makeStore()
        let spoken = ScriptedServer(descriptor: descriptor(.audiobookshelf))
        store.attach(servers: [.music: spoken, .audiobook: spoken, .podcast: spoken])

        store.select(LibraryFilter.unplayedEpisodes)

        // Otherwise the chips would be showing Music's filters with a podcast
        // filter selected in none of them.
        #expect(store.tab == .podcasts)
        #expect(store.availableFilters == LibraryTab.podcasts.filters)
    }

    @MainActor
    @Test("A load asked for after the servers change is not swallowed by the last one")
    func loadAfterReattachStillRuns() async {
        func library(_ titles: [String]) -> (ScriptedServer, ServerDescriptor) {
            let owner = descriptor(.navidrome)
            let entries = titles.map {
                MediaEntry(
                    id: MediaID(serverID: owner.id, kind: .music, remoteID: $0),
                    role: .album,
                    title: $0
                )
            }
            let key = LibraryCache.key(serverID: owner.id, target: .recentlyAdded(kind: .music))
            return (ScriptedServer(descriptor: owner, catalogue: [key: entries]), owner)
        }

        let store = makeStore()
        let (first, _) = library(["Old"])
        store.attach(servers: [.music: first])
        await store.load()
        #expect(store.entries.map(\.title) == ["Old"])

        // Loads coalesce now, so a reconnection has two ways to go wrong: the
        // browse still running belongs to the server that just went away, and
        // the one that already finished is still on hand to be joined. Either
        // would leave the old library on screen under the new server.
        let (second, _) = library(["New"])
        store.attach(servers: [.music: second])
        await store.load()

        #expect(store.entries.map(\.title) == ["New"])
    }

    @MainActor
    @Test("Unplayed hides finished episodes without touching what was cached")
    func unplayedHidesFinished() async {
        let absDescriptor = descriptor(.audiobookshelf)
        let all = (0..<3).map { episode($0, server: absDescriptor.id) }
        let scripted = ScriptedServer(
            descriptor: absDescriptor,
            catalogue: [LibraryCache.key(serverID: absDescriptor.id, target: .latestEpisodes): all]
        )

        let store = makeStore()
        store.attach(servers: [.podcast: scripted])
        store.isFinished = { $0.subID == "ep0" }
        store.select(LibraryFilter.unplayedEpisodes)
        await store.load()

        #expect(store.visibleEntries.map(\.title) == ["Episode 1", "Episode 2"])
        // The page itself is untouched, so a position changing never has to
        // invalidate the cache.
        #expect(store.entries.count == 3)
    }

    @MainActor
    @Test("A first page of nothing but finished episodes keeps paging")
    func unplayedPagesPastAFullyFinishedPage() async {
        let server = ScriptedServer(descriptor: descriptor(.audiobookshelf))
        let serverID = server.descriptor.id
        let all = (0..<6).map { episode($0, server: serverID) }
        let scripted = ScriptedServer(
            descriptor: server.descriptor,
            catalogue: [LibraryCache.key(serverID: serverID, target: .latestEpisodes): all]
        )

        let store = makeStore(pageSize: 2)
        store.attach(servers: [.podcast: scripted])
        // The whole first page, and half the second, are behind them.
        store.isFinished = { ["ep0", "ep1", "ep2"].contains($0.subID ?? "") }
        store.select(LibraryFilter.unplayedEpisodes)
        await store.load()

        // Without this the screen would say "you're all caught up" while three
        // unplayed episodes sat one page behind, with no row left on screen to
        // trigger the next page.
        #expect(!store.visibleEntries.isEmpty)
        #expect(store.visibleEntries.first?.title == "Episode 3")
    }

    @MainActor
    @Test("A library with nothing unplayed left settles rather than paging forever")
    func unplayedStopsWhenEverythingIsFinished() async {
        let server = ScriptedServer(descriptor: descriptor(.audiobookshelf))
        let serverID = server.descriptor.id
        let all = (0..<20).map { episode($0, server: serverID) }
        let scripted = ScriptedServer(
            descriptor: server.descriptor,
            catalogue: [LibraryCache.key(serverID: serverID, target: .latestEpisodes): all]
        )

        let store = makeStore(pageSize: 2)
        store.attach(servers: [.podcast: scripted])
        store.isFinished = { _ in true }
        store.select(LibraryFilter.unplayedEpisodes)
        await store.load()

        #expect(store.visibleEntries.isEmpty)
        // Bounded: the first page plus four fills, not the whole library.
        #expect(await scripted.requestedTargets.count <= 5)
    }
}

@Suite("Audiobookshelf browse targets")
struct AudiobookshelfBrowseTargetTests {

    @Test("A filter value is base64 and safe to put in a query string")
    func filtersAreEscaped() {
        // `+` is the one that matters: left as-is it reaches the server as a
        // space, and the filter silently matches nothing.
        let filter = AudiobookshelfServer.filter(group: "authors", value: "aut_ø?&=")
        #expect(filter.hasPrefix("authors."))
        #expect(!filter.contains("+"))
        #expect(!filter.contains("/"))
        #expect(!filter.contains("="))

        let encoded = String(filter.dropFirst("authors.".count))
        let decoded = encoded.removingPercentEncoding.flatMap { Data(base64Encoded: $0) }
        #expect(decoded.flatMap { String(data: $0, encoding: .utf8) } == "aut_ø?&=")
    }

    @Test("Authors decode, including one with no book count")
    func decodesAuthors() throws {
        let json = """
        {"authors":[{"id":"aut_1","name":"Ursula K. Le Guin","numBooks":9},
                    {"id":"aut_2","name":"  "}]}
        """
        let response = try JSONDecoder().decode(ABSAuthorsResponse.self, from: Data(json.utf8))

        #expect(response.authors.count == 2)
        #expect(response.authors[0].displayName == "Ursula K. Le Guin")
        #expect(response.authors[0].numBooks == 9)
        // A blank name would otherwise render as an empty, untappable-looking row.
        #expect(response.authors[1].displayName == "Unknown author")
        #expect(response.authors[1].numBooks == nil)
    }

    @Test("Series decode and report whether more pages exist")
    func decodesSeries() throws {
        let json = """
        {"results":[{"id":"ser_1","name":"Earthsea","books":[{"id":"li_1"},{"id":"li_2"}]},
                    {"id":"ser_2","name":"Hainish"}],
         "total":5}
        """
        let response = try JSONDecoder().decode(ABSSeriesResponse.self, from: Data(json.utf8))

        #expect(response.results.map(\.displayName) == ["Earthsea", "Hainish"])
        #expect(response.results[0].books?.count == 2)
        #expect(response.results[1].books == nil)
        #expect(response.hasMore(loadedSoFar: 2))
        #expect(!response.hasMore(loadedSoFar: 5))
    }

    @Test("Recent episodes decode from either shape the show title has appeared in")
    func decodesRecentEpisodes() throws {
        let json = """
        {"episodes":[
          {"id":"ep_1","libraryItemId":"li_1","title":"One","publishedAt":1700000000000,
           "audioFile":{"duration":1800.0},"podcast":{"metadata":{"title":"A Show"}}},
          {"id":"ep_2","libraryItemId":"li_2","title":"Two",
           "libraryItem":{"id":"li_2","media":{"metadata":{"title":"Another Show"}}}},
          {"id":"ep_3","title":"Orphan"}],
         "total":3}
        """
        let response = try JSONDecoder().decode(ABSRecentEpisodesResponse.self, from: Data(json.utf8))

        #expect(response.episodes.count == 3)
        #expect(response.episodes[0].showTitle == "A Show")
        #expect(response.episodes[0].duration == 1800)
        #expect(response.episodes[0].publishedDate == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(response.episodes[1].showTitle == "Another Show")
        // No library item means no `MediaID`, so the adapter drops it rather
        // than showing a row that cannot be played.
        #expect(response.episodes[2].libraryItemId == nil)
    }

    @Test("An author and a series are folders, not something to play")
    func authorsAndSeriesAreNotPlayable() {
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "x")
        #expect(!MediaEntry(id: id, role: .author, title: "Author").isPlayable)
        #expect(!MediaEntry(id: id, role: .series, title: "Series").isPlayable)
    }


    // MARK: - Remembering where you were

    @Test("The tab and filter come back after a relaunch")
    @MainActor
    func remembersSelection() async {
        let defaults = isolatedDefaults()
        let servers: [MediaKind: any MediaServer] = [
            .music: ScriptedServer(descriptor: descriptor(.navidrome)),
            .audiobook: ScriptedServer(descriptor: descriptor(.audiobookshelf))
        ]

        let first = makeStore(defaults: defaults)
        first.attach(servers: servers)
        first.select(LibraryTab.audiobooks)
        first.select(LibraryFilter.series)

        // A new store on the same defaults is what a relaunch looks like.
        let second = makeStore(defaults: defaults)
        #expect(second.tab == .audiobooks)
        #expect(second.filter == .series)
    }

    @Test("Each tab keeps its own filter across a relaunch, not just the last one")
    @MainActor
    func remembersFilterPerTab() async {
        let defaults = isolatedDefaults()
        let servers: [MediaKind: any MediaServer] = [
            .music: ScriptedServer(descriptor: descriptor(.navidrome)),
            .audiobook: ScriptedServer(descriptor: descriptor(.audiobookshelf))
        ]

        let first = makeStore(defaults: defaults)
        first.attach(servers: servers)
        first.select(LibraryFilter.artists)      // music → artists
        first.select(LibraryTab.audiobooks)
        first.select(LibraryFilter.authors)      // audiobooks → authors

        let second = makeStore(defaults: defaults)
        second.attach(servers: servers)
        #expect(second.tab == .audiobooks)
        #expect(second.filter == .authors)
        // Switching back must land on artists, not the music default.
        second.select(LibraryTab.music)
        #expect(second.filter == .artists)
    }

    @Test("Nothing stored means the defaults, not an empty screen")
    @MainActor
    func freshInstall() {
        let store = makeStore(defaults: isolatedDefaults())
        #expect(store.tab == .music)
        #expect(store.filter == .albums)
    }

    /// A remembered tab whose server has gone is corrected by `attach` rather
    /// than leaving the user staring at "nothing connected" over a library that
    /// is actually there.
    @Test("A remembered tab with no server falls back to one that has")
    @MainActor
    func fallsBackWhenServerMissing() async {
        let defaults = isolatedDefaults()

        let first = makeStore(defaults: defaults)
        first.attach(servers: [
            .music: ScriptedServer(descriptor: descriptor(.navidrome)),
            .audiobook: ScriptedServer(descriptor: descriptor(.audiobookshelf))
        ])
        first.select(LibraryTab.audiobooks)

        let second = makeStore(defaults: defaults)
        #expect(second.tab == .audiobooks)
        // Relaunched with only Navidrome connected.
        second.attach(servers: [.music: ScriptedServer(descriptor: descriptor(.navidrome))])
        #expect(second.tab == .music)
    }

    /// The fallback above must not be written back: a server down for one launch
    /// should not permanently move the listener off the tab they chose.
    @Test("A fallback does not overwrite the remembered choice")
    @MainActor
    func fallbackIsNotRemembered() async {
        let defaults = isolatedDefaults()

        let first = makeStore(defaults: defaults)
        first.attach(servers: [
            .music: ScriptedServer(descriptor: descriptor(.navidrome)),
            .audiobook: ScriptedServer(descriptor: descriptor(.audiobookshelf))
        ])
        first.select(LibraryTab.audiobooks)

        // Audiobookshelf is down this launch, so the screen falls back to Music.
        let second = makeStore(defaults: defaults)
        second.attach(servers: [.music: ScriptedServer(descriptor: descriptor(.navidrome))])
        #expect(second.tab == .music)

        // It comes back, and so does the choice.
        let third = makeStore(defaults: defaults)
        third.attach(servers: [
            .music: ScriptedServer(descriptor: descriptor(.navidrome)),
            .audiobook: ScriptedServer(descriptor: descriptor(.audiobookshelf))
        ])
        #expect(third.tab == .audiobooks)
    }

    /// Servers answer one at a time at launch, and `attach` runs for each.
    ///
    /// Seen on screen, 2026-10-02: the Library was left on Music, the app was
    /// relaunched, Audiobookshelf answered before Navidrome, and the Library
    /// opened on Audiobooks. The fallback for a missing server had fired
    /// while Navidrome was merely a moment behind, and nothing put the
    /// listener back when it arrived. The stored choice was untouched, so the
    /// two relaunch tests above could not see it.
    @Test("A tab whose server answers second is returned to")
    @MainActor
    func returnsToTheChosenTabWhenItsServerArrives() async {
        let defaults = isolatedDefaults()
        let navidrome = ScriptedServer(descriptor: descriptor(.navidrome))
        let shelf = ScriptedServer(descriptor: descriptor(.audiobookshelf))

        let first = makeStore(defaults: defaults)
        first.attach(servers: [.music: navidrome, .audiobook: shelf, .podcast: shelf])
        first.select(LibraryFilter.artists)

        // A relaunch. Audiobookshelf answers first, so the screen has to show
        // something that is there.
        let second = makeStore(defaults: defaults)
        second.attach(servers: [.audiobook: shelf, .podcast: shelf])
        #expect(second.tab == .audiobooks)

        // Navidrome a moment later: back to where the listener left it.
        second.attach(servers: [.music: navidrome, .audiobook: shelf, .podcast: shelf])
        #expect(second.tab == .music)
        #expect(second.filter == .artists)
    }

    /// The other half: a listener who has started using the tab they were
    /// moved to must not have it pulled from under them when the missing
    /// server turns up, which can be minutes later.
    @Test("A listener who chose something on the fallback tab is left there")
    @MainActor
    func choosingOnTheFallbackTabKeepsIt() async {
        let defaults = isolatedDefaults()
        let navidrome = ScriptedServer(descriptor: descriptor(.navidrome))
        let shelf = ScriptedServer(descriptor: descriptor(.audiobookshelf))

        let first = makeStore(defaults: defaults)
        first.attach(servers: [.music: navidrome, .audiobook: shelf, .podcast: shelf])
        first.select(LibraryFilter.artists)

        let second = makeStore(defaults: defaults)
        second.attach(servers: [.audiobook: shelf, .podcast: shelf])
        second.select(LibraryFilter.series)

        second.attach(servers: [.music: navidrome, .audiobook: shelf, .podcast: shelf])
        #expect(second.tab == .audiobooks)
        #expect(second.filter == .series)
    }

    @Test("A listener who scrolled the fallback tab is left there")
    @MainActor
    func scrollingTheFallbackTabKeepsIt() async {
        let defaults = isolatedDefaults()
        let navidrome = ScriptedServer(descriptor: descriptor(.navidrome))
        let shelfDescriptor = descriptor(.audiobookshelf)
        let books = (0..<5).map { index in
            MediaEntry(
                id: MediaID(serverID: shelfDescriptor.id, kind: .audiobook, remoteID: "book\(index)"),
                role: .book,
                title: "Book \(index)"
            )
        }
        let shelf = ScriptedServer(
            descriptor: shelfDescriptor,
            catalogue: [
                LibraryCache.key(serverID: shelfDescriptor.id, target: LibraryFilter.books.target): books
            ]
        )

        let first = makeStore(defaults: defaults)
        first.attach(servers: [.music: navidrome, .audiobook: shelf, .podcast: shelf])
        first.select(LibraryFilter.artists)

        let second = makeStore(defaults: defaults)
        second.attach(servers: [.audiobook: shelf, .podcast: shelf])
        await second.load()
        #expect(second.visibleEntries.count == 5)
        // Reading down the list is using it, as much as a tap is.
        second.rememberScroll(books[3].id)

        second.attach(servers: [.music: navidrome, .audiobook: shelf, .podcast: shelf])
        #expect(second.tab == .audiobooks)
    }

    @Test("A stored value that no longer exists is discarded, not trusted")
    @MainActor
    func discardsUnknownStoredValues() {
        let defaults = isolatedDefaults()
        defaults.set("holograms", forKey: "quietcast.library.tab")
        defaults.set(["music": "holograms"], forKey: "quietcast.library.filtersByTab")

        let store = makeStore(defaults: defaults)
        #expect(store.tab == .music)
        #expect(store.filter == .albums)
    }

    // MARK: - Favourites

    @Test("A favourite goes to the server that owns the entry, not the selected tab")
    @MainActor
    func favouritesFollowTheEntry() async {
        // Search spans every connected server, so a music result can be on
        // screen while the Audiobooks tab is selected. Sending the star to the
        // *filter's* server meant `star` went to Audiobookshelf, which refused
        // it — and the row's star simply never changed.
        let music = ScriptedServer(descriptor: descriptor(.navidrome))
        let books = ScriptedServer(descriptor: descriptor(.audiobookshelf))

        let store = makeStore(defaults: isolatedDefaults())
        store.attach(servers: [.music: music, .audiobook: books, .podcast: books])
        store.select(LibraryTab.audiobooks)

        let track = MediaEntry(
            id: MediaID(serverID: music.descriptor.id, kind: .music, remoteID: "tr-1"),
            role: .track,
            title: "Halflight"
        )
        await store.toggleFavourite(track)

        #expect(await music.favourited == [track.id])
        #expect(await books.favourited.isEmpty)
    }

    // MARK: - Where you were scrolled to

    @Test("Where a filter was scrolled to comes back after a relaunch")
    @MainActor
    func remembersScrollAnchor() async {
        let defaults = isolatedDefaults()
        let owner = descriptor(.audiobookshelf)
        let target = BrowseRequest.Target.latestEpisodes
        let episodes = (0..<10).map { episode($0, server: owner.id) }
        let servers: [MediaKind: any MediaServer] = [
            .podcast: ScriptedServer(
                descriptor: owner,
                catalogue: [LibraryCache.key(serverID: owner.id, target: target): episodes]
            )
        ]

        let first = makeStore(defaults: defaults)
        first.attach(servers: servers)
        first.select(LibraryFilter.latestEpisodes)
        await first.load()
        first.rememberScroll(episodes[6].id)

        // A new store on the same defaults is what a relaunch looks like. The
        // tab and filter already survived one; where you had read to did not, so
        // a long list put you back at the top of the part you had finished.
        let second = makeStore(defaults: defaults)
        second.attach(servers: servers)
        await second.load()
        #expect(second.filter == .latestEpisodes)
        #expect(second.restoredScroll() == episodes[6].id)
    }

    @Test("An anchor that is not loaded is not scrolled to")
    @MainActor
    func ignoresAbsentAnchor() async {
        // Asking to scroll to something absent does nothing now and then jumps
        // once it pages in, which is worse than starting at the top.
        let defaults = isolatedDefaults()
        let owner = descriptor(.audiobookshelf)
        let target = BrowseRequest.Target.latestEpisodes
        let episodes = (0..<3).map { episode($0, server: owner.id) }
        let servers: [MediaKind: any MediaServer] = [
            .podcast: ScriptedServer(
                descriptor: owner,
                catalogue: [LibraryCache.key(serverID: owner.id, target: target): episodes]
            )
        ]

        let store = makeStore(defaults: defaults)
        store.attach(servers: servers)
        store.select(LibraryFilter.latestEpisodes)
        await store.load()
        store.rememberScroll(MediaID(serverID: owner.id, kind: .podcast, remoteID: "show", subID: "ep99"))

        #expect(store.restoredScroll() == nil)
    }

    @Test("The top of the list is not worth remembering")
    @MainActor
    func ignoresTopAnchor() async {
        // Restoring to the first row is indistinguishable from not restoring,
        // and doing it anyway means an animated scroll to where the list already
        // was.
        let defaults = isolatedDefaults()
        let owner = descriptor(.audiobookshelf)
        let target = BrowseRequest.Target.latestEpisodes
        let episodes = (0..<3).map { episode($0, server: owner.id) }
        let servers: [MediaKind: any MediaServer] = [
            .podcast: ScriptedServer(
                descriptor: owner,
                catalogue: [LibraryCache.key(serverID: owner.id, target: target): episodes]
            )
        ]

        let store = makeStore(defaults: defaults)
        store.attach(servers: servers)
        store.select(LibraryFilter.latestEpisodes)
        await store.load()
        store.rememberScroll(episodes[0].id)

        #expect(store.restoredScroll() == nil)
    }

    @Test("A stored anchor that no longer parses is discarded")
    @MainActor
    func discardsUnparseableAnchor() {
        let defaults = isolatedDefaults()
        defaults.set(
            [LibraryFilter.albums.rawValue: "not-a-media-id"],
            forKey: "quietcast.library.anchorsByFilter"
        )

        let memory = MusicLibraryStore.restore(from: defaults)
        #expect(memory.anchors.isEmpty)
    }

    // MARK: - Sorting

    /// The sort has to reach the server. Reordering what has arrived would sort
    /// the first page and then append the second underneath it in its own
    /// order — correct at the top of the list and wrong the moment anyone
    /// scrolls, which is exactly the class of bug this project keeps shipping.
    @Test("Choosing a sort asks the server for it")
    @MainActor
    func sortReachesTheServer() async {
        let server = descriptor(.navidrome)
        let scripted = ScriptedServer(descriptor: server)
        let store = makeStore()
        store.attach(servers: [.music: scripted])
        await store.load()

        store.select(LibrarySort.title)
        await store.load()

        let sorts = await scripted.requestedSorts
        #expect(sorts.contains(.title), "the browse must carry the chosen ordering")
    }

    /// A second page arriving newest-first under a list sorted by title is the
    /// same bug one page further down.
    @Test("Paging keeps the ordering the first page was fetched with")
    @MainActor
    func pagingKeepsTheSort() async throws {
        let server = descriptor(.navidrome)
        let all = (0..<200).map { index in
            MediaEntry(
                id: MediaID(serverID: server.id, kind: .music, remoteID: "al\(index)"),
                role: .album,
                title: "Album \(index)"
            )
        }
        let scripted = ScriptedServer(
            descriptor: server,
            catalogue: [
                LibraryCache.key(serverID: server.id, target: .recentlyAdded(kind: .music)): all
            ]
        )
        let store = makeStore(pageSize: 60)
        store.attach(servers: [.music: scripted])
        await store.load()

        store.select(LibrarySort.creator)
        await store.load()
        await store.loadMore()

        let sorts = await scripted.requestedSorts
        #expect(sorts.filter { $0 == .creator }.count >= 2, "both the page and its successor")
        #expect(!sorts.suffix(1).contains(.recentlyAdded), "paging must not revert to the default")
    }

    /// An option that silently does nothing is worse than one that is absent —
    /// the same mistake as the favourite star that never changed. Audiobookshelf
    /// has no play-count ordering on a library listing, so it must not be
    /// offered there.
    @Test("Only orderings the server can honour are offered")
    @MainActor
    func unsupportedSortsAreNotOffered() {
        #expect(LibraryFilter.albums.sorts(on: .navidrome).contains(.mostPlayed))
        #expect(!LibraryFilter.books.sorts(on: .audiobookshelf).contains(.mostPlayed))
        #expect(!LibraryFilter.books.sorts(on: .audiobookshelf).contains(.random))

        for sort in LibrarySort.allCases {
            if sort.isSupported(by: .navidrome) { #expect(sort.subsonicListType != nil) }
            if sort.isSupported(by: .audiobookshelf) { #expect(sort.audiobookshelfKeyPath != nil) }
        }
    }

    /// Filters whose endpoint returns one unpaged list in the server's own
    /// order, and filters that are already ordered by the thing that makes them
    /// a list, have nothing to offer. A menu with one item is not a choice.
    @Test("Filters with nothing to sort by offer no sort control")
    @MainActor
    func filtersWithoutSortsOfferNone() {
        for filter in [LibraryFilter.artists, .playlists, .favourites, .authors,
                       .series, .booksInProgress, .latestEpisodes, .unplayedEpisodes] {
            #expect(filter.sorts.isEmpty, "\(filter.rawValue)")
            #expect(filter.sorts(on: .navidrome).isEmpty)
            #expect(filter.sorts(on: .audiobookshelf).isEmpty)
        }
    }

    /// Two orderings of the same target are two different pages. Sharing a key
    /// would serve the previous ordering's results and read as the sort not
    /// having applied — then apply on the next launch.
    @Test("A cache key separates one ordering from another")
    @MainActor
    func cacheKeyIncludesTheSort() {
        let id = UUID()
        let newest = LibraryCache.key(serverID: id, target: .recentlyAdded(kind: .music), sort: .recentlyAdded)
        let byTitle = LibraryCache.key(serverID: id, target: .recentlyAdded(kind: .music), sort: .title)

        #expect(newest != byTitle)
        // The default keeps the key it already has on disk, so an existing
        // cache is not orphaned by this change.
        #expect(newest == LibraryCache.key(serverID: id, target: .recentlyAdded(kind: .music)))
    }

    @Test("The chosen ordering survives a relaunch, per filter")
    @MainActor
    func sortIsRemembered() async {
        let defaults = isolatedDefaults()
        let store = makeStore(defaults: defaults)
        store.attach(servers: [.music: ScriptedServer(descriptor: descriptor(.navidrome))])
        await store.load()
        store.select(LibrarySort.title)

        let restored = MusicLibraryStore.restore(from: defaults)
        #expect(restored.sorts[.albums] == .title)
        #expect(restored.sorts[.books] == nil, "one filter's answer must not carry to another")
    }

    /// A stored choice from a build where a filter offered more orderings than
    /// this one does must not keep asking for one that is no longer listed.
    @Test("A stored ordering a filter no longer offers is discarded")
    @MainActor
    func staleStoredSortIsDropped() {
        let defaults = isolatedDefaults()
        defaults.set(
            [LibraryFilter.latestEpisodes.rawValue: LibrarySort.title.rawValue],
            forKey: "quietcast.library.sortsByFilter"
        )
        #expect(MusicLibraryStore.restore(from: defaults).sorts.isEmpty)
    }

    /// Browsing into a container must return the whole container.
    ///
    /// This asked for `limit: 500` once and threw `hasMore` away. Its only
    /// caller is "download this album" / "download this show", so a podcast with
    /// more episodes than that downloaded a prefix and reported success — the
    /// user finds out in a tunnel, which is the one place the answer matters.
    @Test("Browsing into a container pages until the server runs out")
    @MainActor
    func childrenPagesPastTheFirstPage() async throws {
        let server = descriptor(.audiobookshelf)
        let show = MediaEntry(
            id: MediaID(serverID: server.id, kind: .podcast, remoteID: "show"),
            role: .podcast,
            title: "A Long Running Show"
        )
        let all = (0..<640).map { episode($0, server: server.id) }

        let store = makeStore()
        store.attach(servers: [
            .podcast: ScriptedServer(
                descriptor: server,
                catalogue: [
                    LibraryCache.key(serverID: server.id, target: .podcast(id: "show")): all
                ]
            )
        ])

        let children = try await store.children(of: show)

        #expect(children.count == all.count, "every episode, not the first page")
        #expect(children.map(\.id) == all.map(\.id), "in order, with nothing repeated")
    }

    /// `LibraryFilter` carries its own `tab`, so a filter filed under the wrong
    /// one would show a tab's chips over another tab's content.
    @Test("A filter stored under the wrong tab is discarded")
    @MainActor
    func discardsMismatchedFilter() {
        let defaults = isolatedDefaults()
        defaults.set("music", forKey: "quietcast.library.tab")
        defaults.set(["music": LibraryFilter.authors.rawValue], forKey: "quietcast.library.filtersByTab")

        let store = makeStore(defaults: defaults)
        #expect(store.tab == .music)
        #expect(store.filter == .albums)
    }
}

@Suite("Library layout")
struct LibraryLayoutTests {

    /// The change this suite exists for. Four of the eleven sections drew as
    /// rows — artists, playlists, authors and series — which is what made the
    /// library read as a table of text next to an album page built around its
    /// cover. All four have covers worth showing.
    @Test("Sections with covers default to a grid")
    func coveredSectionsDefaultToGrid() {
        let gridded: [LibraryFilter] = [
            .albums, .favourites, .books, .booksInProgress, .shows,
            .artists, .playlists, .authors, .series
        ]
        for filter in gridded {
            #expect(filter.defaultLayout == .grid, "\(filter.rawValue) has artwork to show")
        }
    }

    /// And the one kind of content a grid genuinely cannot serve stays a list.
    /// An episode is told apart by its title, its date and how far through it
    /// you are; every episode of a show also shares one picture.
    @Test("Episodes stay a list, and are not offered the choice")
    func episodesStayAList() {
        for filter in [LibraryFilter.latestEpisodes, .unplayedEpisodes] {
            #expect(filter.defaultLayout == .list)
            #expect(!filter.offersLayoutChoice, "a switch that makes things worse is not a choice")
        }
    }

    @Test("Every other section can be switched")
    func everythingElseOffersTheChoice() {
        // The two episode lists, and Genres, which has no pictures to make
        // a grid of (1.3).
        let fixed: Set<LibraryFilter> = [.latestEpisodes, .unplayedEpisodes, .genres]
        let choosable = LibraryFilter.allCases.filter { $0.offersLayoutChoice }
        #expect(Set(choosable) == Set(LibraryFilter.allCases).subtracting(fixed))
    }

    /// People are circles; records and series are not.
    @Test("Only artists and authors draw as circles")
    func onlyPeopleAreCircles() {
        for filter in LibraryFilter.allCases {
            let expected = filter == .artists || filter == .authors
            #expect(filter.drawsArtworkAsCircle == expected, "\(filter.rawValue)")
        }
    }

    // MARK: - The stored preference

    private func emptyDefaults() -> any KeyValueStore {
        let suite = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        return suite
    }

    @Test("With no choice made, the default applies")
    func fallsBackToTheDefault() {
        let preference = LibraryLayoutPreference(defaults: emptyDefaults())
        #expect(preference.layout(for: .artists) == .grid)
        #expect(preference.layout(for: .latestEpisodes) == .list)
    }

    @Test("A choice is remembered, and only for the section it was made in")
    func choiceIsPerSection() {
        let defaults = emptyDefaults()
        let preference = LibraryLayoutPreference(defaults: defaults)

        preference.setLayout(.list, for: .artists)

        #expect(preference.layout(for: .artists) == .list, "the listener asked for rows")
        #expect(
            preference.layout(for: .playlists) == .grid,
            "wanting artists as rows says nothing about playlists"
        )
    }

    /// The table look has to be reachable *and* reversible — this is the whole
    /// reason the default changed rather than the option being removed.
    @Test("Switching back to the grid sticks")
    func choiceIsReversible() {
        let preference = LibraryLayoutPreference(defaults: emptyDefaults())
        preference.setLayout(.list, for: .playlists)
        preference.setLayout(.grid, for: .playlists)
        #expect(preference.layout(for: .playlists) == .grid)
    }

    /// Storing one for a section that does not offer the choice must not then
    /// be honoured — otherwise a stale value from an older build could put
    /// episodes into a grid nobody can switch out of.
    @Test("A stored layout for episodes is ignored")
    func episodesIgnoreAStoredLayout() {
        let defaults = emptyDefaults()
        defaults.set("grid", forKey: LibraryLayoutPreference.key(for: .latestEpisodes))

        #expect(LibraryLayoutPreference(defaults: defaults).layout(for: .latestEpisodes) == .list)
    }

    @Test("Each layout offers the other one")
    func layoutsToggle() {
        #expect(LibraryLayout.grid.other == .list)
        #expect(LibraryLayout.list.other == .grid)
    }
}
