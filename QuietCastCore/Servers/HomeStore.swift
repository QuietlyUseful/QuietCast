import Foundation
import Observation

/// Content for the Home tab.
///
/// Two shelves, both of which the design asked for and neither of which the
/// placeholder Home had: what you are part way through, and what is new across
/// every connected server.
@Observable
@MainActor
public final class HomeStore {

    public struct Shelf: Identifiable, Sendable {
        public let kind: MediaKind
        public let entries: [MediaEntry]
        /// What orders it: Recently added, or, for music, Recently played
        /// and Most played. Its "See all" opens the Library on that sort.
        public var sort: LibrarySort = .recentlyAdded
        public var id: String { "\(kind.rawValue)-\(sort.rawValue)" }

        public init(kind: MediaKind, entries: [MediaEntry], sort: LibrarySort = .recentlyAdded) {
            self.kind = kind
            self.entries = entries
            self.sort = sort
        }

        /// The Library list "See all" opens, and the sort it is on.
        public var seeAll: LibraryFilter { LibraryFilter.seeAll(from: kind) }
    }

    /// Books and podcasts with a saved position, most recently listened first.
    public private(set) var continueListening: [MediaEntry] = []
    /// Recently added, one shelf per connected kind.
    public private(set) var recentlyAdded: [Shelf] = []
    /// Music's Recently played and Most played (`getAlbumList2` recent and
    /// frequent), Spotify's two shelves this Home lacked. Empty shelves are
    /// left out, never shown empty.
    public private(set) var played: [Shelf] = []
    public private(set) var isLoading = false
    public private(set) var hasLoadedOnce = false

    /// Which kinds have a server behind them. Observed; `serversByKind` is not.
    ///
    /// Home never showed the fault `MusicLibraryStore.connectedKinds` documents
    /// — its body reads `isLoading` and the shelves, which do change — but
    /// `isConnected` was derived from an unobserved dictionary here too, so the
    /// first branch that read it *before* anything else would have inherited
    /// the same stale render. Fixed at the source rather than left as a trap.
    public private(set) var connectedKinds: Set<MediaKind> = []

    /// An entry for something already on this device, resolved from the
    /// download manifests alone.
    ///
    /// **Continue listening is the one shelf that does not need a server**, and
    /// it was the one shelf that behaved as though it did: every row was
    /// resolved with `server.entry(for:)`, so on a phone with no signal the
    /// shelf was empty over a book the listener was eight hours into and had
    /// downloaded for exactly that walk. Home fell back to a flat list of
    /// everything downloaded instead, which answers "what do I have" rather
    /// than "what was I in the middle of".
    ///
    /// Defaulted rather than injected at every call site: `HomeStore` is
    /// created by whichever screen wants one — Home owns a `@State` copy,
    /// CarPlay another — and a dependency each of them has to remember to wire
    /// is the shape of every "built once, connected nowhere" fault in this
    /// project. Replaceable, for tests.
    @ObservationIgnored
    public var offlineEntry: @MainActor (MediaID) -> MediaEntry? = { id in
        // **Any completed part, not only a whole download.** This fed Continue
        // listening and the car's Resume list; demanding `isPlayableOffline`
        // (fully complete) made a book that lost a part or two vanish from the
        // list entirely — "Harry Potter just wasn't there to select
        // whatsoever" — because the shelf then fell to `server.entry(for:)`,
        // which on no signal does not answer. The row only needs a title and a
        // cover to stand on; the ring and the time-left come from
        // `LocalProgress`, which is on disk regardless. `offlineItem` plays
        // whatever parts are present when it is tapped.
        guard let manifest = DownloadManager.shared.manifest(for: id),
              manifest.parts.contains(where: { $0.state.isCompleted })
        else { return nil }
        return manifest.asMediaEntry
    }

    @ObservationIgnored private var serversByKind: [MediaKind: any MediaServer] = [:]
    @ObservationIgnored private let cache: LibraryCache
    /// Entries resolved for in-progress items, kept so Home does not refetch
    /// them on every appearance.
    @ObservationIgnored private var resolvedEntries: [MediaID: MediaEntry] = [:]
    /// Owned rather than inherited from a view — see `load(progress:force:)`.
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var resumeTask: Task<Void, Never>?

