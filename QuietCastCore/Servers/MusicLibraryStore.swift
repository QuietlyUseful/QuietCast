import Foundation
import Observation

/// Browse state for the music library.
///
/// Backed by `LibraryCache`: a section that has been visited before appears
/// immediately and refreshes behind what is on screen. Before that, every tab
/// switch refetched — `getArtists` is ~190KB against a real library and the
/// Subsonic protocol offers it no paging at all, so the wait was obvious.
///
/// Paging is real from the start, because the failure it prevents — loading
/// 30,000 tracks into memory — is the one the RSS-era `LibraryStore` had and the
/// reason it could not be kept.
@Observable
@MainActor
public final class MusicLibraryStore {

    public enum LoadState: Equatable {
        case idle
        case loading
        case loaded
        case failed(ServerError)
    }

    public private(set) var entries: [MediaEntry] = []
    public private(set) var state: LoadState = .idle
    public private(set) var hasMore = false
    /// The last page asked for did not arrive, and there is one to ask for.
    public private(set) var hasPagingFailed = false

    /// How far into the *server's* list the pages loaded so far reach.
    ///
    /// Not `entries.count`. An adapter that drops rows — Audiobookshelf skips
    /// e-books and items the server marks missing — hands back fewer entries
    /// than it read, so paging on `entries.count` re-requests a window already
    /// seen and, if a whole page was dropped, never advances at all. See
    /// `BrowsePage.consumedCount`; this is the running total of it, and it is
    /// what the next request's `offset` is counted in.
    @ObservationIgnored private var loadedCount = 0
    public private(set) var tab: LibraryTab = .music
    public private(set) var filter: LibraryFilter = .albums

    /// Whether an item has been listened to, for the filters that hide finished
    /// ones. Injected because positions belong to `ProgressCoordinator`, and a
    /// browse store that owned them would be two things at once.
    @ObservationIgnored public var isFinished: @MainActor (MediaID) -> Bool = { _ in false }

    /// Which kinds have a server behind them.
    ///
    /// Observed, and `serversByKind` deliberately is not. A view asks "is
    /// anything connected" and "which tabs can I offer", and both used to be
    /// answered by reading the `@ObservationIgnored` dictionary below — so
    /// `attach` could fill it and SwiftUI would never be told. `LibraryView`
    /// checks `isConnected` first and, when it is false, never goes on to read
    /// `entries` or `state`, which are the only observed things `attach`
    /// touches. Nothing in the tracked set changed, the body never re-ran, and
    /// **the Library sat on "Nothing connected" over a full library until
    /// something else — typing into search — forced a re-evaluation.**
    ///
    /// A `Set<MediaKind>` rather than the servers themselves because the
    /// existentials are not `Equatable`, and this is the whole of what the view
    /// needs.
    public private(set) var connectedKinds: Set<MediaKind> = []

    @ObservationIgnored private var serversByKind: [MediaKind: any MediaServer] = [:]
    /// Where each tab was last left, so switching away and back does not dump
    /// the user at the top of a different list than the one they were reading.
    @ObservationIgnored private var lastFilterByTab: [LibraryTab: LibraryFilter] = [:]
    /// The tab the listener was on when a missing server moved the screen off
    /// it, so `attach` can put them back when that server arrives.
    ///
    /// **Servers answer one at a time at launch, and `attach` runs for each.**
    /// With the Library left on Music and Audiobookshelf the first to answer,
    /// the fallback below moved the screen to Audiobooks, and nothing moved it
    /// back when Navidrome answered a moment later: the Library opened on a
    /// tab the listener had not chosen, for the whole launch, decided by which
    /// server was quicker (seen on an iOS 27 simulator, 2026-10-02). The
    /// stored choice was never touched, which is why it survived a relaunch
    /// and why no test of the stored value could see this.
    ///
    /// Cleared the moment the listener does anything with the tab they were
    /// moved to, a selection or a scroll, because from then on it is theirs,
    /// and a server turning up minutes later must not pull it away.
    @ObservationIgnored private var displacedTab: LibraryTab?

