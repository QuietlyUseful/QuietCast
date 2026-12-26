import Foundation
import Observation

/// What a car's screens list, and what a choice on them plays, for both cars.
///
/// CarPlay draws it as templates (`CarPlayCoordinator`); Android Auto serves
/// it as a browse tree (`PlaybackService`, through the bridge's `CarModel`).
/// It was `CarPlayCoordinator`'s own bookkeeping: what Resume lists and how it
/// falls back to the device with no signal, what a category asks the server
/// for, how downloads are grouped, what an album opens on, and what a row,
/// "Play all" and "Shuffle" start. None of that is about drawing, and the
/// two cars must not come to disagree about it. `CarPlayContent` decides the
/// rules (rows, caps, words); this holds the state the rules are applied to.
///
/// **Nothing here waits on the network to answer what is on the device.**
/// Resume has a listing from disk before any request (`resumeFromDevice`),
/// and every Downloaded category and downloaded collection is read off the
/// manifests.
@MainActor
public final class CarLibrary {

    /// A screen the car can open, with an id the car can hand back.
    public enum Node: Hashable, Sendable {
        /// A tab: Resume lists items; a browse tab lists its categories.
        case tab(CarPlayTab)
        /// One of a browse tab's categories: Downloaded, Albums, Authors…
        case category(CarPlayTab, CarPlayCategory)
        /// An album, playlist, artist, author, series or show, from its server.
        case container(MediaID, in: CarPlayTab)
        /// A downloaded album, playlist or show, keyed by its first member.
        case collection(MediaID, in: CarPlayTab)

        /// The id a car hands back for this screen.
        public var id: String {
            switch self {
            case let .tab(tab): "tab:\(tab.rawValue)"
            case let .category(tab, category): "category:\(tab.rawValue):\(category.id)"
            case let .container(id, tab): "container:\(tab.rawValue):\(id)"
            case let .collection(id, tab): "collection:\(tab.rawValue):\(id)"
            }
        }

        /// Nil for anything this did not write: a car's ids outlive a build.
        public init?(id: String) {
            let parts = id.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2, let tab = CarPlayTab(rawValue: parts[1]) else { return nil }
            switch (parts[0], parts.count) {
            case ("tab", 2):
                self = .tab(tab)
            case ("category", 3):
                if parts[2] == CarPlayCategory.downloaded.id {
                    self = .category(tab, .downloaded)
                } else if let filter = LibraryFilter(rawValue: parts[2]) {
                    self = .category(tab, .filter(filter))
                } else {
                    return nil
                }
            case ("container", 3):
                guard let media = MediaID(parts[2]) else { return nil }
                self = .container(media, in: tab)
            case ("collection", 3):
                guard let media = MediaID(parts[2]) else { return nil }
                self = .collection(media, in: tab)
            default:
                return nil
            }
        }

        /// The tab this screen was reached from, whose words it uses.
        public var tab: CarPlayTab {
            switch self {
            case let .tab(tab), let .category(tab, _), let .container(_, tab), let .collection(_, tab): tab
            }
        }
    }

    /// What one screen lists.
    public struct Listing: Equatable, Sendable {
        public var rows: [CarPlayRow]
        /// "Play all" and "Shuffle", above the rows (`CarPlayContent.actions`).
        public var actions: [CarPlayListAction]
        /// What the actions play: the whole collection, never only the rows
        /// drawn from it, which are capped for reading.
        public var actionEntries: [MediaEntry]
        /// False when the server did not answer: the screen says so, rather
        /// than reporting an empty library (`CarPlayContent.placeholderMessage`).
        public var isReachable: Bool
        /// The collection these rows belong to, for the top of its screen
        /// (`CarPlayContent.header`). Set after construction; nil for a
        /// category, a shelf of folders, and anything listed from the device.
        public var header: CarPlayHeader?

        public init(rows: [CarPlayRow] = [], actions: [CarPlayListAction] = [], actionEntries: [MediaEntry] = [], isReachable: Bool = true) {
            self.rows = rows
            self.actions = actions
            self.actionEntries = actionEntries
            self.isReachable = isReachable
        }

        /// What a screen with no rows says.
        public func emptyMessage(for tab: CarPlayTab) -> String {
            CarPlayContent.placeholderMessage(for: tab, isLoading: false, isReachable: isReachable)
        }
    }

