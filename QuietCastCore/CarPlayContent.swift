import Foundation

/// What CarPlay shows, decided here rather than in the template code.
///
/// The rules that matter in a car are not layout rules — how long a row's text
/// may be, how many rows a driver may be shown, what is reachable with no
/// signal — and none of them are testable once they are tangled up in
/// `CPListTemplate`. So the templates render what this decides and nothing else.
///
/// Replaces `CarPlayDataProvider`, which was built on the RSS-era `PodcastShow`
/// and `LibraryStore` and could not see a server library at all.
public enum CarPlayTab: String, CaseIterable, Identifiable, Sendable {
    /// What you were part way through. First, because it is what almost every
    /// drive starts with.
    case resume
    /// Not a tab any more — see `CarPlayContent.availableTabs`. The case remains
    /// because the "Downloaded" list a browse tab pushes is rendered with these
    /// rules: its title, its symbol, and above all its empty message, which is
    /// the one screen that has to say something useful with no signal.
    case downloads
    case books
    case podcasts
    case music

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .resume: CoreStrings.text("Resume")
        case .downloads: CoreStrings.text("Downloads")
        case .books: CoreStrings.text("Books")
        case .podcasts: CoreStrings.text("Podcasts")
        case .music: CoreStrings.text("Music")
        }
    }

    /// SF Symbol for the tab bar.
    public var symbolName: String {
        switch self {
        case .resume: "play.circle"
        case .downloads: "arrow.down.circle"
        case .books: "book.closed"
        case .podcasts: "headphones"
        case .music: "music.note"
        }
    }

    /// The kind whose server must be connected for this tab to have anything
    /// to say. `nil` where the tab works offline.
    public var requiredKind: MediaKind? {
        switch self {
        case .resume, .downloads: nil
        case .books: .audiobook
        case .podcasts: .podcast
        case .music: .music
        }
    }

    /// The Library tab this browses.
    ///
    /// CarPlay reuses `LibraryTab` and `LibraryFilter` rather than defining its
    /// own categories, so the car and the phone cannot come to disagree about
    /// what "Albums" asks the server for. It is also the reason the car gets
    /// Authors and Series for free.
    public var libraryTab: LibraryTab? {
        switch self {
        case .music: .music
        case .books: .audiobooks
        case .podcasts: .podcasts
        case .resume, .downloads: nil
        }
    }

    public var emptyMessage: String {
        switch self {
        case .resume: CoreStrings.text("Nothing started yet")
        case .downloads: CoreStrings.text("No downloads on this device")
        case .books: CoreStrings.text("No books")
        case .podcasts: CoreStrings.text("No episodes")
        case .music: CoreStrings.text("No albums")
        }
    }
}

/// A choice on a browse tab's first screen.
///
/// Not simply `LibraryFilter`, because "Downloaded" is not a way of slicing the
/// server's library — it is a different source entirely, answerable with no
/// network at all.
public enum CarPlayCategory: Identifiable, Hashable, Sendable {
    /// Everything on this device for the tab's kind.
    case downloaded
    case filter(LibraryFilter)

    public var id: String {
        switch self {
        case .downloaded: "downloaded"
        case let .filter(filter): filter.rawValue
        }
    }

    public var title: String {
        switch self {
        case .downloaded: CoreStrings.text("Downloaded")
        case let .filter(filter): filter.title
        }
    }

    /// A symbol for every row, not only Downloaded. With one row carrying an
    /// image and the rest none, the car drew an empty dark circle on that row
    /// and set it in from all the others (developer's photos, 2026-09-27).
    public var symbolName: String {
        switch self {
        case .downloaded: "arrow.down.circle"
        case let .filter(filter): filter.symbolName
        }
    }
}