    /// The server that answers the filter currently selected.
    private var server: (any MediaServer)? { serversByKind[filter.kind] }
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// Whether `loadTask` is still running, so a caller knows the difference
    /// between a load to join and one that finished long ago.
    @ObservationIgnored private var isLoadInFlight = false
    /// Whether the next page is on its way.
    ///
    /// Two jobs. It stops a fast scroll firing overlapping requests for the same
    /// window, which is why it existed; and it is what the screen draws its
    /// footer from, which is why it is observed rather than ignored. Paging with
    /// no footer left a library that simply stopped at the bottom of the loaded
    /// page, indistinguishable from one that had no more to give.
    public private(set) var isLoadingMore = false
    @ObservationIgnored private let pageSize: Int
    @ObservationIgnored private let cache: LibraryCache
    @ObservationIgnored private let defaults: any KeyValueStore

    public init(
        pageSize: Int = 60,
        cache: LibraryCache = LibraryCache(),
        defaults: any KeyValueStore = PlatformDefaults.standard
    ) {
        self.pageSize = pageSize
        self.cache = cache
        self.defaults = defaults

        // Restored before any server attaches. `attach` moves off a tab whose
        // server is missing, so a remembered tab for a server that has since
        // been removed corrects itself rather than showing an empty screen.
        let remembered = Self.restore(from: defaults)
        lastFilterByTab = remembered.filters
        tab = remembered.tab
        filter = remembered.filters[remembered.tab] ?? remembered.tab.defaultFilter
        anchorsByFilter = remembered.anchors.compactMapValues(MediaID.init)
        sortsByFilter = remembered.sorts
    }

    // MARK: - Remembering where you were

    /// What the Library looked like when you last left it.
    ///
    /// The store already remembered the filter per tab so that switching away
    /// and back did not dump you at the top of a different list. This makes that
    /// survive a relaunch, which is the same promise over a longer gap — coming
    /// back to Music → Albums rather than to whatever the defaults happen to be.
    ///
    /// Only the *selection* is persisted, never the entries. Those belong to
    /// `LibraryCache`, which knows how to tell a stale page from a fresh one;
    /// storing a copy here would be a second cache with no staleness rule.
    struct BrowseMemory: Equatable {
        var tab: LibraryTab
        var filters: [LibraryTab: LibraryFilter]
        /// The entry each filter was last scrolled to, by its `MediaID` string.
        ///
        /// Only an anchor, never the list. Which item you were looking at is a
        /// fact about *you*; the items themselves belong to `LibraryCache`,
        /// which knows how to tell a stale page from a fresh one.
        var anchors: [LibraryFilter: String] = [:]
        /// How each filter was last ordered. Per filter rather than one global
        /// choice: "sorted by artist" is a sensible thing to want for albums
        /// and a meaningless one for Latest episodes, and a single setting
        /// would carry one filter's answer onto another.
        var sorts: [LibraryFilter: LibrarySort] = [:]
    }