    private let services: AppServices
    /// The same store Home uses, so "Resume" in the car and "Continue
    /// listening" on the phone are the same list built by the same rules.
    private let home = HomeStore()
    /// Entries behind the rows, so choosing one plays it without asking the
    /// server what it was again.
    private var entriesByID: [MediaID: MediaEntry] = [:]
    /// The downloaded collection behind a row, keyed by every id that should
    /// lead to it: a collection row opens it, and a track inside it starts the
    /// whole collection from that track rather than one track then silence.
    private var offlineCollections: [MediaID: [MediaEntry]] = [:]
    /// The list a row was chosen from, and the collection it belongs to, so
    /// a track chosen on an album's screen plays the album from there, as a
    /// tap on the phone does (`AppServices.play(_:in:children:)`). It played
    /// that track alone, then stopped: one track then silence, in a car.
    private var listsByRow: [MediaID: (entries: [MediaEntry], parent: MediaEntry?)] = [:]
    /// The play being started, so a second tap is ignored rather than racing
    /// the first: two overlapping `play(entries:)` calls can leave the queue
    /// describing one thing and the loaded item another.
    private var starting = false

    public init(services: AppServices) {
        self.services = services
    }

    // MARK: - The root

    /// Whether the browse tabs are on offer: `ProFeature.carPlayLibrary`.
    public var browsingUnlocked: Bool {
        services.pro.isUnlocked(.carPlayLibrary)
    }

    /// Which tabs the car offers, from local state only: configured servers,
    /// saved queues and recorded positions, so the tab bar cannot change
    /// shape under a driver once the servers reply.
    ///
    /// - Parameter limit: how many tabs this car draws; it drops the rest
    ///   silently, so which to lose is decided here.
    public func tabs(limit: Int) -> [CarPlayTab] {
        CarPlayContent.availableTabs(
            connectedKinds: services.servers.configuredKinds,
            hasResumable: CarPlayContent.hasSomethingToResume(
                snapshots: services.lastPlayed.resumables,
                progress: services.progress.knownProgress
            ),
            browsingUnlocked: browsingUnlocked,
            limit: limit
        )
    }

    /// What the car says with no tabs at all.
    public var emptyRootMessage: String {
        CarPlayContent.emptyRootMessage(
            hasServer: !services.servers.configuredKinds.isEmpty,
            browsingUnlocked: browsingUnlocked
        )
    }

    /// The one line under Resume: that the server cannot be reached, while
    /// that is so (`watchServers`), or else why the tabs beside it are
    /// missing, for a listener with a server and without QuietCast Pro.
    ///
    /// One line, because it is a row to the car and Resume's cards take at
    /// most one row under them (`CarPlayContent.resumeLayout`). The server
    /// comes first: it is about this drive, and the other is true tomorrow.
    public var resumeFootnote: String? {
        if saysServerUnreachable { return AppServices.couldNotReachServer }
        guard !browsingUnlocked, !services.servers.configuredKinds.isEmpty else { return nil }
        return CarPlayContent.libraryLockedMessage
    }

    // MARK: - A server that is not answering

    /// Whether Resume says "Can't reach your server" (§3.109).
    ///
    /// **A car that connected with no signal said nothing** (the developer's
    /// iPhone in aeroplane mode, 2026-12-26). Resume listed what was on the
    /// phone, which is right, and nothing said why the book streamed
    /// yesterday was not there or why a tab's list was empty: a connection
    /// does not fail with no signal, it waits (`waitsForConnectivity`), for
    /// up to two minutes an attempt, and is tried again after that.
    ///
    /// So it is said once a saved server has gone `serverPatience` without
    /// answering, and taken away the moment every one of them answers.
    /// **Not said of a server that stops answering after it connected**:
    /// nothing asks a connected server whether it is still there, so that
    /// is said where it is found, by the list that could not be fetched
    /// (`Listing.isReachable`) and by the play that could not start.
    public private(set) var saysServerUnreachable = false

    /// Called when `saysServerUnreachable` changes, for whoever draws
    /// Resume.
    public var onServerLineChanged: (() -> Void)?

    /// How long a saved server may go without answering before the car is
    /// told: what a play waits for servers (`AppServices.serverPatience`),
    /// and long enough that an ordinary connection never shows the line.
    /// Replaced by tests.
    var serverPatience: Duration = .seconds(5)

    private var isWatchingServers = false
    private var serverPatienceTimer: Task<Void, Never>?

    /// Starts keeping `saysServerUnreachable` true to the servers. A car
    /// calls it as it connects and `stopWatchingServers` as it leaves.
    public func watchServers() {
        guard !isWatchingServers else { return }
        isWatchingServers = true
        serversMayHaveChanged()
    }