/// A whole-list action, offered above the rows it acts on.
///
/// A playlist of 279 tracks opened as 279 rows and nothing else, so the only way
/// to start it was to pick a track — which means reading a list at the wheel to
/// answer a question ("just play it") that needs no reading at all. This is the
/// row Apple Music puts at the top of the same screen.
public enum CarPlayListAction: String, Identifiable, CaseIterable, Sendable {
    case playAll
    case shuffle

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .playAll: CoreStrings.text("Play all")
        case .shuffle: CoreStrings.text("Shuffle")
        }
    }

    public var symbolName: String {
        switch self {
        case .playAll: "play.fill"
        case .shuffle: "shuffle"
        }
    }
}

/// One row in a CarPlay list.
public struct CarPlayRow: Identifiable, Equatable, Sendable {
    public let id: MediaID
    public let title: String
    public let subtitle: String?
    /// Whether choosing this starts audio or opens another list.
    ///
    /// **A book plays here, and opens on the phone.** That divergence is
    /// deliberate, not an oversight to be tidied up later. On the phone a book
    /// opens onto its chapters because looking before committing twenty hours is
    /// worth a screen; in a car the driver is driving, and every extra tap
    /// between them and the audio is time spent not looking at the road.
    public let isPlayable: Bool
    public let isDownloaded: Bool
    /// Where the cover comes from. Carried rather than resolved here because
    /// Subsonic addresses art by an opaque token that only its adapter can turn
    /// into a URL, and Core must not hold images.
    public let artwork: ArtworkRef
    /// How far through this is, when it is part way through: seconds heard
    /// and seconds in all. What a car draws as a progress bar on the row or
    /// the card (1.3 F7). `nil` for anything not started, finished, or with
    /// no place to keep, which is all music. Set after construction, so no
    /// call site gains a defaulted parameter it could silently drop.
    public var heard: Heard?

    public struct Heard: Equatable, Sendable {
        public let elapsed: TimeInterval
        public let duration: TimeInterval
        /// 0 to 1.
        public var fraction: Double { duration > 0 ? min(1, max(0, elapsed / duration)) : 0 }
    }

    /// Whether the cover is a book's, which is taller than it is wide: a car
    /// that can draw a card to the cover's own shape is told to.
    public var hasPortraitCover: Bool { id.kind == .audiobook }

    public init(
        id: MediaID,
        title: String,
        subtitle: String?,
        isPlayable: Bool,
        isDownloaded: Bool,
        artwork: ArtworkRef = .none
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.isPlayable = isPlayable
        self.isDownloaded = isDownloaded
        self.artwork = artwork
    }
}

/// One row on the car's "Downloaded" screen, with the downloads behind it.
///
/// A downloaded album or playlist is many manifests — one per track, because
/// that is how music is fetched — and listing them flat is what left a driver
/// with 40 track rows and no way to say "play the playlist". So the rows are
/// built from `DownloadGrouping`, the same grouping the phone's Downloads tab
/// uses, and a group of more than one carries its members here rather than
/// being flattened away.
public struct CarPlayDownloadRow: Identifiable, Sendable {
    public let row: CarPlayRow
    /// Everything this row stands for: one download, or every track of an
    /// album, every episode of a show.
    public let manifests: [DownloadManifest]

    /// The row's own id, which for a collection is its **first member's**.
    ///
    /// Deliberately a real `MediaID` rather than a synthetic one: a manifest
    /// belongs to exactly one group, so this is unique across the screen, and it
    /// keeps `CarPlayRow` a single simple shape. The ambiguity it looks like it
    /// creates — the same id naming both a collection and a track — is resolved
    /// by `row.isPlayable`, which is false for a collection and true for the
    /// track inside it.
    public var id: MediaID { row.id }

    /// Whether choosing this opens a list rather than starting audio.
    public var isCollection: Bool { manifests.count > 1 }
}

/// What sits above a collection's rows: its cover, what it is, and the
/// whole-list actions as buttons beside it (1.3 F7).
///
/// An album opened in the car was a title bar and a list. This is the top of
/// the same screen in Apple Music: the record you chose, confirmed by its
/// cover before anything is read, with Play and Shuffle where a thumb finds
/// them. A car that cannot draw one (before iOS 26.4) lists the actions as
/// rows, as it always did; either way they come from `CarPlayContent.actions`.
public struct CarPlayHeader: Equatable, Sendable {
    public let title: String
    /// Who made it and how much there is: "Mono Atlas · 12 tracks".
    public let subtitle: String?
    public let artwork: ArtworkRef
    /// The collection itself, for resolving a cover the way a row does.
    public let id: MediaID
}