    /// Reads back what was stored, discarding anything that no longer makes
    /// sense.
    ///
    /// Raw values are persisted, so a case renamed or removed in a later version
    /// comes back as `nil` rather than throwing — and a filter that belongs to a
    /// different tab than the one it is filed under is dropped, because
    /// `LibraryFilter` carries its own `tab` and the two disagreeing would show
    /// chips from one tab over another's content.
    static func restore(from defaults: any KeyValueStore) -> BrowseMemory {
        let tab = defaults.string(forKey: Keys.tab).flatMap(LibraryTab.init(rawValue:)) ?? .music

        var filters: [LibraryTab: LibraryFilter] = [:]
        let stored = defaults.dictionary(forKey: Keys.filters) as? [String: String] ?? [:]
        for (tabRaw, filterRaw) in stored {
            guard let tab = LibraryTab(rawValue: tabRaw),
                  let filter = LibraryFilter(rawValue: filterRaw),
                  filter.tab == tab
            else { continue }
            filters[tab] = filter
        }

        var anchors: [LibraryFilter: String] = [:]
        let storedAnchors = defaults.dictionary(forKey: Keys.anchors) as? [String: String] ?? [:]
        for (filterRaw, anchor) in storedAnchors {
            // A stored id that no longer parses belongs to a removed server or
            // an older identity format; dropping it lands the user at the top,
            // which is the same place they would have been without this feature.
            guard let filter = LibraryFilter(rawValue: filterRaw), MediaID(anchor) != nil else { continue }
            anchors[filter] = anchor
        }

        var sorts: [LibraryFilter: LibrarySort] = [:]
        let storedSorts = defaults.dictionary(forKey: Keys.sorts) as? [String: String] ?? [:]
        for (filterRaw, sortRaw) in storedSorts {
            guard let filter = LibraryFilter(rawValue: filterRaw),
                  let sort = LibrarySort(rawValue: sortRaw),
                  // A sort a filter no longer offers is dropped rather than
                  // reinstated — otherwise a stored choice from a build where
                  // Albums could sort by play count would keep asking for an
                  // ordering the current one does not list.
                  filter.sorts.contains(sort)
            else { continue }
            sorts[filter] = sort
        }

        return BrowseMemory(tab: tab, filters: filters, anchors: anchors, sorts: sorts)
    }

    private func remember() {
        defaults.set(tab.rawValue, forKey: Keys.tab)
        defaults.set(
            Dictionary(uniqueKeysWithValues: lastFilterByTab.map { ($0.key.rawValue, $0.value.rawValue) }),
            forKey: Keys.filters
        )
        defaults.set(
            Dictionary(uniqueKeysWithValues: anchorsByFilter.map { ($0.key.rawValue, $0.value.description) }),
            forKey: Keys.anchors
        )
        defaults.set(
            Dictionary(uniqueKeysWithValues: sortsByFilter.map { ($0.key.rawValue, $0.value.rawValue) }),
            forKey: Keys.sorts
        )
    }

    private enum Keys {
        static let tab = "quietcast.library.tab"
        static let filters = "quietcast.library.filtersByTab"
        static let anchors = "quietcast.library.anchorsByFilter"
        static let sorts = "quietcast.library.sortsByFilter"
    }

    // MARK: - Where you were scrolled to

    /// The entry each filter was last looking at.
    ///
    /// Not observed. It is written on every scroll settle, and publishing that
    /// would rebuild the very list being scrolled — the same shape of mistake as
    /// keying a `.task` on a position that moves every ten seconds.
    @ObservationIgnored private var anchorsByFilter: [LibraryFilter: MediaID] = [:]

    // MARK: - Sorting

    /// How each filter is ordered.
    ///
    /// **Observed**, unlike the scroll anchors above — the chip that shows the
    /// current sort is drawn from this, so a view that reads it has to be told
    /// when it changes. That distinction is the `@ObservationIgnored` bug this
    /// project has already paid for once.
    private var sortsByFilter: [LibraryFilter: LibrarySort] = [:]

    /// The ordering the current filter is showing.
    public var sort: LibrarySort {
        sortsByFilter[filter] ?? filter.defaultSort
    }

    /// The orderings the current filter can offer, against the server that
    /// actually answers it. Empty means no sort control should be drawn.
    public var availableSorts: [LibrarySort] {
        guard let kind = serversByKind[filter.kind]?.descriptor.kind else { return [] }
        return filter.sorts(on: kind)
    }