    public init(cache: LibraryCache = LibraryCache()) {
        self.cache = cache
    }

    public func attach(servers: [MediaKind: any MediaServer]) {
        // By object: a server signed in to again has the shelves to fetch
        // that the old sign-in was refused. See `holdsTheSameServers`.
        let changed = !servers.holdsTheSameServers(as: serversByKind)
        serversByKind = servers
        connectedKinds = Set(servers.keys)
        // Servers connect at different speeds. Whichever arrived first would
        // otherwise be the only one on the shelves until a manual refresh.
        if changed { hasLoadedOnce = false }
    }

    public var isConnected: Bool { !connectedKinds.isEmpty }

    /// - Parameter progress: what the coordinator knows, newest first.
    /// - Note: the work runs in a task this store owns rather than the caller's.
    ///   Callers are SwiftUI `.task`s, which are cancelled whenever the view
    ///   that owns them changes — and what changes it is often this store's own
    ///   output. Inheriting that cancellation is what produced "Home shelf for
    ///   music failed: cancelled" and a screen that needed two pull-to-refreshes
    ///   before it was fully populated.
    public func load(progress: [MediaID: LocalProgress], force: Bool = false) async {
        // **No `isConnected` gate.** There is nothing to browse without a
        // server, but there is still something to *continue* — see
        // `offlineEntry`. `performLoad` skips the library shelves instead.
        if let loadTask {
            await loadTask.value
            guard force else { return }
        }
        let task = Task { [weak self] in await self?.performLoad(progress: progress, force: force) ?? () }
        loadTask = task
        await task.value
        loadTask = nil
    }

    private func performLoad(progress: [MediaID: LocalProgress], force: Bool) async {
        if hasLoadedOnce, !force {
            // Progress changes far more often than the library does, so the
            // resume shelf is rebuilt while the shelves below it are not.
            await rebuildContinueListening(from: progress)
            return
        }

        // Nothing to browse, but the resume shelf still has an answer, and
        // `hasLoadedOnce` stays false so connecting later does a full load.
        guard isConnected else {
            await rebuildContinueListening(from: progress)
            return
        }

        isLoading = !hasLoadedOnce
        await rebuildContinueListening(from: progress)
        if !hasLoadedOnce { await showCachedShelves() }
        await loadRecentlyAdded(force: force)
        await loadPlayed(force: force)
        isLoading = false
        hasLoadedOnce = true
    }

    /// Rebuilds only the resume shelf, leaving the library shelves alone.
    public func refreshContinueListening(progress: [MediaID: LocalProgress]) async {
        // Waits for a rebuild already running, then runs its own: the one in
        // flight was given the positions as they were before whatever just
        // changed, and joining it would show that older answer.
        if let resumeTask { await resumeTask.value }
        let task = Task { [weak self] in await self?.rebuildContinueListening(from: progress) ?? () }
        resumeTask = task
        await task.value
        resumeTask = nil
    }

    // MARK: - Continue listening

    /// How the Continue listening shelf combines with the resumable queue.
    ///
    /// Two decisions that used to sit in `HomeView` and belong here instead:
    /// both are answerable without a screen, and the first one is the kind that
    /// is invisible when it goes wrong — a duplicate card looks like a design
    /// choice rather than a fault.
    ///
    /// The shelf gained this when "Pick up where you left off" stopped being a
    /// band of its own above Continue listening and became that shelf's first
    /// card. Two headings and two card shapes for one question was one too many
    /// of each.
    public enum ContinueListening {