/// A few covers on a browse tab's first screen, under its categories: what
/// is new, or what is under way (1.3 F7).
public struct CarPlayShelf: Equatable, Sendable {
    public let title: String
    public let rows: [CarPlayRow]
}

public enum CarPlayContent {

    // MARK: - The redesign (1.3 F7)

    /// How many of Resume's items are drawn as cards. The first few are what
    /// a drive starts with; past that a driver is searching, and a list
    /// searches faster than a row of pictures.
    public static let maximumResumeCards = 4

    /// How many covers a browse tab's shelf holds.
    public static let maximumShelfItems = 8

    /// How many rows may sit under Resume's cards: one, so that the list
    /// cannot scroll.
    ///
    /// **Cards over a list long enough to scroll hang a car's screen**
    /// (developer's iPhone, iOS 27.0.1, 2026-12-26, §3.108). Four cards and
    /// two rows handed to the car while Resume was the screen showing left
    /// the system's template host laying out for ever: no touches, and
    /// twelve seconds later the car back on its own home screen. Four cards
    /// and one row, which fit the car simulator's Standard screen, never
    /// did; nor did rows alone, which is every other list in the car.
    public static let maximumRowsUnderCards = 1

    /// Resume, split into the cards at the top and the rows under them.
    /// One item is a row, not a lonely card; and more than the cards and
    /// `maximumRowsUnderCards` is a plain list, nothing lost.
    ///
    /// - Parameter hasFootnote: whether a line is drawn under the list (what
    ///   a free listener is told, `libraryLockedMessage`). It is a row to
    ///   the car, so it takes the one place under the cards. Not defaulted:
    ///   a caller that forgot it would draw cards over two rows.
    public static func resumeLayout(
        _ rows: [CarPlayRow],
        hasFootnote: Bool
    ) -> (cards: [CarPlayRow], rows: [CarPlayRow]) {
        let rowsUnderCards = maximumRowsUnderCards - (hasFootnote ? 1 : 0)
        guard rows.count > 1, rows.count <= maximumResumeCards + max(0, rowsUnderCards) else { return ([], rows) }
        let cards = Array(rows.prefix(maximumResumeCards))
        return (cards, Array(rows.dropFirst(cards.count)))
    }

    /// A browse tab's categories, split into the buttons across the top and
    /// whatever the car has no room to draw as one, which stay rows.
    ///
    /// - Parameter buttonLimit: how many header buttons this car draws. It
    ///   drops the rest silently, so which become rows is decided here:
    ///   the last ones, Downloaded never, because it is first.
    public static func rootLayout(
        for tab: CarPlayTab,
        buttonLimit: Int
    ) -> (buttons: [CarPlayCategory], rows: [CarPlayCategory]) {
        let all = categories(for: tab)
        guard buttonLimit > 0 else { return ([], all) }
        return (Array(all.prefix(buttonLimit)), Array(all.dropFirst(buttonLimit)))
    }

    /// Which of a tab's categories fills its shelf, and what the shelf is
    /// called: the question Home's own shelf for that kind asks
    /// (`LibraryFilter.seeAll`), so the car's first screen and the phone's
    /// show the same new things.
    public static func shelfFilter(for tab: CarPlayTab) -> (filter: LibraryFilter, title: String)? {
        switch tab {
        case .music: (.seeAll(from: .music), CoreStrings.text("New music"))
        case .books: (.seeAll(from: .audiobook), CoreStrings.text("New audiobooks"))
        case .podcasts: (.seeAll(from: .podcast), CoreStrings.text("New episodes"))
        case .resume, .downloads: nil
        }
    }