    /// Reorders the current filter and reloads it.
    ///
    /// A full reload rather than a re-sort of what is on screen: the library is
    /// paged, so ordering the loaded entries would sort the first page and then
    /// append the second underneath it in its own order — right at the top of
    /// the list and wrong as soon as anyone scrolls.
    public func select(_ sort: LibrarySort) {
        guard sort != self.sort, availableSorts.contains(sort) else { return }
        displacedTab = nil
        sortsByFilter[filter] = sort
        // The remembered scroll position belonged to the previous ordering, and
        // restoring it under a new one would jump to an unrelated place.
        anchorsByFilter[filter] = nil
        remember()

        entries = []

        loadedCount = 0
        hasMore = false
        state = .idle
        loadTask?.cancel()
        isLoadInFlight = true
        loadTask = Task { [weak self] in await self?.performLoad() }
    }

    /// Records where the current filter is scrolled to.
    ///
    /// The tab and the filter already survived a relaunch; where you were in the
    /// list did not, so coming back to a long library put you at the top of it —
    /// which is the part you had already read past.
    public func rememberScroll(_ id: MediaID?) {
        guard let id else { return }
        // Reading down a list is using it. The first entry is where a list
        // rests before anyone has touched it, so only a position past it
        // counts: see `displacedTab`.
        if id != visibleEntries.first?.id { displacedTab = nil }
        guard anchorsByFilter[filter] != id else { return }
        anchorsByFilter[filter] = id
        remember()
    }

    /// Where to scroll on arriving at the current filter, if that entry is
    /// actually loaded.
    ///
    /// Returns `nil` rather than a remembered id that is not on screen: asking
    /// to scroll to something absent does nothing now and then jumps once it
    /// pages in, which is worse than starting at the top.
    public func restoredScroll() -> MediaID? {
        guard let anchor = anchorsByFilter[filter] else { return nil }
        // The first entry is the top of the list, and scrolling to the top is
        // what not restoring looks like anyway.
        guard anchor != visibleEntries.first?.id else { return nil }
        return visibleEntries.contains { $0.id == anchor } ? anchor : nil
    }

    public func attach(servers: [MediaKind: any MediaServer]) {
        // The same objects, not the same ids: see `holdsTheSameServers`. A
        // server signed in to again is a new object, and everything loaded or
        // loading belongs to the old one's sign-in.
        guard !servers.holdsTheSameServers(as: serversByKind) else { return }
        // **Logged because this discards a loaded library**, and a device log
        // showing two full fetches of the same 248KB artist index per visit
        // cannot say whether the second was a refresh or a set of servers that
        // flickered and sent everything back to `.idle`. The two look identical
        // from outside and want opposite fixes.
        ServerLog.library.info(
            """
            Servers attached: \(Set(servers.keys).map(\.rawValue).sorted().joined(separator: ","), privacy: .public) \
            (was \(Set(self.serversByKind.keys).map(\.rawValue).sorted().joined(separator: ","), privacy: .public)) \
            — discarding \(self.entries.count, privacy: .public) loaded entries
            """
        )
        serversByKind = servers
        // The observed half. Everything the view branches on reads this.
        connectedKinds = Set(servers.keys)
        // A browse still running belongs to the servers that just went away;
        // letting it finish would write the old library over the new one.
        loadTask?.cancel()
        isLoadInFlight = false
        entries = []
        loadedCount = 0
        state = .idle

        if let wanted = displacedTab, serversByKind[wanted.kind] != nil {
            // The server the listener's own tab was waiting for has arrived,
            // and they have not touched the stand-in: back to where they left
            // it. See `displacedTab`.
            displacedTab = nil
            tab = wanted
            filter = lastFilterByTab[wanted] ?? wanted.defaultFilter
        } else if serversByKind[tab.kind] == nil, let fallback = availableTabs.first {
            // One server being down must not take another's library with it:
            // if the tab in front of the user has lost its server, move to one
            // that has one rather than showing "nothing connected" over a full
            // library.
            //
            // The first tab left behind is the one to return to, however many
            // fallbacks follow it.
            displacedTab = displacedTab ?? tab
            tab = fallback
            filter = lastFilterByTab[fallback] ?? fallback.defaultFilter
            // Deliberately not remembered. This is a fallback because a server
            // is missing, not a choice the listener made — persisting it would
            // mean a Navidrome that was down for one launch permanently moved
            // them off Music.
        }
    }

