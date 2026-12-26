import Foundation
import Observation

/// Search, as a destination rather than a field on another screen.
///
/// Search used to live inside the Library tab, which made it something you had
/// to be *already browsing* to reach — and Library is three rows of chrome deep
/// before the field. Apple Music, Spotify and Amazon Music all give search its
/// own tab, because looking for a title you already have in mind is a different
/// job from browsing, and it is the more common one.
///
/// Its own store rather than the Library's, for a reason that would otherwise
/// have bitten quietly: `MusicLibraryStore` persists which tab and filter you
/// were last on. A second instance of it would be a second writer to those
/// keys, and the two would overwrite each other's memory of where you were —
/// the Library coming back to the wrong filter after a relaunch, with nothing
/// to point at.
@Observable
@MainActor
public final class SearchStore {

    /// Results for one kind. Search spans every connected server, so the answer
    /// is a set of groups rather than a list.
    public struct Section: Identifiable, Sendable, Equatable {
        public let kind: MediaKind
        public let entries: [MediaEntry]
        public var id: MediaKind { kind }
    }

    /// Below this a query is not sent.
    ///
    /// Public because the view has to tell "too short to ask yet" apart from
    /// "asked, and there is nothing" — it could not, so typing the first letter
    /// produced a full-screen **"No Results for 'A'"** on a library containing
    /// Aladdin.
    public nonisolated static let minimumLength = 2
    /// Enough to be useful, few enough to fit above the fold without scrolling.
    public static let maximumRecents = 8

    public private(set) var sections: [Section] = []
    /// The results as the screen draws them: a top result, then a group per
    /// kind of thing. See `SearchLayout`.
    public private(set) var layout: SearchLayout = .empty
    /// The query the current results answer.
    @ObservationIgnored private var answeredQuery = ""
    /// Every result, flattened. Playback queues from a flat list.
    public private(set) var results: [MediaEntry] = []
    public private(set) var isSearching = false
    /// Kinds whose server did not answer this query. Their absence from the
    /// results is not an answer, and "No Results" said it was (§3.100).
    public private(set) var failedKinds: Set<MediaKind> = []
    /// How long one server may hold up the others' answers.
    @ObservationIgnored var searchLimit: Duration = .seconds(12)
    /// Groups the server has another page of (`SearchResults.more`): their
    /// "Load more".
    public private(set) var moreAvailable: Set<SearchLayout.Group> = []
    /// Groups whose next page is on its way.
    public private(set) var loadingMore: Set<SearchLayout.Group> = []
    /// How many of each group the server has handed over, which is where its
    /// next page starts. Not what is shown: the top result came from a group.
    @ObservationIgnored private var fetchedCounts: [SearchLayout.Group: Int] = [:]
    /// Moves on with every new query, so a page that arrives for the last one
    /// is dropped.
    @ObservationIgnored private var generation = 0
    /// What has been searched for before, newest first.
    public private(set) var recents: [String] = []

    /// Which kinds have a server behind them. Observed, and `serversByKind`
    /// deliberately is not — the same rule the Library store learned the hard
    /// way, where a view read a property derived from an ignored dictionary and
    /// was never told it had changed.
    public private(set) var connectedKinds: Set<MediaKind> = []

    @ObservationIgnored private var serversByKind: [MediaKind: any MediaServer] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    /// What was last asked for, as typed: kept so that a change of servers
    /// can ask it again (`attach`). Not observed; no view reads it.
    @ObservationIgnored private var askedQuery = ""
    @ObservationIgnored private let defaults: any KeyValueStore

    public init(defaults: any KeyValueStore = PlatformDefaults.standard) {
        self.defaults = defaults
        recents = (defaults.array(forKey: Keys.recents) as? [String] ?? [])
            .prefix(Self.maximumRecents)
            .map { $0 }
    }

    public var isConnected: Bool { !connectedKinds.isEmpty }

