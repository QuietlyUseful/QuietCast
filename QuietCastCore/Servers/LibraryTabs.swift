import Foundation

/// The Library screen's information architecture.
///
/// One tab per kind, and beneath it the filters that kind actually has. The
/// screen this replaced offered a single flat menu — Albums, Artists, Playlists,
/// Favourites, Audiobooks, Podcasts — which put "Artists" and "Audiobooks" at
/// the same level despite one being a way of slicing music and the other being a
/// whole medium. It also had nowhere to put authors, series or unplayed
/// episodes, because a flat list has no room for a second axis.
///
/// This lives in `QuietCastCore` rather than the view so the rules about what is
/// offered, and what each choice asks the server for, are testable.
public enum LibraryTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case music
    case audiobooks
    case podcasts

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .music: CoreStrings.text("Music")
        case .audiobooks: CoreStrings.text("Audiobooks")
        case .podcasts: CoreStrings.text("Podcasts")
        }
    }

    /// Which server answers this tab.
    public var kind: MediaKind {
        switch self {
        case .music: .music
        case .audiobooks: .audiobook
        case .podcasts: .podcast
        }
    }

    public var accent: QuietAccentKind {
        switch self {
        case .music: .music
        case .audiobooks: .audiobook
        case .podcasts: .podcast
        }
    }

    /// In display order. The first is what the tab opens on.
    public var filters: [LibraryFilter] {
        switch self {
        case .music: [.albums, .artists, .playlists, .genres, .favourites]
        case .audiobooks: [.books, .authors, .series, .booksInProgress]
        case .podcasts: [.shows, .latestEpisodes, .unplayedEpisodes]
        }
    }

    public var defaultFilter: LibraryFilter {
        // Every case above is non-empty; the fallback keeps this total rather
        // than trapping if one is ever emptied.
        filters.first ?? .albums
    }
}

/// How a filter's results want to be laid out.
///
/// Covers and titles are what you scan for an album or a book; a name or an
/// episode title is a line of text, and a grid of them is mostly empty space.
public enum LibraryLayout: String, Sendable, CaseIterable {
    case grid
    case list

    public var title: String {
        switch self {
        case .grid: CoreStrings.text("Grid")
        case .list: CoreStrings.text("List")
        }
    }

    public var symbolName: String {
        switch self {
        case .grid: "square.grid.2x2"
        case .list: "list.bullet"
        }
    }

    public var other: LibraryLayout {
        self == .grid ? .list : .grid
    }
}

/// Which layout a section is drawn in, remembered per section.
///
/// **Per section, not one setting for the whole Library.** Wanting artists as
/// covers and episodes as a list is not a contradiction, it is the normal
/// answer — so a single global switch would be wrong for one of them whichever
/// way it was set. `LibraryFilter.defaultLayout` supplies the answer until the
/// listener gives one of their own, and only for the sections where the choice
/// means anything (`offersLayoutChoice`).
///
/// In Core rather than an `@AppStorage` in the view so the resolution rule is
/// testable without a screen — the same reason everything else with a decision
/// in it lives here.
/// `@unchecked` because `UserDefaults` is not marked `Sendable` and is
/// nonetheless documented as thread-safe. Nothing else is stored here.
public struct LibraryLayoutPreference: @unchecked Sendable {

    private let defaults: any KeyValueStore

    public init(defaults: any KeyValueStore = PlatformDefaults.standard) {
        self.defaults = defaults
    }

    public static func key(for filter: LibraryFilter) -> String {
        "quietcast.library.layout.\(filter.rawValue)"
    }

    /// What to draw, honouring the listener's choice where they have made one.
    public func layout(for filter: LibraryFilter) -> LibraryLayout {
        guard filter.offersLayoutChoice else { return filter.defaultLayout }
        guard let stored = defaults.string(forKey: Self.key(for: filter)),
              let layout = LibraryLayout(rawValue: stored)
        else { return filter.defaultLayout }
        return layout
    }