    /// Read from `connectedKinds`, not from `serversByKind` — see that property.
    public var isConnected: Bool { connectedKinds.contains(filter.kind) }

    /// Tabs that have a server behind them. Offering one that leads nowhere is
    /// worse than not offering it.
    public var availableTabs: [LibraryTab] {
        LibraryTab.allCases.filter { connectedKinds.contains($0.kind) }
    }

    /// The filters offered under the selected tab.
    public var availableFilters: [LibraryFilter] { tab.filters }

    /// Results with the current filter's own rules applied.
    ///
    /// Kept separate from `entries` so what is cached stays what the server
    /// said. Hiding finished episodes is a view of the page, not a different
    /// page — and a position changing must not invalidate the cache.
    public var visibleEntries: [MediaEntry] {
        guard filter.hidesFinished else { return entries }
        return entries.filter { !isFinished($0.id) }
    }

    // MARK: - Browsing

    /// Switches tab, returning to wherever that tab was last left.
    public func select(_ tab: LibraryTab) {
        guard tab != self.tab else { return }
        lastFilterByTab[self.tab] = filter
        self.tab = tab
        apply(lastFilterByTab[tab] ?? tab.defaultFilter)
    }

    public func select(_ filter: LibraryFilter) {
        guard filter != self.filter else { return }
        // A filter always belongs to its own tab, so selecting one from
        // elsewhere — a deep link, say — moves the tab with it rather than
        // leaving the chips showing a different tab's choices.
        tab = filter.tab
        apply(filter)
    }

    private func apply(_ filter: LibraryFilter) {
        // A choice. Whatever tab a missing server moved the listener off is
        // no longer where they are heading back to.
        displacedTab = nil
        self.filter = filter
        lastFilterByTab[filter.tab] = filter
        // Every route into a new selection goes through here, so this is the one
        // place that has to write.
        remember()
        entries = []
        loadedCount = 0
        hasMore = false
        hasPagingFailed = false
        state = .idle

        // Replaces any in-flight load rather than racing it. Tapping quickly
        // through the filters used to leave several browses running at once,
        // each writing its results over the last.
        loadTask?.cancel()
        isLoadInFlight = true
        loadTask = Task { [weak self] in await self?.performLoad() }
    }

    /// Loads the selected filter, joining a load already running.
    ///
    /// Selecting a filter starts its own load, and the screen asks for one when
    /// its servers change; both happening at once fetched the same page twice.
    /// A caller here always waits for a result, whichever request produced it.
    public func load(force: Bool = false) async {
        // `isLoadInFlight` rather than merely holding a task: a finished task is
        // still non-nil, and joining one of those would return instantly and
        // leave the screen on the spinner it was already showing.
        if isLoadInFlight, let existing = loadTask, !existing.isCancelled {
            await existing.value
            // A refresh means the user asked for current data, so joining
            // someone else's load is not enough on its own.
            guard force else { return }
        }
        isLoadInFlight = true
        let task = Task { [weak self] in await self?.performLoad(force: force) ?? () }
        loadTask = task
        await task.value
    }