    /// The header for a collection opened from `entry`, or nil when what it
    /// opens is a shelf of things to choose from rather than one thing to
    /// play: an artist's albums, an author's books, a series.
    public static func header(for entry: MediaEntry, children: [MediaEntry]) -> CarPlayHeader? {
        switch entry.role {
        case .album, .playlist, .podcast: break
        case .artist, .author, .series, .genre, .book, .track, .episode: return nil
        }
        let playable = children.filter(\.isPlayable).count
        let counted: String? = switch entry.id.kind {
        case .music: CoreStrings.text("\(playable) tracks")
        case .podcast: CoreStrings.text("\(playable) episodes")
        case .audiobook: CoreStrings.text("\(playable) books")
        }
        // A playlist's own line is already a count, written by the server's
        // adapter: with the count from here beside it the header read
        // "150 tracks · 150 tracks" (CarPlay Simulator, 2026-11-14). It is
        // kept only when nothing here can be counted.
        let made = entry.role == .playlist && playable > 0 ? nil : entry.subtitle.map { trimmed($0) }
        let parts = [made, playable == 0 ? nil : counted]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return CarPlayHeader(
            title: trimmed(entry.title),
            subtitle: parts.isEmpty ? nil : parts.joined(separator: " · "),
            artwork: entry.artwork,
            id: entry.id
        )
    }

    /// The line under a cover, on a shelf or a card, where there is room
    /// for a few words and no more: the row's whole line, "1h 52m left ·
    /// Offline · Two Hot Takes", was cut to "1h 52m left · O…" (CarPlay
    /// Simulator, 2026-11-14). Something part way through says how long is
    /// left and stops; anything else keeps its line.
    public static func coverDetail(for row: CarPlayRow) -> String? {
        guard let heard = row.heard else { return row.subtitle }
        return CoreStrings.text("\(durationText(heard.duration - heard.elapsed)) left")
    }

    /// How far through something is, for a progress bar: the rule the "x
    /// left" line already follows, so a row never shows a bar and a plain
    /// length at once.
    public static func heard(_ progress: LocalProgress?) -> CarPlayRow.Heard? {
        guard let progress, !progress.isFinished,
              progress.position > HomeStore.startedThreshold,
              let duration = progress.duration, duration > progress.position else { return nil }
        return CarPlayRow.Heard(elapsed: progress.position, duration: duration)
    }

    /// The most rows a driver is shown.
    ///
    /// CarPlay enforces its own ceiling, which varies by vehicle, and a template
    /// that exceeds it is truncated by the system anyway. Choosing a number here
    /// means the truncation is ours and predictable rather than the head unit's.
    ///
    /// **This is a reading limit and nothing else.** It used to be the playback
    /// limit too, because `didSelect(action:rows:in:)` handed `playAll` the
    /// *rows* — so "Play all" on a playlist queued 24 tracks and stopped, and
    /// "Shuffle" chose its starting index from the same 24. A driver cannot see
    /// that happen: the list simply ends and the audio simply stops. What a
    /// driver reads and what a queue holds are different questions, and
    /// `maximumPlayableEntries` is the answer to the second.
    public static let maximumRows = 24

    /// The most entries a whole-list action may queue.
    ///
    /// Far above `maximumRows`, because nothing here is read — it is the queue
    /// behind one tap on *Play all*. Bounded rather than unbounded for the
    /// reason `MediaServer.fullBrowse` is: this answers a single tap, and
    /// a server that keeps saying `hasMore` must not be able to hold it open.
    /// 500 covers every album and every sane playlist; beyond it the queue
    /// simply ends earlier than the collection does, which is the same
    /// concession `PlaybackSnapshot.maximumEntries` already makes.
    public static let maximumPlayableEntries = 500

    /// What a whole-list action actually queues.
    ///
    /// In Core, and separate from `rows(for:)`, because those two answer
    /// different questions and conflating them was the bug: the coordinator
    /// resolved *rows* back into entries, and rows are capped at
    /// `maximumRows` for reading. This is capped at `maximumPlayableEntries`
    /// instead, which is the only limit a queue has a reason to obey.
    public static func playableEntries(from entries: [MediaEntry]) -> [MediaEntry] {
        Array(entries.filter(\.isPlayable).prefix(maximumPlayableEntries))
    }