    /// What Search shows while something is connected, for what is in the
    /// field now. Was decided in iOS's `SearchView`; here so Android shows
    /// the same thing at the same moment.
    public func state(for query: String) -> SearchState {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .idle }
        if trimmed.count < Self.minimumLength { return .tooShort }
        if isSearching { return .searching }
        if layout.isEmpty { return failedKinds.isEmpty ? .nothingFound : .failed }
        return .found
    }

    /// The Library filters an empty Search offers to jump to: each connected
    /// tab's first, in the Library's order.
    public var browseFilters: [LibraryFilter] {
        LibraryTab.allCases
            .filter { connectedKinds.contains($0.kind) }
            .map(\.defaultFilter)
    }

    public func attach(servers: [MediaKind: any MediaServer]) {
        // The same objects, not the same ids: see `holdsTheSameServers`.
        guard !servers.holdsTheSameServers(as: serversByKind) else { return }
        serversByKind = servers
        connectedKinds = Set(servers.keys)
        // Results from a server that has gone away are not results. But the
        // words in the field are still the question, and the field does not
        // change when a server does: asked again, of the servers there are
        // now. Clearing alone left "No Results" under a query until the
        // listener typed something.
        let asked = askedQuery
        clear()
        if !asked.isEmpty { search(asked) }
    }

    /// Reading order for the groups: the same order as the Library tabs, so the
    /// two screens do not disagree about where audiobooks sit.
    static func rank(_ kind: MediaKind) -> Int {
        switch kind {
        case .music: 0
        case .audiobook: 1
        case .podcast: 2
        }
    }

    /// Searches **every connected server**, not one medium's.
    ///
    /// Scoping to a selected tab meant a listener had to already know which
    /// medium a title belonged to before they could search for it — and a wrong
    /// guess said "no results", which is indistinguishable from the thing not
    /// existing. Nobody thinks "this is an audiobook, so I should switch tabs
    /// first"; they think of a title.
    ///
    /// Debounced so typing does not fire a request per keystroke, and the
    /// per-kind requests run concurrently: three sequential round trips to a
    /// home server over a phone connection is a visible wait.
    public func search(_ query: String) {
        task?.cancel()
        resetPaging()
        askedQuery = query

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= Self.minimumLength else {
            sections = []
            results = []
            layout = .empty
            failedKinds = []
            isSearching = false
            return
        }

        isSearching = true
        let targets = serversByKind
        let limit = searchLimit

        task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }

            var found: [Section] = []
            var more: Set<SearchLayout.Group> = []
            var failed: Set<MediaKind> = []
            await withTaskGroup(of: (MediaKind, SearchResults?).self) { group in
                for (kind, server) in targets {
                    group.addTask {
                        let answer = await AppServices.answer(within: limit) { () -> Result<SearchResults, any Error> in
                            do { return .success(try await server.search(trimmed, scope: .kind(kind))) } catch { return .failure(error) }
                        } ?? .failure(ServerError.network(detail: "timed out"))
                        switch answer {
                        case let .success(results):
                            return (kind, results)
                        case let .failure(error):
                            // One server failing must not empty the whole
                            // screen — the others still have answers.
                            ServerLog.library.error(
                                "Search failed for \(kind.rawValue, privacy: .public): \(LogSafe.describe(error), privacy: .public)"
                            )
                            return (kind, nil)
                        }
                    }
                }
                for await (kind, answer) in group {
                    guard let answer else { failed.insert(kind); continue }
                    guard !answer.entries.isEmpty else { continue }
                    found.append(Section(kind: kind, entries: answer.entries))
                    // Only a group this server's kind fills can be paged here.
                    more.formUnion(answer.more.filter { $0.kind == kind })
                }
            }

            guard !Task.isCancelled else { return }
            found.sort { Self.rank($0.kind) < Self.rank($1.kind) }
            sections = found
            results = found.flatMap(\.entries)
            layout = SearchLayout.arrange(results, query: trimmed)
            answeredQuery = trimmed
            fetchedCounts = Dictionary(grouping: results) { SearchLayout.Group(role: $0.role) }.mapValues(\.count)
            moreAvailable = more
            failedKinds = failed
            // **Not remembered here.** This runs whenever typing pauses, and
            // real typing pauses between letters: the developer's recents read
            // "Sch", "Schmi", "Schmig" (2026-09-27). A query becomes a recent
            // only when it is chosen, through `commit`.
            ServerLog.library.info(
                "Search '\(trimmed, privacy: .private(mask: .hash))': \(self.results.count, privacy: .public) result(s) across \(found.count, privacy: .public) kind(s)"
            )
            isSearching = false
        }
    }

    public func clear() {
        task?.cancel()
        resetPaging()
        askedQuery = ""
        sections = []
        results = []
        layout = .empty
        failedKinds = []
        isSearching = false
    }

    /// The servers behind `failedKinds`, named once each.
    public var unansweredServers: [String] {
        ServerKind.allCases.filter { !failedKinds.isDisjoint(with: $0.providedKinds) }.map(\.displayName)
    }

    // MARK: - Load more

    /// Asks the server for the next page of one group, for its "Load more",
    /// and adds it below what is already shown (`SearchLayout.appending`).
    ///
    /// Search stopped at the server's first page, 20 artists or albums, and
    /// "Show all" only opened out what that page held: a search for a common
    /// word had no way to the rest (Android feedback, 2026-10-25).
    /// - Returns: false when the server did not answer, so the screen can say
    ///   so; the button stays for another try.
    @discardableResult
    public func loadMore(_ group: SearchLayout.Group) async -> Bool {
        guard moreAvailable.contains(group), !loadingMore.contains(group),
              let server = serversByKind[group.kind] else { return true }
        let query = answeredQuery
        let offset = fetchedCounts[group] ?? 0
        let asked = generation
        loadingMore.insert(group)

        let page: SearchResults
        do {
            page = try await server.search(query, more: group, offset: offset)
        } catch {
            ServerLog.library.error(
                "Search page failed for \(group.rawValue, privacy: .public): \(LogSafe.describe(error), privacy: .public)"
            )
            if generation == asked { loadingMore.remove(group) }
            return false
        }
        // A new query since: these are answers to a question nobody is asking.
        guard generation == asked else { return true }
        loadingMore.remove(group)

        fetchedCounts[group, default: 0] += page.entries.count
        if page.entries.isEmpty || !page.more.contains(group) {
            moreAvailable.remove(group)
        }
        let shown = Set(results.map(\.id))
        let fresh = page.entries.filter { !shown.contains($0.id) }
        results.append(contentsOf: fresh)
        if let index = sections.firstIndex(where: { $0.kind == group.kind }) {
            sections[index] = Section(kind: group.kind, entries: sections[index].entries + fresh)
        }
        layout = layout.appending(fresh, query: query)
        return true
    }

    private func resetPaging() {
        generation += 1
        moreAvailable = []
        loadingMore = []
        fetchedCounts = [:]
    }

    /// Remembers a search the listener chose: they submitted it, or opened or
    /// played one of its results. Only a query that found something is worth
    /// offering again.
    public func commit(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= Self.minimumLength else { return }
        guard trimmed.caseInsensitiveCompare(answeredQuery) == .orderedSame, !results.isEmpty else { return }
        remember(trimmed)
    }

    // MARK: - Recent searches

    /// Newest first, case-insensitively de-duplicated, capped.
    ///
    /// Case-insensitive because "frozen" and "Frozen" are the same search to
    /// the person who typed them, and a list showing both is a list that has
    /// misunderstood what it is for.
    private func remember(_ query: String) {
        var updated = recents.filter { $0.caseInsensitiveCompare(query) != .orderedSame }
        updated.insert(query, at: 0)
        recents = Array(updated.prefix(Self.maximumRecents))
        defaults.set(recents, forKey: Keys.recents)
    }

    public func removeRecent(_ query: String) {
        recents.removeAll { $0 == query }
        defaults.set(recents, forKey: Keys.recents)
    }

    /// What someone reaches for when they do not want a record of what they
    /// looked for. A self-hosted app with no accounts should honour that
    /// locally as readily as it refuses to send it anywhere.
    public func clearRecents() {
        recents = []
        defaults.removeObject(forKey: Keys.recents)
    }

    private enum Keys {
        static let recents = "quietcast.search.recents"
    }

    // MARK: - Playback and artwork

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

    /// What is inside a container, for the long-press menu's "Download" on a
    /// search result that is an album rather than a track.
    ///
    /// Deliberately thinner than `MusicLibraryStore.children(of:)`, the same
    /// way `HomeStore`'s copy is: no cache, because this answers one
    /// long-press rather than backing a browse. Paging is not optional.
    public func children(of entry: MediaEntry) async throws -> [MediaEntry] {
        guard let server = serversByKind[entry.id.kind] else { throw ServerError.notAuthenticated }

        let target: BrowseRequest.Target = switch entry.role {
        case .album: .album(id: entry.id.remoteID)
        case .podcast: .podcast(id: entry.id.remoteID)
        case .playlist: .playlist(id: entry.id.remoteID)
        default:
            throw ServerError.notSupported(capability: "\(entry.role.rawValue) has no children to list")
        }

        // Paged, for the reason `MediaServer.fullBrowse` exists — see
        // `HomeStore.children(of:)`, which carried the identical unfixed copy.
        return try await server.fullBrowse(target: target).entries
    }

    // MARK: - Favourites

    /// The entry's own server, not the selected tab — search spans every
    /// connected server at once, so there is no "selected tab" to answer from
    /// in the first place. `MusicLibraryStore.toggleFavourite` learned this
    /// the same way: routing by tab instead of by the entry sent a music
    /// favourite to Audiobookshelf.
    /// - Returns: whether the server accepted it, so the screen can say when
    ///   it did not. A star that silently fails to change reads as a missed tap.
    @discardableResult
    public func toggleFavourite(_ entry: MediaEntry) async -> Bool {
        guard let server = serversByKind[entry.id.kind] else { return false }
        do {
            try await server.setFavourite(entry.id, favourite: !entry.isFavourite)
            // A memberwise copy, not a hand-written one — see
            // `MediaEntry.settingFavourite`'s own doc comment for what a
            // field-by-field copy has already cost this codebase once.
            let updated = entry.settingFavourite(!entry.isFavourite)
            if let index = results.firstIndex(where: { $0.id == entry.id }) {
                results[index] = updated
            }
            if let sectionIndex = sections.firstIndex(where: { $0.kind == entry.id.kind }) {
                let entries = sections[sectionIndex].entries.map { $0.id == entry.id ? updated : $0 }
                sections[sectionIndex] = Section(kind: entry.id.kind, entries: entries)
            }
            // In place: arranged again, a page added by "Load more" would be
            // ranked in among the rows above it.
            layout = layout.replacing(updated)
            return true
        } catch {
            ServerLog.library.error(
                "Favourite toggle failed: \(LogSafe.describe(error), privacy: .public)"
            )
            return false
        }
    }

    public func artworkURL(for entry: MediaEntry, size: Int = 300) async -> URL? {
        guard let server = serversByKind[entry.id.kind] else { return nil }
        switch entry.artwork {
        case let .url(url), let .local(url): return url
        case .none: return nil
        case let .remote(id): return try? await server.artworkURL(for: id, size: size)
        }
    }
}

/// See `SearchStore.state(for:)`.
public enum SearchState: Equatable, Sendable {
    /// Nothing typed: recents and Browse.
    case idle
    /// Fewer than `SearchStore.minimumLength` characters.
    case tooShort
    case searching
    /// Nothing to show, and a server that did not answer.
    case failed
    case nothingFound
    case found
}