    /// Cached results are shown immediately and the network refresh runs behind
    /// them, so switching filters is instant after the first visit. Without this
    /// every switch refetched — `getArtists` alone is ~190KB against a real
    /// library, and the protocol offers no paging for it.
    private func performLoad(force: Bool = false) async {
        defer { isLoadInFlight = false }
        guard let server else {
            state = .failed(.notAuthenticated)
            return
        }
        if !force, state == .loaded, !entries.isEmpty { return }
        // Not `loadTask?.cancel()` here: `apply` owns that task and cancelling
        // it from inside itself would abort the very load being started.

        let target = filter.target
        // The ordering is part of the key. Without it, choosing a new sort finds
        // the previous ordering's page still fresh in the cache, serves it, and
        // **returns without asking the server at all** — so the sort appears to
        // do nothing until the cache goes stale, and then works. Read once here
        // rather than per use, so the cached page and the request that refreshes
        // it cannot describe different orderings.
        let sort = self.sort
        let key = LibraryCache.key(serverID: server.id, target: target, sort: sort)
        let requested = filter

        var servedFromCache = false
        if !force, let cached = await cache.page(forKey: key), !cached.entries.isEmpty {
            // The user may have moved on while the read was in flight.
            guard filter == requested else { return }
            entries = cached.entries
            loadedCount = cached.consumedCount
            hasMore = cached.hasMore
            state = .loaded
            servedFromCache = true

            // Fresh enough that a refresh would only spend battery.
            if !cached.isStale(after: LibraryCache.staleness(for: target)) {
                await fillIfHiddenOut(requested)
                return
            }
        }

        if !servedFromCache {
            state = .loading
        }

        let request = BrowseRequest(target: target, offset: 0, limit: Self.pageLimit(for: target, pageSize: pageSize), sort: sort)
        do {
            let page = try await server.browse(request)
            guard !Task.isCancelled, filter == requested else { return }
            entries = page.entries
            loadedCount = page.consumedCount
            hasMore = page.hasMore
            hasPagingFailed = false
            state = .loaded
            await cache.store(page, forKey: key)
            // `force` is in the line because it is the difference between the
            // two explanations for a duplicated fetch: a forced load waits for
            // the one already running and then goes to the network regardless,
            // which is the sequential GET/Loaded/GET/Loaded pattern exactly.
            ServerLog.library.info(
                """
                Loaded \(page.entries.count, privacy: .public) entries for \
                \(requested.rawValue, privacy: .public)\(force ? " (forced)" : "", privacy: .public)
                """
            )
            await fillIfHiddenOut(requested)
        } catch let error as ServerError {
            guard !Task.isCancelled, error != .cancelled else { return }
            // A background refresh that fails must not blank out cached results
            // the user is already reading.
            guard !servedFromCache else {
                ServerLog.library.error(
                    "Refresh failed, keeping cached \(requested.rawValue, privacy: .public): \(LogSafe.describe(error), privacy: .public)"
                )
                return
            }
            state = .failed(error)
        } catch {
            guard !servedFromCache else { return }
            state = .failed(.network(detail: error.localizedDescription))
        }
    }

    /// Appends the next page. No-op while one is already in flight, so a fast
    /// scroll cannot fire several overlapping requests for the same window.
    public func loadMore() async {
        guard let server, hasMore, state == .loaded, !isLoadingMore else { return }
        isLoadingMore = true
        hasPagingFailed = false
        defer { isLoadingMore = false }

        let requested = filter
        // The same ordering as the page above it. Without this the next page
        // would arrive newest-first under a list sorted by title.
        let request = BrowseRequest(
            target: requested.target,
            offset: loadedCount,
            limit: Self.pageLimit(for: requested.target, pageSize: pageSize),
            sort: sort
        )
        do {
            let page = try await server.browse(request)
            guard !Task.isCancelled, filter == requested else { return }
            // Servers can repeat an entry across page boundaries when the library
            // changes mid-scroll; de-duplicate rather than showing it twice.
            let known = Set(entries.map(\.id))
            entries.append(contentsOf: page.entries.filter { !known.contains($0.id) })
            loadedCount += page.consumedCount
            hasMore = page.hasMore
        } catch {
            // A failed page must not discard what is already on screen, **nor
            // end the list**: `hasMore = false` here made one dropped request
            // the end of the library until a pull to refresh (§3.100). The
            // last row coming back on screen, or the button, asks again.
            guard !Task.isCancelled, filter == requested else { return }
            hasPagingFailed = true
            ServerLog.library.error(
                "Paging failed: \(LogSafe.describe(error), privacy: .public)"
            )
        }
    }