    /// Whether the car should offer a Resume tab at all, decided from **local
    /// state only**.
    ///
    /// `availableTabs` takes `connectedKinds` from `configuredKinds` precisely
    /// so the tab bar cannot change shape under a driver once the servers
    /// reply — and then `hasResumable` was answered from a list that, at
    /// `setRoot()` time, could only see items that were *downloaded*. So a
    /// listener eight hours into a **streamed** audiobook got no Resume tab on
    /// the first draw, and `loadAll()` then found one and called
    /// `setRootTemplate` again, replacing the whole tab bar and discarding
    /// whichever tab they had selected. The fix for one input was never applied
    /// to the other.
    ///
    /// Both sources here are on disk before any network: `PlaybackSnapshotStore`
    /// decodes in `init`, and `ProgressStore` is read by
    /// `ProgressCoordinator.loadLocalPositions()` during `prepare()`.
    ///
    /// - Parameter startedThreshold: how far in something must be to count.
    ///   Defaulted to the phone's own number rather than a second copy of it —
    ///   the car used a hardcoded 30 while Home used 5, so an episode dipped
    ///   into for twenty seconds appeared on one and not the other.
    public static func hasSomethingToResume(
        snapshots: [PlaybackSnapshot],
        progress: [MediaID: LocalProgress],
        startedThreshold: TimeInterval = HomeStore.startedThreshold
    ) -> Bool {
        if snapshots.contains(where: \.isUsable) { return true }
        return progress.values.contains { position in
            position.id.kind.resumesPosition
                && !position.isFinished
                && position.position > startedThreshold
        }
    }

    /// What a list with no rows should say.
    ///
    /// Three states, and telling them apart is the whole point. A driver cannot
    /// investigate anything, so "No albums" over a library that is merely
    /// unreachable is worse than useless — it is a statement about the library
    /// made when the truth is a statement about the connection.
    ///
    /// In Core rather than in the template code because it is a decision, and
    /// `CPListTemplate` cannot be built in a test.
    public static func placeholderMessage(
        for tab: CarPlayTab,
        isLoading: Bool,
        isReachable: Bool
    ) -> String {
        if isLoading { return CoreStrings.text("Loading…") }
        // Checked after loading: a tab that is still fetching has not yet
        // discovered anything about the connection.
        if !isReachable { return CoreStrings.text("Can't reach your server") }
        return tab.emptyMessage
    }

    /// The deepest an audio app's template stack may go, the root included.
    /// CarPlay Developer Guide (June 2026): audio apps "are limited to a depth
    /// of 5 templates". Pushing past it fails, and without a completion
    /// handler it throws.
    public static let maximumTemplateDepth = 5

    /// How many templates to keep before pushing Now Playing, so that Up Next
    /// can still be pushed on top of it.
    ///
    /// Two places are reserved, one each for Now Playing and Up Next. Only
    /// music's artist path is deep enough to need it: pushed from an album
    /// reached through an artist, the album is popped first, so going back from
    /// Now Playing lands on the artist. That is the smaller loss than an Up
    /// Next button that silently does nothing.
    public static func depthToKeepBeforeNowPlaying(currentDepth: Int) -> Int {
        max(1, min(currentDepth, maximumTemplateDepth - 2))
    }

    /// What the car says when there is nothing to show at all: no server set
    /// up and nothing on the device.
    ///
    /// Its own sentence, because the only honest one. The empty root used to be
    /// drawn as the Downloads tab, a tab the car no longer has, and so said "No
    /// downloads on this device" to someone who had simply not connected a
    /// server yet, which is true and useless. There is nothing a driver can do
    /// about it in the car, so it says where the fix is.
    ///
    /// **A statement, not an instruction.** It read "Connect a server in
    /// QuietCast on your iPhone.", and CarPlay's guidelines for audio apps
    /// are specific: a message may say what the condition is, and must not
    /// include wording that asks the driver to do something on the phone.
    public static var nothingSetUpMessage: String {
        CoreStrings.text("No server is connected yet")
    }