        /// Which saved queues Home offers back.
        ///
        /// **Deliberately says nothing about what the player is holding.** An
        /// earlier cut hid the card for the currently-loaded item, on the
        /// reasoning that the mini player already offers that one back. Launch
        /// is what makes that wrong: `AppServices.restoreLastPlayed` cues the
        /// newest snapshot at startup, so the album a listener had been playing
        /// was loaded, matched, and hidden — and then reappeared the moment they
        /// played a podcast, which is how it was reported. It was also
        /// inconsistent, and only for music: spoken word reaches this shelf
        /// through `LocalProgress` as well, and those rows never cared what was
        /// loaded, so a cued podcast stayed on the shelf while a cued album did
        /// not.
        ///
        /// Nothing about the transport is consulted now, which also means no
        /// card can appear or disappear as playback is paused and resumed.
        ///
        /// - Parameter isFinished: whether an item has been played to the end.
        ///   A shelf called Continue listening should not offer something there
        ///   is nothing left of — the same rule `rebuildContinueListening`
        ///   already applies to its own rows.
        public static func resumables(
            _ snapshots: [PlaybackSnapshot],
            isFinished: (MediaID) -> Bool
        ) -> [PlaybackSnapshot] {
            snapshots.filter { snapshot in
                guard let id = snapshot.current?.id else { return false }
                return !isFinished(id)
            }
        }

        /// The rows to draw beside a resumable card.
        ///
        /// A book or podcast stopped part-way is in **both** lists: the shelf
        /// because it has a stored position, and the snapshot because it was
        /// the last thing playing. Drawn as-is that is the same cover twice,
        /// side by side, looking identical and behaving differently — one
        /// restores the saved queue and its offset, the other starts that item
        /// alone. The resumable card is the one that keeps the queue, so the
        /// plain row is what gives way.
        public static func entries(
            _ entries: [MediaEntry],
            excluding snapshots: [PlaybackSnapshot]
        ) -> [MediaEntry] {
            let resumedIDs = Set(snapshots.compactMap { $0.current?.id })
            guard !resumedIDs.isEmpty else { return entries }
            return entries.filter { !resumedIDs.contains($0.id) }
        }

        /// The resumable card's third line, or `nil` to let it show time
        /// remaining like every other card on the shelf.
        ///
        /// **A stored position wins.** `PlaybackSnapshot.trackNumber` is set for
        /// any queue of more than one item, not just an album — so a podcast
        /// resumed out of a queue of episodes would have said "Track 3 of 8"
        /// in place of the "2h 50m left" the card can work out for itself and
        /// that its neighbours on the shelf all show. Music is the case with
        /// nothing to fall back on: `resumesPosition` is false for it, so there
        /// is no `LocalProgress` and no duration to subtract from, and the queue
        /// position is the only thing that can be said.
        ///
        /// The offset ("4:12 in") is deliberately dropped: it fitted the
        /// full-width card this replaced and does not fit a shelf card's single
        /// truncating line.
        public static func detail(
            for snapshot: PlaybackSnapshot,
            progress: LocalProgress?
        ) -> String? {
            // Matched to what the card itself will draw from a position, so the
            // two cannot both decline to say anything.
            if let progress, let duration = progress.duration, duration > progress.position {
                return nil
            }
            guard let number = snapshot.trackNumber else { return nil }
            return CoreStrings.text("Track \(number) of \(snapshot.trackCount)")
        }
    }

    /// How far in something must be before it counts as started.
    ///
    /// Was 30 seconds, which quietly disagreed with Audiobookshelf: its own
    /// Continue Listening shelf lists anything with a position at all, so an
    /// episode a listener had dipped into showed there and was missing here.
    /// Low enough to match, high enough that brushing play does not fill the
    /// shelf with things nobody started.
    /// Public because it is one rule with three readers — this shelf, the car's
    /// Resume tab, and `CarPlayContent.hasSomethingToResume`. It was internal,
    /// so CarPlay carried its own hardcoded 30 and the two disagreed about what
    /// "started" meant.
    public nonisolated static let startedThreshold: TimeInterval = 5

    /// What is part way through, newest first: what the shelf is made from.
    private static func partHeard(in progress: [MediaID: LocalProgress]) -> [LocalProgress] {
        // Only spoken word: see `rebuildContinueListening`.
        Array(
            progress.values
                .filter {
                    $0.id.kind.resumesPosition
                        && !$0.isFinished
                        && $0.position > startedThreshold
                }
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(12)
        )
    }