    /// Keeps paging while a filter has hidden everything the server sent.
    ///
    /// Paging is driven by the last row appearing on screen, so a first page of
    /// Unplayed where every episode has been listened to would show an empty
    /// list with nothing left to trigger the next page — and read as "you're all
    /// caught up" while unplayed episodes sat one page behind. Bounded, because
    /// a genuinely finished library would otherwise walk the whole thing.
    private func fillIfHiddenOut(_ requested: LibraryFilter, maximumPages: Int = 4) async {
        guard requested.hidesFinished else { return }
        var pages = 0
        while visibleEntries.isEmpty, hasMore, pages < maximumPages, filter == requested, !Task.isCancelled {
            let before = entries.count
            await loadMore()
            // A page that added nothing means the server has stopped giving us
            // anything new; looping again would spin.
            guard entries.count > before else { break }
            pages += 1
        }
    }

    // MARK: - Children

    /// Browses into an artist, album or playlist.
    /// How much of a list one page asks for. The Artists index comes from
    /// the server whole (`getArtists` has no paging) and the A to Z rail
    /// needs every letter on the page, so it is taken whole rather than in
    /// sixties; everything else pages.
    nonisolated static func pageLimit(for target: BrowseRequest.Target, pageSize: Int) -> Int {
        switch target {
        case .artists, .libraryRoot: 10_000
        default: pageSize
        }
    }

    /// An artist's Top songs row (`MediaServer.topSongs`), empty when the
    /// server has none or cannot be reached: the row is hidden, never shown
    /// empty or as an error, since the albums beneath it are the page.
    public func similarArtists(to artist: MediaEntry) async -> [MediaEntry] {
        guard artist.role == .artist, let server = serversByKind[artist.id.kind] else { return [] }
        return (try? await server.similarArtists(to: artist.id)) ?? []
    }

    /// An artist's Top songs row, as below.
    public func topSongs(of artist: MediaEntry) async -> [MediaEntry] {
        guard artist.role == .artist, let server = serversByKind[artist.id.kind] else { return [] }
        return (try? await server.topSongs(byArtistNamed: artist.title)) ?? []
    }

    public func children(of entry: MediaEntry) async throws -> [MediaEntry] {
        guard let server = serversByKind[entry.id.kind] else { throw ServerError.notAuthenticated }

        // A podcast's children are its episodes. Books have none — they are
        // played directly — which is why the caller must branch on `isPlayable`
        // rather than navigating into everything.
        let target: BrowseRequest.Target = switch entry.role {
        case .artist: .artist(id: entry.id.remoteID)
        case .album: .album(id: entry.id.remoteID)
        case .playlist: .playlist(id: entry.id.remoteID)
        case .podcast: .podcast(id: entry.id.remoteID)
        case .author: .author(id: entry.id.remoteID)
        case .series: .seriesBooks(id: entry.id.remoteID)
        case .genre: .genre(name: entry.id.remoteID)
        case .book, .track, .episode:
            throw ServerError.notSupported(capability: "\(entry.role.rawValue) is played, not opened")
        }

        let key = LibraryCache.key(serverID: server.id, target: target)
        if let cached = await cache.page(forKey: key),
           !cached.entries.isEmpty,
           !cached.isStale(after: LibraryCache.staleness(for: target)) {
            return cached.entries
        }

        let page = try await server.fullBrowse(target: target)
        await cache.store(page, forKey: key)
        return page.entries
    }