    /// What a free listener is told where the browse tabs would be.
    ///
    /// Carrying on with whatever was playing is free, in the car as on the
    /// phone; browsing the whole library from the car is part of QuietCast
    /// Pro (`ProFeature.carPlayLibrary`). Said as a fact, for the same reason
    /// as the message above, and short enough to read in a glance.
    public static var libraryLockedMessage: String {
        CoreStrings.text("Library browsing is part of QuietCast Pro")
    }

    /// What the car's empty screen says, for a listener with nothing to
    /// resume. Three different truths, and only one of them is about money.
    public static func emptyRootMessage(hasServer: Bool, browsingUnlocked: Bool) -> String {
        guard hasServer else { return nothingSetUpMessage }
        return browsingUnlocked ? CarPlayTab.resume.emptyMessage : libraryLockedMessage
    }

    /// The longest a row's text may be before it is cut.
    ///
    /// A driver reads a row in a glance, and a full podcast episode title is a
    /// sentence. Cutting is kinder than wrapping into something unreadable.
    public static let maximumTitleLength = 48

    /// Builds the rows for a list of entries.
    ///
    /// - Parameters:
    ///   - progress: for the "x left" line, which is the single most useful
    ///     thing to know about a book you are returning to.
    ///   - isDownloaded: marks what will play with no signal — the difference
    ///     between a tunnel being fine and being silent.
    public static func rows(
        for entries: [MediaEntry],
        progress: (MediaID) -> LocalProgress? = { _ in nil },
        isDownloaded: (MediaID) -> Bool = { _ in false },
        limit: Int = maximumRows
    ) -> [CarPlayRow] {
        entries.prefix(limit).map { entry in
            var row = CarPlayRow(
                id: entry.id,
                title: trimmed(entry.title),
                subtitle: subtitle(
                    for: entry,
                    progress: progress(entry.id),
                    isDownloaded: isDownloaded(entry.id)
                ),
                isPlayable: entry.isPlayable,
                isDownloaded: isDownloaded(entry.id),
                artwork: entry.artwork
            )
            if entry.isPlayable { row.heard = heard(progress(entry.id)) }
            return row
        }
    }

    /// What the car's "Downloaded" screen shows for one kind.
    ///
    /// Grouped, not flat. Music is downloaded a track at a time, so a playlist
    /// of forty tracks arrived as forty rows with nothing above them — the
    /// driver could play any one track and could not play the playlist, which
    /// is the one thing they opened the screen to do. `DownloadGrouping` already
    /// knows how to put those back together (it is what the phone's Downloads
    /// tab draws), and `DownloadManifest.groupID` is the playlist's or album's
    /// own id, captured when the download was started.
    ///
    /// - Parameters:
    ///   - kind: the tab's own kind, or `nil` for everything on the device.
    ///   - progress: for the "x left" line on a single downloaded book or
    ///     episode.
    public static func downloaded(
        from manifests: [DownloadManifest],
        kind: MediaKind?,
        progress: (MediaID) -> LocalProgress? = { _ in nil },
        limit: Int = maximumRows
    ) -> [CarPlayDownloadRow] {
        let playable = manifests.filter { manifest in
            manifest.hasAudioOnDevice && (kind == nil || manifest.id.kind == kind)
        }

        return DownloadGrouping.groups(from: playable)
            .prefix(limit)
            .compactMap { group in
                guard let first = group.manifests.first else { return nil }
                guard group.manifests.count > 1 else {
                    return CarPlayDownloadRow(
                        row: row(for: first, progress: progress(first.id)),
                        manifests: group.manifests
                    )
                }
                return CarPlayDownloadRow(
                    row: CarPlayRow(
                        id: first.id,
                        title: trimmed(group.title),
                        subtitle: collectionSubtitle(
                            count: group.manifests.count,
                            kind: group.kind
                        ),
                        // Opens rather than plays. "Play all" and "Shuffle" sit
                        // at the top of what it opens, which is where somebody
                        // meaning to play a whole collection finds them.
                        isPlayable: false,
                        isDownloaded: true,
                        artwork: group.artwork
                    ),
                    manifests: group.manifests
                )
            }
    }