    /// The shelf from what is already known, with no server asked: what has
    /// been resolved this launch and what is on disk. In the order and by
    /// the rule `rebuildContinueListening` uses, and leaving its shelf alone.
    ///
    /// For a car's Resume coming back on screen (§3.109). The full rebuild
    /// comes after `ProgressCoordinator.refreshAll`, which with no signal and
    /// a position owed to the server holds for two minutes; this is what the
    /// phone itself has recorded since, at once.
    public func continueListeningKnown(progress: [MediaID: LocalProgress]) -> [MediaEntry] {
        Self.partHeard(in: progress).compactMap { resolvedEntries[$0.id] ?? offlineEntry($0.id) }
    }

    private func rebuildContinueListening(from progress: [MediaID: LocalProgress]) async {
        // Only spoken word: nobody wants to be nagged to finish a three-minute
        // song, and music has no server-side position anyway.
        let candidates = Self.partHeard(in: progress)

        var entries: [MediaEntry] = []
        var unresolved = 0
        var fromDisk = 0
        for item in candidates {
            if let known = resolvedEntries[item.id] {
                entries.append(known)
                continue
            }
            // **Downloaded beats the server, and beats it before the request
            // is made.** A disk read cannot fail, cannot hang, and carries the
            // cover that was downloaded with the audio — where
            // `server.entry(for:)` on a weak signal does not fail either, it
            // holds for up to two minutes (`waitsForConnectivity`) for a row
            // describing something already on the phone. Nothing the card
            // draws comes from the fields a manifest lacks: the ring and the
            // "2h 50m left" are read from `LocalProgress`, not the entry.
            if let offline = offlineEntry(item.id) {
                entries.append(offline)
                fromDisk += 1
                continue
            }
            guard let server = serversByKind[item.id.kind] else {
                unresolved += 1
                continue
            }
            guard let entry = try? await server.entry(for: item.id) else {
                // Not cached, so the next rebuild tries again — a server busy at
                // launch should not cost a row for the rest of the session.
                unresolved += 1
                ServerLog.library.error(
                    "Continue listening: could not resolve a \(item.id.kind.rawValue, privacy: .public) item"
                )
                continue
            }
            resolvedEntries[item.id] = entry
            entries.append(entry)
        }

        ServerLog.library.info(
            "Continue listening: \(progress.count, privacy: .public) known, \(candidates.count, privacy: .public) in progress, \(entries.count, privacy: .public) shown (\(fromDisk, privacy: .public) from disk), \(unresolved, privacy: .public) unresolved"
        )
        continueListening = entries
    }

    // MARK: - Recently added

    /// What each shelf held last time, however old, while it is asked for
    /// again: a server that is slow or away held an empty Home for up to two
    /// minutes a shelf.
    private func showCachedShelves() async {
        var added: [Shelf] = []
        for kind in MediaKind.allCases {
            guard let server = serversByKind[kind],
                  let cached = await cache.page(forKey: Self.addedKey(kind, server.id)), !cached.entries.isEmpty
            else { continue }
            added.append(Shelf(kind: kind, entries: cached.entries))
        }
        if recentlyAdded.isEmpty { recentlyAdded = added }
        if let server = serversByKind[.music], played.isEmpty {
            var shelves: [Shelf] = []
            for sort in [LibrarySort.recentlyPlayed, .mostPlayed] {
                if let cached = await cache.page(forKey: Self.playedKey(sort, server.id)), !cached.entries.isEmpty {
                    shelves.append(Shelf(kind: .music, entries: cached.entries, sort: sort))
                }
            }
            played = shelves
        }
        if !recentlyAdded.isEmpty || !played.isEmpty { isLoading = false }
    }

    private static func addedKey(_ kind: MediaKind, _ server: UUID) -> String {
        LibraryCache.key(serverID: server, target: .recentlyAdded(kind: kind)) + "-home"
    }

    private static func playedKey(_ sort: LibrarySort, _ server: UUID) -> String {
        LibraryCache.key(serverID: server, target: .recentlyAdded(kind: .music)) + "-home-\(sort.rawValue)"
    }