    public func setLayout(_ layout: LibraryLayout, for filter: LibraryFilter) {
        guard filter.offersLayoutChoice else { return }
        defaults.set(layout.rawValue, forKey: Self.key(for: filter))
    }
}

/// How a browse is ordered.
///
/// The Library had no sort at all, and the order it did show — newest first —
/// was a consequence of the endpoint it happened to call rather than a choice
/// anyone made. Apple Music's library sorts; Spotify offers Recents, Recently
/// added, Alphabetical and Creator.
///
/// Deliberately a small set. Every case has to be something *both* adapters can
/// either honour or be honestly excluded from — a sort that silently does
/// nothing on one server is worse than a sort that is not offered there, and
/// `isSupported` is what keeps that decision in Core instead of in a view.
public enum LibrarySort: String, CaseIterable, Identifiable, Hashable, Sendable {
    /// What the Library has always shown, and still the default.
    case recentlyAdded
    case title
    /// Artist for music, author for books. One case, because from the
    /// listener's side it is the same question.
    case creator
    case recentlyPlayed
    case mostPlayed
    case random

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .recentlyAdded: CoreStrings.text("Recently added")
        case .title: CoreStrings.text("Title")
        case .creator: CoreStrings.text("Artist or author")
        case .recentlyPlayed: CoreStrings.text("Recently played")
        case .mostPlayed: CoreStrings.text("Most played")
        case .random: CoreStrings.text("Random")
        }
    }

    public var symbolName: String {
        switch self {
        case .recentlyAdded: "clock.arrow.circlepath"
        case .title: "textformat"
        case .creator: "music.mic"
        case .recentlyPlayed: "play.circle"
        case .mostPlayed: "chart.bar"
        case .random: "shuffle"
        }
    }

    /// Subsonic's `getAlbumList2` type, or `nil` where it has none.
    public var subsonicListType: String? {
        switch self {
        case .recentlyAdded: "newest"
        case .title: "alphabeticalByName"
        case .creator: "alphabeticalByArtist"
        case .recentlyPlayed: "recent"
        case .mostPlayed: "frequent"
        case .random: "random"
        }
    }

    /// Audiobookshelf's `sort` field, or `nil` where it has none.
    ///
    /// ABS sorts by a metadata key path and has no play-count or last-played
    /// ordering on a library listing, so two cases are honestly absent rather
    /// than mapped onto something close.
    public var audiobookshelfKeyPath: String? {
        switch self {
        case .recentlyAdded: "addedAt"
        case .title: "media.metadata.title"
        case .creator: "media.metadata.authorName"
        case .recentlyPlayed, .mostPlayed, .random: nil
        }
    }

    /// Newest-first orderings descend; alphabetical ones do not.
    public var isDescending: Bool {
        switch self {
        case .recentlyAdded, .recentlyPlayed, .mostPlayed: true
        case .title, .creator, .random: false
        }
    }

    /// Whether a given server can actually honour this.
    public func isSupported(by kind: ServerKind) -> Bool {
        switch kind {
        case .navidrome: subsonicListType != nil
        case .audiobookshelf: audiobookshelfKeyPath != nil
        }
    }
}