    /// One downloaded item as a row, described from its manifest alone — no
    /// server involved, which is the entire point of a downloads screen.
    public static func row(
        for manifest: DownloadManifest,
        progress: LocalProgress? = nil
    ) -> CarPlayRow {
        // The manifest's own entry, plus the one thing it does not carry: how
        // long the audio on disk actually runs, which is the first thing a
        // driver's eye goes to under a title.
        let entry = MediaEntry(
            id: manifest.id,
            role: manifest.id.kind.offlineRole,
            title: manifest.title,
            subtitle: manifest.subtitle,
            artwork: manifest.artwork,
            duration: manifest.offlineDuration
        )
        var row = CarPlayRow(
            id: manifest.id,
            title: trimmed(manifest.title),
            subtitle: subtitle(for: entry, progress: progress, isDownloaded: true),
            isPlayable: true,
            isDownloaded: true,
            artwork: manifest.artwork
        )
        row.heard = heard(progress)
        return row
    }

    /// "12 tracks · Offline". Counted rather than listed, because the count is
    /// the only thing about a collection a driver reads at a glance.
    ///
    /// Each count is a catalogue string with its own plural forms. This was
    /// assembled from English nouns and a ternary, so it read "12 tracks ·
    /// Offline" in every language the car was set to.
    static func collectionSubtitle(count: Int, kind: MediaKind) -> String {
        let counted = switch kind {
        case .music: CoreStrings.text("\(count) tracks")
        case .podcast: CoreStrings.text("\(count) episodes")
        case .audiobook: CoreStrings.text("\(count) books")
        }
        return "\(counted) · \(CoreStrings.text("Offline"))"
    }

    /// The categories a browse tab opens on.
    ///
    /// **Downloaded comes first.** A car has four tab slots and this app wants
    /// five, so a standalone Downloads tab is the one that loses — but offline
    /// audio is the single most important thing to reach in a vehicle, and
    /// dropping the tab must not mean dropping the route. Putting it inside each
    /// browse tab means it is reachable from wherever the driver already is, and
    /// scoped to the kind they are already looking at.
    ///
    /// The rest come from `LibraryTab.filters`, the same list the phone draws as
    /// chips, so the car and the phone cannot disagree about what a category
    /// asks the server for.
    public static func categories(for tab: CarPlayTab) -> [CarPlayCategory] {
        guard let library = tab.libraryTab else { return [] }
        return [.downloaded] + library.filters.map(CarPlayCategory.filter)
    }

    /// The whole-list actions worth offering above a set of entries.
    ///
    /// The same rules the phone's collection screen follows, so the two cannot
    /// disagree about when either is meaningful:
    ///
    /// - **Nothing for a list of folders.** An artist's albums are opened, not
    ///   played, and "Play all" over them would promise something no row beneath
    ///   it does.
    /// - **Nothing for a list of books.** A book is many hours; an author's
    ///   works are a shelf, not a playlist, and "Play all" there would queue
    ///   days of audio behind one tap. The phone drops its Play button over the
    ///   same grid for the same reason.
    /// - **Shuffle as the phone has it** (`CollectionLayout.offersShuffle`):
    ///   music, and two tracks or more.
    public static func actions(for entries: [MediaEntry]) -> [CarPlayListAction] {
        let playable = entries.filter(\.isPlayable)
        guard !playable.isEmpty else { return [] }
        guard !playable.contains(where: { $0.role == .book }) else { return [] }
        guard CollectionLayout.offersShuffle(playable, hasMore: false) else { return [.playAll] }
        return [.playAll, .shuffle]
    }