    public func stopWatchingServers() {
        isWatchingServers = false
        serverPatienceTimer?.cancel()
        serverPatienceTimer = nil
        saysServerUnreachable = false
    }

    private func serversMayHaveChanged() {
        guard isWatchingServers else { return }
        let notAnswering = withObservationTracking {
            services.servers.hasServerNotAnswering
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.serversMayHaveChanged() }
        }
        guard notAnswering else {
            serverPatienceTimer?.cancel()
            serverPatienceTimer = nil
            setServerLine(false)
            return
        }
        // Already said, or already waiting to say it. A retry moves a
        // server from failed to connecting and back: neither is an answer,
        // and neither starts the wait again.
        guard !saysServerUnreachable, serverPatienceTimer == nil else { return }
        serverPatienceTimer = Task { [weak self, serverPatience] in
            try? await Task.sleep(for: serverPatience)
            guard !Task.isCancelled, let self else { return }
            self.serverPatienceTimer = nil
            guard self.isWatchingServers, self.services.servers.hasServerNotAnswering else { return }
            self.setServerLine(true)
        }
    }

    private func setServerLine(_ shown: Bool) {
        guard saysServerUnreachable != shown else { return }
        saysServerUnreachable = shown
        onServerLineChanged?()
    }

    // MARK: - Listings

    /// What Resume can list from the device alone: what Home has resolved,
    /// or else what is part way through and downloaded, described from its
    /// manifest. This is what keeps Resume working with no signal.
    public func resumeFromDevice() -> Listing {
        let resolved = home.continueListening
        let entries = resolved.isEmpty ? Array(resumableDownloads) : resolved
        remember(entries)
        return Listing(rows: rows(for: entries))
    }

    /// Resume as the phone knows it this moment, with no server asked: for a
    /// list that is coming back on screen part way through a drive.
    ///
    /// `resumeFromDevice` answers with the shelf as it was last rebuilt, so
    /// an episode heard to the end since is still on it and a book begun
    /// since is not (the car's Resume read once as it connected,
    /// 2026-12-26, §3.109). This one is made from the positions as they are
    /// now. Something begun this drive that no server has described yet is
    /// missing until `refreshResume` answers.
    public func resumeAsKnown() -> Listing {
        let known = home.continueListeningKnown(progress: services.progress.knownProgress)
        let entries = known.isEmpty ? Array(resumableDownloads) : known
        remember(entries)
        return Listing(rows: rows(for: entries))
    }

    /// Resume again, once the servers can say what each saved position is.
    ///
    /// **After the servers have connected** (`bootstrap`, which later calls
    /// join). A car can start the app and ask for Resume in the same second;
    /// refreshed before the servers were there, it found nothing, and on
    /// Android Automotive Resume stayed empty (18 Oct 2026). The device's
    /// listing has already been answered, so this waiting costs the car
    /// nothing.
    public func refreshResume() async -> Listing {
        await services.bootstrap()
        home.attach(servers: services.servers.serversByKind)
        await services.progress.refreshAll()
        await home.refreshContinueListening(progress: services.progress.knownProgress)
        return resumeFromDevice()
    }

    /// The categories a browse tab opens on, Downloaded first.
    public func categories(for tab: CarPlayTab) -> [CarPlayCategory] {
        CarPlayContent.categories(for: tab)
    }

    /// What `node` lists. A browse tab lists categories rather than rows:
    /// ask `categories(for:)`.
    public func listing(for node: Node) async -> Listing {
        switch node {
        case .tab(.resume):
            return resumeFromDevice()
        case .tab:
            return Listing()
        case let .category(tab, .downloaded):
            return downloaded(for: tab)
        case let .category(_, .filter(filter)):
            return await browse(filter)
        case let .container(id, _):
            return await open(id)
        case let .collection(id, _):
            return collection(id)
        }
    }

    /// What choosing a row that does not play opens: a downloaded collection
    /// from the device, or a container from its server. Nil for a row with
    /// nothing known behind it, which is this library's own bookkeeping gone
    /// wrong rather than a server that went away, so nothing is pushed.
    public func node(opening row: CarPlayRow, in tab: CarPlayTab) -> Node? {
        guard !row.isPlayable else { return nil }
        if offlineCollections[row.id] != nil { return .collection(row.id, in: tab) }
        guard let entry = entriesByID[row.id], Self.target(for: entry) != nil else { return nil }
        return .container(row.id, in: tab)
    }

    /// Everything on this device for one tab's kind, grouped, so a
    /// downloaded playlist is one row that opens rather than forty rows that
    /// each play one track. No network, and no `await`: this is the screen
    /// someone opens because the signal has gone.
    public func downloaded(for tab: CarPlayTab) -> Listing {
        let groups = CarPlayContent.downloaded(
            from: services.downloads.manifests,
            kind: tab.requiredKind,
            progress: { [services] in services.progress.progress(for: $0) }
        )
        for group in groups {
            let members = group.manifests.map(\.asMediaEntry)
            remember(members)
            guard group.isCollection else { continue }
            offlineCollections[group.id] = members
        }
        return Listing(rows: groups.map(\.row))
    }

    /// A downloaded collection's members, from the device.
    private func collection(_ id: MediaID) -> Listing {
        guard let entries = offlineCollections[id] else { return Listing() }
        // Every member leads back to the whole.
        for entry in entries { offlineCollections[entry.id] = entries }
        return Listing(rows: rows(for: entries), actions: CarPlayContent.actions(for: entries), actionEntries: entries)
    }

    /// One of a browse tab's categories, through `LibraryFilter.target`, the
    /// mapping the phone's Library uses, so the two cannot disagree about
    /// what "Albums" means.
    private func browse(_ filter: LibraryFilter) async -> Listing {
        guard let server = services.servers.server(providing: filter.kind) else { return Listing(isReachable: false) }
        do {
            let page = try await server.browse(
                BrowseRequest(target: filter.target, offset: 0, limit: CarPlayContent.maximumRows)
            )
            // Unplayed hides what has been listened to, exactly as on the phone.
            let entries = filter.hidesFinished
                ? page.entries.filter { services.progress.progress(for: $0.id)?.isFinished != true }
                : page.entries
            remember(entries)
            for entry in entries { listsByRow[entry.id] = (entries, nil) }
            return Listing(rows: rows(for: entries))
        } catch {
            return Listing(isReachable: false)
        }
    }

    /// An album's tracks, a show's episodes, an author's books, from the
    /// server. **`maximumPlayableEntries`, not `maximumRows`**: the rows are
    /// capped on the way to the screen, and asking for only twenty-four was
    /// what made "Play all" quietly play a prefix.
    private func open(_ id: MediaID) async -> Listing {
        guard let entry = entriesByID[id], let target = Self.target(for: entry) else { return Listing() }
        guard let server = services.servers.server(providing: id.kind) else { return Listing(isReachable: false) }
        do {
            let page = try await server.browse(
                BrowseRequest(target: target, offset: 0, limit: CarPlayContent.maximumPlayableEntries)
            )
            remember(page.entries)
            for child in page.entries { listsByRow[child.id] = (page.entries, entry) }
            var listing = Listing(rows: rows(for: page.entries), actions: CarPlayContent.actions(for: page.entries), actionEntries: page.entries)
            listing.header = CarPlayContent.header(for: entry, children: page.entries)
            return listing
        } catch {
            return Listing(isReachable: false)
        }
    }

    /// A few covers for a browse tab's first screen (1.3 F7), or nil when
    /// there is nothing to show: no server, no answer, or an empty library.
    /// The tab is complete without it, so a failure here says nothing.
    ///
    /// A row chosen from it behaves as it does in its category: an album
    /// opens, a book or an episode plays.
    public func shelf(for tab: CarPlayTab) async -> CarPlayShelf? {
        guard let (filter, title) = CarPlayContent.shelfFilter(for: tab),
              let server = services.servers.server(providing: filter.kind),
              let page = try? await server.browse(
                BrowseRequest(target: filter.target, offset: 0, limit: CarPlayContent.maximumShelfItems)
              ) else { return nil }
        let entries = Array(page.entries.prefix(CarPlayContent.maximumShelfItems))
        guard !entries.isEmpty else { return nil }
        remember(entries)
        for entry in entries where listsByRow[entry.id] == nil { listsByRow[entry.id] = (entries, nil) }
        return CarPlayShelf(title: title, rows: rows(for: entries))
    }

    static func target(for entry: MediaEntry) -> BrowseRequest.Target? {
        switch entry.role {
        case .album: .album(id: entry.id.remoteID)
        case .podcast: .podcast(id: entry.id.remoteID)
        case .artist: .artist(id: entry.id.remoteID)
        case .author: .author(id: entry.id.remoteID)
        case .series: .seriesBooks(id: entry.id.remoteID)
        case .playlist: .playlist(id: entry.id.remoteID)
        case .genre: .genre(name: entry.id.remoteID)
        case .book, .track, .episode: nil
        }
    }

    /// What a car's search lists for `query`: the same ranked matches across
    /// the servers and the downloads that Siri and Google's "play X" choose
    /// from (`MediaLookup.find`), at most a screen's worth.
    public func search(_ query: String) async -> Listing {
        let found = await MediaLookup.find(
            query,
            servers: services.servers.serversByKind,
            downloads: services.downloads.manifests
        )
        remember(found)
        return Listing(rows: rows(for: found))
    }

    // MARK: - Playing

    /// Plays a row that plays.
    ///
    /// A track chosen inside a collection, downloaded or not, or from a
    /// category, starts that list from there, as on the phone. Resume and a
    /// search's results play the one item. Downloaded audio resolves from
    /// disk first, so this works with no server.
    ///
    /// - Returns: whether something started, so the car can show Now Playing;
    ///   false for a second tap while one is still being handled.
    @discardableResult
    public func play(_ id: MediaID) async -> Bool {
        guard !starting else { return false }
        starting = true
        defer { starting = false }

        if let entries = offlineCollections[id], let index = entries.firstIndex(where: { $0.id == id }) {
            services.prepareForOfflinePlayback()
            await services.player.play(entries: entries, startingAt: index)
            return true
        }
        // Chosen from an album, a show or a category: the list from there.
        if let list = listsByRow[id], let entry = list.entries.first(where: { $0.id == id }), entry.isPlayable {
            if let parent = list.parent {
                await services.play(entry, in: parent, children: list.entries)
            } else {
                await services.play(entry, within: list.entries)
            }
            return true
        }
        // `canPlayOffline`, not `isDownloaded`: a book missing a part or two
        // still has audio on disk, and the car is the one place a round trip to
        // a server that is not there costs the most (§3.90).
        if services.downloads.canPlayOffline(id) {
            services.prepareForOfflinePlayback()
        } else {
            services.prepareForPlayback()
        }
        guard let entry = entriesByID[id] ?? services.downloads.manifest(for: id)?.asMediaEntry else { return false }
        await services.player.play(entry: entry)
        return true
    }

    /// "Play all" or "Shuffle" over a whole collection.
    ///
    /// Shuffle picks the starting track too: starting at the first every
    /// time is obvious on a playlist you know. A list built from the device
    /// resolves from the device.
    @discardableResult
    public func playAll(_ entries: [MediaEntry], shuffled: Bool) async -> Bool {
        let playable = CarPlayContent.playableEntries(from: entries)
        guard !playable.isEmpty, !starting else { return false }
        starting = true
        defer { starting = false }

        if playable.contains(where: { offlineCollections[$0.id] != nil }) {
            services.prepareForOfflinePlayback()
        } else {
            services.prepareForPlayback()
        }
        let start = shuffled ? Int.random(in: playable.indices) : 0
        await services.player.play(entries: playable, startingAt: start)
        if shuffled { services.player.setShuffled(true) }
        return true
    }

    // MARK: - Parts

    private func remember(_ entries: [MediaEntry]) {
        for entry in entries { entriesByID[entry.id] = entry }
    }

    private func rows(for entries: [MediaEntry]) -> [CarPlayRow] {
        CarPlayContent.rows(
            for: entries,
            progress: { [services] in services.progress.progress(for: $0) },
            isDownloaded: { [services] in services.downloads.isDownloaded($0) }
        )
    }

    /// Part way through and downloaded, newest first, described from each
    /// manifest: the same threshold Home uses (`HomeStore.startedThreshold`).
    private var resumableDownloads: [MediaEntry] {
        services.progress.knownProgress.values
            .filter { $0.id.kind.resumesPosition && !$0.isFinished && $0.position > HomeStore.startedThreshold }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(CarPlayContent.maximumRows)
            .compactMap { position in
                guard let manifest = services.downloads.manifest(for: position.id) else { return nil }
                // Through `offlineRole` and the manifest's artwork, not by
                // hand: the hand-written version guessed the role and dropped
                // the cover.
                return MediaEntry(
                    id: position.id,
                    role: position.id.kind.offlineRole,
                    title: manifest.title,
                    subtitle: manifest.subtitle,
                    artwork: manifest.artwork,
                    duration: manifest.offlineDuration
                )
            }
    }
}
