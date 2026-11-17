import Foundation

/// What the top of a collection's page says and offers, moved from iOS's
/// `CollectionDetailView` so Android's page says the same: whose it is, the
/// facts under the title, and the state of the page's Download button.
public struct CollectionHeader: Sendable {
    public let parent: MediaEntry
    public let children: [MediaEntry]
    /// Whether the server has more pages than have been fetched.
    public var hasMore: Bool
    /// What the server says the collection holds, when it says.
    public var totalCount: Int?

    public init(parent: MediaEntry, children: [MediaEntry], hasMore: Bool = false, totalCount: Int? = nil) {
        self.parent = parent
        self.children = children
        self.hasMore = hasMore
        self.totalCount = totalCount
    }

    public var playable: [MediaEntry] { children.filter(\.isPlayable) }

    /// One answer for the whole record: the **worst** tier among its tracks
    /// (`AudioQuality.collectionTier`), so "Lossless" means all of it is.
    /// Withheld while paging: a half-loaded album describing itself from the
    /// tracks so far would change its own badge as someone scrolled, which
    /// reads as the first answer having been wrong.
    public var qualityTier: AudioQuality.Tier? {
        guard !hasMore, !playable.isEmpty else { return nil }
        return AudioQuality.collectionTier(of: playable.map(\.quality))
    }

    /// Whose it is, in the accent colour: an album's artist, a book's author.
    ///
    /// Nothing for an artist, an author, a series or a playlist. Their
    /// subtitle is a count ("6 books", "2 tracks"), and the line beneath
    /// already gives the count with the running time beside it, so a series
    /// page read "6 books" and then "6 books · 3h 20m" directly under it.
    public var makerLine: String? {
        switch parent.role {
        case .artist, .author, .series, .playlist, .genre: nil
        case .album, .book, .podcast, .track, .episode: parent.subtitle
        }
    }

    /// The facts under the title. While the page is still loading, or for an
    /// artist (whose albums are opened, not counted as playable), the entry's
    /// own count stands in, so the line does not appear from nothing.
    public func factsLine(downloadedCount: Int) -> String {
        let facts = facts(downloadedCount: downloadedCount)
        guard facts.isEmpty, makerLine == nil else { return facts }
        return parent.subtitle ?? ""
    }

    /// Track count, running time, and offline state: the three facts worth
    /// knowing before pressing anything.
    public func facts(downloadedCount: Int) -> String {
        var parts: [String] = []
        let count = playable.count
        // What the server says it holds, not what has been paged in so far:
        // otherwise the count climbs as you scroll, which reads as the number
        // having been wrong rather than partial.
        let stated = hasMore ? (totalCount ?? count) : count
        if stated > 0 {
            parts.append(Self.countText(stated, under: parent))
        }
        // Running time stays a sum of what is actually known. Extrapolating it
        // from a page would be inventing a number.
        let total = playable.compactMap(\.duration).reduce(0, +)
        if total > 0, !hasMore {
            parts.append(total.formattedDuration)
        }
        if downloadedCount > 0 {
            parts.append(
                downloadedCount == count
                    ? CoreStrings.text("Downloaded")
                    : CoreStrings.text("\(downloadedCount) offline")
            )
        }
        return parts.joined(separator: " · ")
    }

    /// A real plural per noun, never a noun and an `s` put together by hand,
    /// which is an English rule: the header of every album, show and series
    /// read "11 tracks", "23 episodes" and "6 books" in all eight other
    /// languages (seen on screen in German, 2026-10-02).
    public static func countText(_ count: Int, under parent: MediaEntry) -> String {
        switch parent.role {
        case .author, .series:
            CoreStrings.text("\(count) books")
        case .genre:
            CoreStrings.text("\(count) albums")
        default:
            parent.id.kind == .podcast
                ? CoreStrings.text("\(count) episodes")
                : CoreStrings.text("\(count) tracks")
        }
    }

    /// A book's line: length, chapters, how much is left, and whether it is on
    /// the device.
    ///
    /// How far through you are goes first. It is the question a book you
    /// already know answers ("have I got an hour left or six") and the only
    /// reason a twenty-hour item needs a screen of its own before it starts.
    public static func bookFacts(
        _ book: MediaEntry,
        chapterCount: Int,
        progress: LocalProgress?,
        isDownloaded: Bool
    ) -> String {
        var parts: [String] = []
        // `ListeningState` decides "started", the one rule Home and CarPlay
        // use; this was a hand-written `> 30` (forensic audit V7).
        switch ListeningState(progress: progress, duration: book.duration) {
        case let .inProgress(_, remaining):
            if let remaining { parts.append(remaining.formattedRemaining) }
        case .notStarted, .finished:
            if let duration = book.duration, duration > 0 {
                parts.append(duration.formattedDuration)
            }
        }
        if chapterCount > 0 {
            parts.append(CoreStrings.text("\(chapterCount) chapters"))
        }
        if progress?.isFinished == true {
            parts.append(CoreStrings.text("Finished"))
        }
        if isDownloaded {
            parts.append(CoreStrings.text("Downloaded"))
        }
        return parts.joined(separator: " · ")
    }
}

/// What a collection page's "More" menu offers: everything the header has
/// room to *mean* but not to show. A collection once offered Play, Shuffle and
/// Download and nothing else: no way to queue an album behind what is
/// playing, and no way back to the artist from one of their records.
public enum CollectionAction: String, CaseIterable, Sendable {
    case playNext
    case addToQueue
    case goToArtist
    case removeDownloads
    case addSongs
    case renamePlaylist
    case deletePlaylist
    /// A podcast, taken off the server for everyone (1.3 F10).
    case removePodcast