    /// A shelf whose refresh failed, as it was: on screen, or from the cache.
    /// It used to be dropped, so a pull to refresh with no signal emptied
    /// Home (§3.100).
    private func kept(_ shelf: Shelf?, key: String, kind: MediaKind, sort: LibrarySort = .recentlyAdded) async -> Shelf? {
        if let shelf { return shelf }
        guard let cached = await cache.page(forKey: key), !cached.entries.isEmpty else { return nil }
        return Shelf(kind: kind, entries: cached.entries, sort: sort)
    }

    private func loadRecentlyAdded(force: Bool) async {
        var shelves: [Shelf] = []

        // Ordered so the shelf order is stable rather than dictionary order.
        for kind in MediaKind.allCases {
            guard let server = serversByKind[kind] else { continue }

            let target = BrowseRequest.Target.recentlyAdded(kind: kind)
            let key = Self.addedKey(kind, server.id)
            let onScreen = recentlyAdded.first { $0.kind == kind }

            if !force,
               let cached = await cache.page(forKey: key),
               !cached.entries.isEmpty,
               !cached.isStale(after: LibraryCache.staleness(for: target)) {
                shelves.append(Shelf(kind: kind, entries: cached.entries))
                continue
            }

            do {
                let page = try await server.browse(
                    BrowseRequest(target: target, offset: 0, limit: 12)
                )
                guard !page.entries.isEmpty else { continue }

                // A podcast shelf of shows is a shelf of things you cannot play.
                // Expand it into the newest episodes across those shows so a tap
                // starts listening, which is what "New episodes" should mean.
                let entries = kind == .podcast
                    ? await newestEpisodes(inShows: page.entries, on: server)
                    : page.entries

                // Shows, and none of them would say what is in it.
                guard !entries.isEmpty else {
                    if let shelf = await kept(onScreen, key: key, kind: kind) { shelves.append(shelf) }
                    continue
                }
                await cache.store(
                    BrowsePage(entries: entries, offset: 0, totalCount: entries.count, hasMore: false),
                    forKey: key
                )
                shelves.append(Shelf(kind: kind, entries: entries))
            } catch {
                // One server failing must not empty the whole screen.
                ServerLog.library.debug(
                    "Home shelf for \(kind.rawValue, privacy: .public) failed: \(LogSafe.describe(error), privacy: .public)"
                )
                if let shelf = await kept(onScreen, key: key, kind: kind) { shelves.append(shelf) }
            }
        }

        recentlyAdded = shelves
    }

    // MARK: - Recently played and Most played

    private func loadPlayed(force: Bool) async {
        guard let server = serversByKind[.music] else {
            played = []
            return
        }
        var shelves: [Shelf] = []
        for sort in [LibrarySort.recentlyPlayed, .mostPlayed] {
            let target = BrowseRequest.Target.recentlyAdded(kind: .music)
            let key = Self.playedKey(sort, server.id)
            let onScreen = played.first { $0.sort == sort }
            if !force,
               let cached = await cache.page(forKey: key),
               !cached.entries.isEmpty,
               !cached.isStale(after: LibraryCache.derivedStaleness) {
                shelves.append(Shelf(kind: .music, entries: cached.entries, sort: sort))
                continue
            }
            do {
                let page = try await server.browse(BrowseRequest(target: target, offset: 0, limit: 12, sort: sort))
                guard !page.entries.isEmpty else { continue }
                await cache.store(
                    BrowsePage(entries: page.entries, offset: 0, totalCount: page.entries.count, hasMore: false),
                    forKey: key
                )
                shelves.append(Shelf(kind: .music, entries: page.entries, sort: sort))
            } catch {
                ServerLog.library.debug(
                    "Home shelf \(sort.rawValue, privacy: .public) failed: \(LogSafe.describe(error), privacy: .public)"
                )
                if let shelf = await kept(onScreen, key: key, kind: .music, sort: sort) { shelves.append(shelf) }
            }
        }
        played = shelves
    }