    /// A book's chapters, which its page lists in place of children: a book
    /// has none to browse, and `children(of:)` refuses one.
    ///
    /// Not cached. They come with the play session (Audiobookshelf says which
    /// files back the book and where each chapter falls only when one is
    /// opened), the same round trip Play would cost.
    public func chapters(of book: MediaEntry) async throws -> [Chapter] {
        guard let server = serversByKind[book.id.kind] else { throw ServerError.notAuthenticated }
        return try await server.chapters(for: book.id)
    }

    // MARK: - Playback

    /// Resolves everything needed to play an entry, including its `Timeline`.
    ///
    /// Takes the whole entry rather than its ID so adapters that can build from
    /// browse results avoid a round trip.
    public func playbackItem(for entry: MediaEntry) async throws -> PlaybackItem {
        guard let server = serversByKind[entry.id.kind] else { throw ServerError.notAuthenticated }
        guard entry.isPlayable else {
            throw ServerError.notSupported(capability: "\(entry.role.rawValue) is not playable on its own")
        }
        return try await server.playbackItem(for: entry)
    }

    /// What a Download tap queues. See `MediaServer.downloadItem(for:)`.
    public func downloadItem(for entry: MediaEntry) async throws -> PlaybackItem {
        guard let server = serversByKind[entry.id.kind] else { throw ServerError.notAuthenticated }
        guard entry.isPlayable else {
            throw ServerError.notSupported(capability: "\(entry.role.rawValue) is not playable on its own")
        }
        return try await server.downloadItem(for: entry)
    }

    // MARK: - Artwork

    /// Resolves a cover-art URL for an entry.
    ///
    /// Subsonic addresses cover art by its own opaque `coverArt` token, which is
    /// a different identifier space from entity IDs, and the URL has to carry
    /// auth in its query string — so this cannot be built by the view.
    public func artworkURL(for entry: MediaEntry, size: Int = 300) async -> URL? {
        switch entry.artwork {
        case let .url(url), let .local(url):
            // Already resolved. `.url` is a cover captured at download time;
            // `.local` is the cover **file** downloaded beside the audio.
            //
            // **`.local` used to fall in with `.none` here, and that was a
            // regression this project has now made twice.** §3.45 is the same
            // shape: a change that turns one `ArtworkRef` case into another
            // has to be checked against *every* switch over the enum, not the
            // one that was complained about. When downloads started storing
            // their covers on disk, `DownloadManifest.artwork` began returning
            // `.local` — and these two resolvers, which every Home card and
            // every Library row goes through, threw it away and drew a letter
            // tile. Worse than before the change: the `.url` it replaced at
            // least worked while the server was reachable.
            return url
        case let .remote(id):
            guard let server = serversByKind[entry.id.kind] else { return nil }
            return try? await server.artworkURL(for: id, size: size)
        case .none:
            return nil
        }
    }

    // MARK: - Favourites

    /// - Returns: whether the server accepted it, so the screen can say when
    ///   it did not. A star that silently fails to change reads as a missed tap.
    @discardableResult
    public func toggleFavourite(_ entry: MediaEntry) async -> Bool {
        // The entry's own server, not the selected filter's. Search returns
        // results from every connected server at once, so toggling a star on a
        // music result while Audiobooks was selected sent `star` to
        // Audiobookshelf — which has no favourites and refused it. The star in
        // the row simply never changed, and the log said "not supported" for a
        // server that was never asked about.
        guard let server = serversByKind[entry.id.kind] else { return false }
        do {
            try await server.setFavourite(entry.id, favourite: !entry.isFavourite)
            if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                // A memberwise copy. This was written out field by field, and so
                // dropped `publishedAt` — the only thing the newest-first
                // podcast shelf sorts on — from any episode whose star was
                // touched.
                entries[index] = entry.settingFavourite(!entry.isFavourite)
            }
            return true
        } catch {
            ServerLog.library.error(
                "Favourite toggle failed: \(LogSafe.describe(error), privacy: .public)"
            )
            return false
        }
    }
}
