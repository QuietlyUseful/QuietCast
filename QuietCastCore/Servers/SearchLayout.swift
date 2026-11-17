import Foundation

/// How search results are arranged: a top result, then one group per kind of
/// thing, in a fixed order.
///
/// Results used to arrive as one list per *server kind*, so "Music" held
/// artists, albums and songs in whatever order the server sent them, and
/// nothing said which row was which (developer's screenshots, 2026-09-27).
/// Apple Music and Spotify both lead with the best match and then group by
/// what each result is. Pure, so the arrangement is testable without a screen.
public struct SearchLayout: Equatable, Sendable {

    /// One kind of result, in reading order.
    public enum Group: Int, CaseIterable, Codable, Sendable, Identifiable {
        case artists, albums, songs, playlists, books, authors, series, shows, episodes

        public var id: Int { rawValue }

        public init(role: MediaEntry.Role) {
            switch role {
            case .artist: self = .artists
            case .album: self = .albums
            case .track: self = .songs
            case .playlist: self = .playlists
            case .book: self = .books
            case .author: self = .authors
            case .series: self = .series
            // Search never returns one; filed with what it holds.
            case .genre: self = .albums
            case .podcast: self = .shows
            case .episode: self = .episodes
            }
        }

        public var title: String {
            switch self {
            case .artists: CoreStrings.text("Artists")
            case .albums: CoreStrings.text("Albums")
            case .songs: CoreStrings.text("Songs")
            case .playlists: CoreStrings.text("Playlists")
            case .books: CoreStrings.text("Books")
            case .authors: CoreStrings.text("Authors")
            case .series: CoreStrings.text("Series")
            case .shows: CoreStrings.text("Shows")
            case .episodes: CoreStrings.text("Episodes")
            }
        }

        /// How many rows show before "Show all". Songs get more because a
        /// search for a title is most often a search for a song.
        public var previewCount: Int {
            self == .songs ? 6 : 4
        }

        /// The kind of server whose results fill this group.
        public var kind: MediaKind {
            switch self {
            case .artists, .albums, .songs, .playlists: .music
            case .books, .authors, .series: .audiobook
            case .shows, .episodes: .podcast
            }
        }
    }

    public struct Section: Equatable, Sendable, Identifiable {
        public let group: Group
        public let entries: [MediaEntry]
        public var id: Group { group }
    }

    /// The single best match, when one is clearly better than a guess. Shown
    /// once, above the groups, and not repeated inside its own group.
    public let topResult: MediaEntry?
    public let sections: [Section]

    public static let empty = SearchLayout(topResult: nil, sections: [])

    public var isEmpty: Bool { topResult == nil && sections.isEmpty }

    /// Arranges what the servers answered for `query`.
    public static func arrange(_ entries: [MediaEntry], query: String) -> SearchLayout {
        let needle = normalised(query)
        // Best first within each group, the server's own order breaking ties,
        // so a server that already ranks well is not second-guessed.
        let scored = entries.enumerated().map { (offset: $0.offset, entry: $0.element, score: score($0.element.title, needle)) }

        let top = scored
            .filter { $0.score >= MatchScore.wordPrefix.rawValue }
            .max { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score < rhs.score }
                if rolePriority(lhs.entry.role) != rolePriority(rhs.entry.role) {
                    return rolePriority(lhs.entry.role) < rolePriority(rhs.entry.role)
                }
                return lhs.offset > rhs.offset
            }?.entry