    /// The line under a row's title.
    ///
    /// Ordered by what a driver needs first: how much is left, then whether it
    /// works without signal, then what it is.
    public static func subtitle(
        for entry: MediaEntry,
        progress: LocalProgress?,
        isDownloaded: Bool
    ) -> String? {
        var parts: [String] = []

        // The same threshold Home and the Resume tab use. This read 30, which
        // meant a row could say "x left" in one place and a plain duration in
        // another for the same episode.
        if let progress, !progress.isFinished,
           progress.position > HomeStore.startedThreshold,
           let duration = progress.duration, duration > progress.position {
            parts.append(CoreStrings.text("\(durationText(duration - progress.position)) left"))
        } else if let duration = entry.duration, duration > 0, entry.isPlayable {
            parts.append(durationText(duration))
        }

        if isDownloaded { parts.append(CoreStrings.text("Offline")) }
        if let subtitle = entry.subtitle, parts.count < 2 {
            parts.append(trimmed(subtitle))
        }

        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " · ")
    }

    /// Collapses whitespace and cuts to a glanceable length.
    public static func trimmed(_ value: String, limit: Int = maximumTitleLength) -> String {
        let collapsed = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        // Cut at a word boundary where there is one nearby, so a row does not
        // end mid-syllable.
        let cut = String(collapsed.prefix(limit - 1))
        let boundary = cut.lastIndex(of: " ")
        let kept = boundary.map { cut[cut.startIndex..<$0] }.map(String.init) ?? cut
        return (kept.count >= limit / 2 ? kept : cut) + "…"
    }

    public static func durationText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(saturating: ServerSeconds.clamped(seconds).rounded()))
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        // Anything under a minute still has something left to play, and "0m"
        // reads as finished.
        return "\(max(1, minutes))m"
    }

    /// Which tabs are worth showing.
    ///
    /// **Downloads is not one of them.** It was, and it was a duplicate: every
    /// browse tab already opens on a "Downloaded" category (see
    /// `categories(for:)`), scoped to the kind the driver is already looking at,
    /// which is strictly more useful than one undifferentiated list. Keeping
    /// both meant a tab bar that offered the same audio twice and spent one of a
    /// car's few slots doing it.
    ///
    /// It was also the worse of the two copies. The tab is built once when the
    /// car connects and only refreshed when something asks it to, so a podcast
    /// downloaded during the drive left it still reading "No downloads on this
    /// device" — while the Podcasts tab's Downloaded category, which reads the
    /// manifests at the moment it is opened, listed it correctly.
    ///
    /// - Parameters:
    ///   - limit: how many tabs this car will draw. CarPlay publishes its own
    ///     maximum and silently drops the rest, so the choice of which to lose
    ///     is made here rather than by the head unit taking the last ones.
    ///   - browsingUnlocked: whether the browse tabs are offered at all.
    ///     Without QuietCast Pro the car has Resume and Now Playing, which is
    ///     the part of a drive that is "carry on with what I was listening
    ///     to"; the library is the part that is paid for. No default: a call
    ///     site that forgot to ask would unlock the car for everybody.
    public static func availableTabs(
        connectedKinds: Set<MediaKind>,
        hasResumable: Bool,
        browsingUnlocked: Bool,
        limit: Int = 5
    ) -> [CarPlayTab] {
        let offered = CarPlayTab.allCases.filter { tab in
            switch tab {
            case .resume: hasResumable
            case .downloads: false
            default: browsingUnlocked && (tab.requiredKind.map(connectedKinds.contains) ?? true)
            }
        }

        guard offered.count > limit else { return offered }

        // Resume first: it is what almost every drive starts with. Then the
        // media in the order the phone lists them, so the car and the phone do
        // not disagree about where audiobooks sit.
        let priority: [CarPlayTab] = [.resume, .books, .podcasts, .music]

        let kept = Set(priority.filter(offered.contains).prefix(limit))
        return offered.filter(kept.contains)
    }
}