    /// Merges every show's episodes into one newest-first list.
    ///
    /// Costs a request per show, so the number of shows consulted is capped —
    /// a shelf only ever displays a dozen entries, and someone with fifty
    /// podcasts should not pay fifty round trips to fill it.
    private func newestEpisodes(
        inShows shows: [MediaEntry],
        on server: any MediaServer,
        showLimit: Int = 8,
        episodeLimit: Int = 12
    ) async -> [MediaEntry] {
        var episodes: [MediaEntry] = []

        for show in shows.prefix(showLimit) {
            guard let page = try? await server.browse(
                BrowseRequest(target: .podcast(id: show.id.remoteID), offset: 0, limit: 5)
            ) else { continue }
            episodes += page.entries
        }

        return episodes
            .sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
            .prefix(episodeLimit)
            .map { $0 }
    }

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

    public func playbackItem(for entry: MediaEntry) async throws -> PlaybackItem {
        guard let server = serversByKind[entry.id.kind] else { throw ServerError.notAuthenticated }
        return try await server.playbackItem(for: entry)
    }

    /// What a Download tap queues. See `MediaServer.downloadItem(for:)`.
    public func downloadItem(for entry: MediaEntry) async throws -> PlaybackItem {
        guard let server = serversByKind[entry.id.kind] else { throw ServerError.notAuthenticated }
        return try await server.downloadItem(for: entry)
    }

    /// What is inside a container, for Home's long-press menu.
    ///
    /// Home shows albums and podcast shows on its shelves, and "Download" on one
    /// of those means "download its tracks" — which needs the children. The
    /// Library had this and Home did not, which is why Home's cards could only
    /// have offered a menu for the entries that are playable in their own right.
    ///
    /// Deliberately thinner than `MusicLibraryStore.children(of:)` in the one
    /// way that is safe: no cache, because this answers one long-press rather
    /// than backing a browse. It does **not** skip paging — see below.
    public func children(of entry: MediaEntry) async throws -> [MediaEntry] {
        guard let server = serversByKind[entry.id.kind] else { throw ServerError.notAuthenticated }

        let target: BrowseRequest.Target = switch entry.role {
        case .album: .album(id: entry.id.remoteID)
        case .podcast: .podcast(id: entry.id.remoteID)
        case .playlist: .playlist(id: entry.id.remoteID)
        default:
            throw ServerError.notSupported(capability: "\(entry.role.rawValue) has no children to list")
        }

        // **Paged, not `limit: 500` with `hasMore` discarded.** That was this
        // method's own shape, and it is the fault `MediaServer.fullBrowse` was
        // written for: a show with more episodes than the limit downloaded a
        // prefix and reported success. The fix went into `MusicLibraryStore`
        // only; this copy and `SearchStore`'s kept the unfixed version, and both
        // are reachable from a long-press "Download" on a podcast show.
        return try await server.fullBrowse(target: target).entries
    }
}

/// Home's time-of-day greeting: which one it is, and when it next changes.
///
/// In Core because both apps show it and the boundaries are a rule, not a
/// look; each app says it in its own words (`HomeView.greetingText`, and the
/// Android Home's string resources).
public enum HomeGreeting: Sendable, Equatable {
    case morning
    case afternoon
    case evening

    public init(now: Date = .now, calendar: Calendar = .current) {
        switch calendar.component(.hour, from: now) {
        case 0..<12: self = .morning
        case 12..<18: self = .afternoon
        default: self = .evening
        }
    }

    /// How long until the greeting would change: noon, 18:00, or midnight.
    ///
    /// Floored at a minute so a clock change cannot spin this into a tight
    /// loop, and it answers in seconds rather than handing back a `Date`,
    /// because the only callers are a sleep.
    public static func secondsUntilNext(now: Date = .now, calendar: Calendar = .current) -> Double {
        let nextHour = switch HomeGreeting(now: now, calendar: calendar) {
        case .morning: 12
        case .afternoon: 18
        case .evening: 24
        }
        let startOfDay = calendar.startOfDay(for: now)
        guard let boundary = calendar.date(byAdding: .hour, value: nextHour, to: startOfDay) else {
            return 3600
        }
        return max(60, boundary.timeIntervalSince(now))
    }
}