public enum LibraryFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    // Music
    case albums
    case artists
    case playlists
    /// By the genres the files are tagged with (1.3).
    case genres
    case favourites
    // Audiobooks
    case books
    case authors
    case series
    case booksInProgress
    // Podcasts
    case shows
    case latestEpisodes
    case unplayedEpisodes

    public var id: String { rawValue }

    /// Where Home's "See all" on a kind's shelf of new things goes: the filter
    /// that asks the server the same question the shelf did. Podcasts map to
    /// Latest rather than Shows, because the shelf lists episodes (`HomeStore`
    /// expands the newest shows into their newest episodes), and "See all" has
    /// to lead to more of what was on screen. Moved from iOS's `HomeView` so
    /// Android's Home goes to the same place.
    public static func seeAll(from kind: MediaKind) -> LibraryFilter {
        switch kind {
        case .music: .albums
        case .audiobook: .books
        case .podcast: .latestEpisodes
        }
    }

    public var title: String {
        switch self {
        case .albums: CoreStrings.text("Albums")
        case .artists: CoreStrings.text("Artists")
        case .playlists: CoreStrings.text("Playlists")
        case .genres: CoreStrings.text("Genres")
        case .favourites: CoreStrings.text("Favourites")
        case .books: CoreStrings.text("All books")
        case .authors: CoreStrings.text("Authors")
        case .series: CoreStrings.text("Series")
        case .booksInProgress: CoreStrings.text("In progress")
        case .shows: CoreStrings.text("Shows")
        case .latestEpisodes: CoreStrings.text("Latest")
        case .unplayedEpisodes: CoreStrings.text("Unplayed")
        }
    }

    public var tab: LibraryTab {
        switch self {
        case .albums, .artists, .playlists, .genres, .favourites: .music
        case .books, .authors, .series, .booksInProgress: .audiobooks
        case .shows, .latestEpisodes, .unplayedEpisodes: .podcasts
        }
    }

    public var kind: MediaKind { tab.kind }

    public var target: BrowseRequest.Target {
        switch self {
        case .albums: .recentlyAdded(kind: .music)
        case .artists: .artists
        case .playlists: .playlists
        case .genres: .genres
        case .favourites: .favourites(kind: .music)
        case .books: .recentlyAdded(kind: .audiobook)
        case .authors: .authors
        case .series: .series
        case .booksInProgress: .inProgress(kind: .audiobook)
        case .shows: .recentlyAdded(kind: .podcast)
        // Latest and Unplayed are the same request; only what is hidden from
        // the results differs, so the second is free once the first is cached.
        case .latestEpisodes, .unplayedEpisodes: .latestEpisodes
        }
    }

    /// How this section is drawn **unless the listener says otherwise** — see
    /// `LibraryLayoutPreference`.
    ///
    /// Artists, playlists, authors and series used to be `.list`, which made
    /// four of the eleven sections a wall of small rows: correct, dense, and
    /// nothing like what a music app looks like. Covers are the whole point of
    /// a library, and a playlist or an artist has one. They are grids now, and
    /// the list is a tap away for anyone who preferred it.
    ///
    /// **Episodes stay a list, and that is not an oversight.** An episode is
    /// distinguished by its title, its date and how far through it you are —
    /// none of which fits under a square thumbnail, and all of which is why
    /// every podcast app in existence lists them. Every episode in a show also
    /// shares one piece of artwork, so a grid of them is the same picture
    /// twenty times.
    public var defaultLayout: LibraryLayout {
        switch self {
        case .albums, .favourites, .books, .booksInProgress, .shows,
             .artists, .playlists, .authors, .series: .grid
        // A genre has no picture: a grid of them is a page of blank squares.
        case .latestEpisodes, .unplayedEpisodes, .genres: .list
        }
    }

    /// Whether the listener is offered the choice at all.
    ///
    /// Offering a switch that does nothing useful is worse than not offering
    /// it — the same reasoning as `sorts` above. Episodes are the one section
    /// where the grid genuinely has nothing to show.
    public var offersLayoutChoice: Bool {
        switch self {
        case .latestEpisodes, .unplayedEpisodes, .genres: false
        default: true
        }
    }

    /// Artists and authors are **people**, and people are drawn as circles.
    ///
    /// Not decoration: it is the one cue that separates a shelf of performers
    /// from a shelf of records at a glance, and both Spotify and Apple Music
    /// use it for exactly that reason. A series is not a person, so it keeps
    /// the rounded square.
    public var drawsArtworkAsCircle: Bool {
        self == .artists || self == .authors
    }

    /// Whether finished items are dropped from the results.
    public var hidesFinished: Bool { self == .unplayedEpisodes }

    /// The sorts this filter can offer, on a server that can honour them.
    ///
    /// Most filters get none, and that is the honest answer rather than an
    /// oversight:
    ///
    /// - **Artists, authors, series and playlists** come from endpoints that
    ///   return one unpaged list in the server's own order. There is nothing to
    ///   ask for.
    /// - **Favourites and In progress** are already ordered by the thing that
    ///   makes them a list — when you starred it, how far through you are.
    ///   Re-sorting them alphabetically discards the only ordering they have.
    /// - **Latest and Unplayed episodes** are newest-first by definition. A
    ///   podcast list sorted by title is not a thing anyone wants.
    ///
    /// Offering an option that quietly does nothing is the failure this avoids;
    /// it is the same shape as the favourite star that never changed.
    public var sorts: [LibrarySort] {
        switch self {
        case .albums:
            [.recentlyAdded, .title, .creator, .recentlyPlayed, .mostPlayed, .random]
        case .books, .shows:
            [.recentlyAdded, .title, .creator]
        case .artists, .playlists, .genres, .favourites, .authors, .series,
             .booksInProgress, .latestEpisodes, .unplayedEpisodes:
            []
        }
    }

    /// The sorts this filter offers against a particular server.
    public func sorts(on kind: ServerKind) -> [LibrarySort] {
        let supported = sorts.filter { $0.isSupported(by: kind) }
        // One option is not a choice. Rather than draw a menu that cannot
        // change anything, offer nothing.
        return supported.count > 1 ? supported : []
    }

    public var defaultSort: LibrarySort { .recentlyAdded }

    /// What to say when the server answers with nothing.
    public var emptyMessage: String {
        switch self {
        case .albums: CoreStrings.text("No albums on your music server yet.")
        case .artists: CoreStrings.text("No artists on your music server yet.")
        case .playlists: CoreStrings.text("You haven't made any playlists yet.")
        case .genres: CoreStrings.text("None of your music is tagged with a genre.")
        case .favourites: CoreStrings.text("Star something and it will show up here.")
        case .books: CoreStrings.text("No audiobooks in your library yet.")
        case .authors: CoreStrings.text("No authors in your library yet.")
        case .series: CoreStrings.text("None of your books are part of a series.")
        case .booksInProgress: CoreStrings.text("You aren't part way through any books.")
        // Not "you aren't subscribed to any podcasts yet": true for the
        // server's admin since 1.3, who can add one from here, and still a
        // thing everyone else cannot do. So this says only what is so, and
        // the screen adds the button or the sentence about who can
        // (`PodcastSubscribing.emptyAction`).
        case .shows: CoreStrings.text("No podcasts in your Audiobookshelf library yet.")
        case .latestEpisodes: CoreStrings.text("No episodes have arrived yet.")
        case .unplayedEpisodes: CoreStrings.text("You're all caught up.")
        }
    }

    /// One symbol per category, for the car's category rows: Apple Music
    /// gives each its own, and one book beside every Books row said nothing
    /// (CarPlay simulator, 2026-09-27).
    public var symbolName: String {
        switch self {
        case .albums: "square.stack"
        case .artists: "music.mic"
        case .playlists: "music.note.list"
        case .genres: "guitars"
        case .favourites: "star"
        case .books: "books.vertical"
        case .authors: "person.2"
        case .series: "rectangle.stack"
        case .booksInProgress: "clock"
        case .shows: "square.grid.2x2"
        case .latestEpisodes: "sparkles"
        case .unplayedEpisodes: "circle"
        }
    }

    public var emptySymbolName: String {
        switch self {
        case .albums, .artists, .playlists, .genres, .favourites: "opticaldisc"
        case .books, .authors, .series, .booksInProgress: "book.closed"
        case .shows, .latestEpisodes: "headphones"
        case .unplayedEpisodes: "checkmark.circle"
        }
    }
}