    public var title: String {
        switch self {
        case .playNext: CoreStrings.text("Play next")
        case .addToQueue: CoreStrings.text("Add to queue")
        case .goToArtist: CoreStrings.text("Go to artist")
        case .removeDownloads: CoreStrings.text("Remove downloads")
        case .addSongs: PlaylistSongSearch.title
        case .renamePlaylist: CoreStrings.text("Rename playlist")
        case .deletePlaylist: CoreStrings.text("Delete playlist")
        case .removePodcast: PodcastSubscribing.removeTitle
        }
    }

    public var isDestructive: Bool {
        self == .removeDownloads || self == .deletePlaylist || self == .removePodcast
    }
}

extension CollectionHeader {
    /// The menu, in order.
    ///
    /// - Parameter editsPlaylist: the page is a playlist the listener can
    ///   rename and delete (`PlaylistAdding.canEdit`). Delete is last, and
    ///   destructive: a playlist could be made from 1.2 and never renamed or
    ///   deleted from either app (the tester, 2026-10-25).
    /// - Parameter removesPodcast: the page is a podcast and this account
    ///   may take it off the server (`AppServices.canRemovePodcasts`). Last,
    ///   after Remove downloads: the one that reaches other people.
    public func actions(
        downloadedCount: Int,
        editsPlaylist: Bool = false,
        removesPodcast: Bool = false
    ) -> [CollectionAction] {
        var actions: [CollectionAction] = []
        // First on a playlist of the listener's own: the thing the page is for.
        if editsPlaylist { actions.append(.addSongs) }
        if !playable.isEmpty { actions += [.playNext, .addToQueue] }
        // Only from a record to its maker, never the other way: an artist
        // page has no artist to go to, and neither does a playlist.
        if artist != nil { actions.append(.goToArtist) }
        if editsPlaylist { actions.append(.renamePlaylist) }
        if downloadedCount > 0 { actions.append(.removeDownloads) }
        if editsPlaylist { actions.append(.deletePlaylist) }
        if removesPodcast, parent.role == .podcast { actions.append(.removePodcast) }
        return actions
    }

    /// The artist an album belongs to, when the entry carries enough to
    /// address one. `nil` rather than a guess: navigating to the wrong artist
    /// is worse than not offering it. Built by `MediaEntry.maker`, which the
    /// player's artist line uses too.
    public var artist: MediaEntry? {
        guard parent.role == .album else { return nil }
        return parent.maker
    }

    /// The artist page's row of best-known songs, above the albums, where
    /// Spotify and Apple Music both put it. Shown only when the server has
    /// any (`MediaServer.topSongs`).
    public static var topSongsTitle: String { CoreStrings.text("Top songs") }

    /// The heading over the artists like this one, at the foot of an
    /// artist's page (`MediaServer.similarArtists`).
    public static var similarArtistsTitle: String { CoreStrings.text("Similar artists") }

    /// What a screen reader calls the menu's button.
    public var moreActionsLabel: String {
        CoreStrings.text("More actions for \(parent.title)")
    }
}

/// The page's Download button: what it shows, and what a screen reader says.
public enum CollectionDownloadState: Equatable, Sendable {
    /// Something here is not on the device yet.
    case available
    /// Average progress across everything here still downloading: shown where
    /// the download was started, rather than only on the Downloads tab.
    case downloading(fraction: Double)
    /// Everything here is on the device; the button does nothing more.
    case complete

    /// - Parameters:
    ///   - playable: the page's playable entries.
    ///   - manifest: the download record for an entry, if any.
    public init(playable: [MediaEntry], manifest: (MediaID) -> DownloadManifest?) {
        let manifests = playable.map { manifest($0.id) }
        let active = manifests.compactMap { $0 }.filter { manifest in
            switch manifest.state {
            case .queued, .downloading: true
            case .completed, .partial, .failed: false
            }
        }
        if !active.isEmpty {
            self = .downloading(fraction: active.reduce(0.0) { $0 + $1.fractionCompleted } / Double(active.count))
        } else if !playable.isEmpty, manifests.allSatisfy({ $0?.state.isPlayableOffline ?? false }) {
            self = .complete
        } else {
            self = .available
        }
    }

    /// Whether a tap does anything: not while downloading, nor once done.
    public var isEnabled: Bool { self == .available }

    public var accessibilityLabel: String {
        switch self {
        case let .downloading(fraction): CoreStrings.text("Downloading, \(Int(saturating: fraction * 100)) percent")
        case .complete: CoreStrings.text("Downloaded")
        case .available: CoreStrings.text("Download all")
        }
    }
}

extension AppServices {
    /// Play next, or Add to queue, from a collection's page: the whole
    /// collection in listening order, never the shuffled one: "add to queue"
    /// on an album means the album. With nothing playing, it plays.
    public func queueAll(of parent: MediaEntry, children: [MediaEntry], next: Bool) async {
        let tracks = children.filter(\.isPlayable)
        guard !tracks.isEmpty else { return }
        prepareForPlayback()
        if player.item == nil {
            await player.play(entries: tracks, startingAt: 0, from: parent)
            return
        }
        // Reversed for Play next, so the first track ends up first: each
        // insertion goes directly after what is playing.
        for entry in (next ? tracks.reversed() : tracks) {
            if next { player.playNext(entry) } else { player.addToQueue(entry) }
        }
    }

    /// Remove downloads, from a collection's page: everything on it that is
    /// on the device, in one call. The array version has existed since a
    /// 40-track album was watched counting itself down 40, 39, 38 as it was
    /// swiped away.
    public func removeDownloads(of children: [MediaEntry]) async {
        await downloads.remove(children.filter { downloads.isDownloaded($0.id) }.map(\.id))
    }
}