        var byGroup: [Group: [(offset: Int, entry: MediaEntry, score: Int)]] = [:]
        for item in scored where item.entry != top {
            byGroup[Group(role: item.entry.role), default: []].append(item)
        }
        let sections = Group.allCases.compactMap { group -> Section? in
            guard let items = byGroup[group], !items.isEmpty else { return nil }
            let ordered = items.sorted { $0.score != $1.score ? $0.score > $1.score : $0.offset < $1.offset }
            return Section(group: group, entries: ordered.map(\.entry))
        }
        return SearchLayout(topResult: top, sections: sections)
    }

    /// What a result is, then who it is by: "Album · Cinco Paul". A mixed list
    /// with no type on each row was the "messy" half of the report.
    ///
    /// An artist's own subtitle is dropped. Navidrome counts only albums an
    /// artist is the *album* artist of, so a cast credited on every track read
    /// "0 albums" in the developer's search, which says the artist is empty
    /// when it is not.
    public static func detail(for entry: MediaEntry) -> String {
        let type = typeLabel(for: entry.role)
        switch entry.role {
        case .artist, .author, .series, .playlist, .genre:
            return type
        default:
            guard let subtitle = entry.subtitle, !subtitle.isEmpty else { return type }
            return "\(type) · \(subtitle)"
        }
    }

    public static func typeLabel(for role: MediaEntry.Role) -> String {
        switch role {
        case .artist: CoreStrings.text("Artist")
        case .album: CoreStrings.text("Album")
        case .track: CoreStrings.text("Song")
        case .playlist: CoreStrings.text("Playlist")
        case .book: CoreStrings.text("Book")
        case .author: CoreStrings.text("Author")
        case .series: CoreStrings.text("Series")
        case .genre: CoreStrings.text("Genre")
        case .podcast: CoreStrings.text("Show")
        case .episode: CoreStrings.text("Episode")
        }
    }

    // MARK: - Matching

    enum MatchScore: Int {
        case none = 0
        case contains = 40
        case wordPrefix = 60
        case prefix = 80
        case exact = 100
    }

    /// How well a title answers a query, ignoring case, accents and
    /// punctuation, so "Schmigadoon" finds "Schmigadoon!" exactly.
    static func score(_ title: String, _ needle: String) -> Int {
        guard !needle.isEmpty else { return MatchScore.none.rawValue }
        let haystack = normalised(title)
        if haystack == needle { return MatchScore.exact.rawValue }
        if haystack.hasPrefix(needle) { return MatchScore.prefix.rawValue }
        if haystack.split(separator: " ").contains(where: { $0.hasPrefix(needle) }) {
            return MatchScore.wordPrefix.rawValue
        }
        return haystack.contains(needle) ? MatchScore.contains.rawValue : MatchScore.none.rawValue
    }

    /// Between two equally good matches, the one that opens onto more: an
    /// artist or an album before one of its songs.
    static func rolePriority(_ role: MediaEntry.Role) -> Int {
        switch role {
        case .artist, .author: 4
        case .album, .book, .podcast, .series, .genre: 3
        case .playlist: 2
        case .track, .episode: 1
        }
    }

    static func normalised(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        let kept = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }
}

extension SearchLayout {
    /// The layout with a further page of results added at the end of their
    /// groups, best first among themselves.
    ///
    /// **Not `arrange` over everything.** That ranks the whole group again, so
    /// a strong match on the second page would land among rows already read,
    /// and the row under the listener's finger would move as they reached for
    /// the next. What was shown stays where it was. A result already shown,
    /// the top one included, is not shown twice.
    public func appending(_ entries: [MediaEntry], query: String) -> SearchLayout {
        var seen = Set(sections.flatMap { $0.entries.map(\.id) })
        if let topResult { seen.insert(topResult.id) }
        let fresh = entries.filter { seen.insert($0.id).inserted }
        guard !fresh.isEmpty else { return self }

        // Best first, the server's order breaking ties, as `arrange` ranks.
        let needle = Self.normalised(query)
        let ranked = fresh.enumerated()
            .map { (offset: $0.offset, entry: $0.element, score: Self.score($0.element.title, needle)) }
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.offset < $1.offset }
            .map(\.entry)
        let byGroup = Dictionary(grouping: ranked) { Group(role: $0.role) }
        let merged = Group.allCases.compactMap { group -> Section? in
            let existing = sections.first { $0.group == group }?.entries ?? []
            let all = existing + (byGroup[group] ?? [])
            return all.isEmpty ? nil : Section(group: group, entries: all)
        }
        return SearchLayout(topResult: topResult, sections: merged)
    }

    /// The layout with one entry swapped for a changed copy of itself (a
    /// favourite toggled), everything else exactly where it was.
    public func replacing(_ entry: MediaEntry) -> SearchLayout {
        SearchLayout(
            topResult: topResult?.id == entry.id ? entry : topResult,
            sections: sections.map { section in
                Section(group: section.group, entries: section.entries.map { $0.id == entry.id ? entry : $0 })
            }
        )
    }

    /// What a tapped result plays with: the songs (or episodes) shown with it,
    /// in the order shown, so the next track is the next row. Its own group
    /// rather than every result, because rolling from a track into an
    /// audiobook is not what anyone meant. Empty for a result in no group
    /// (the top result), which `AppServices.play(_:within:)` plays on its own.
    public func playQueue(for entry: MediaEntry) -> [MediaEntry] {
        let group = Group(role: entry.role)
        return sections.first { $0.group == group }?.entries ?? []
    }
}
