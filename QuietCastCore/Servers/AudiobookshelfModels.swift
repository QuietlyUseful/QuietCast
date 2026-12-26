import Foundation

/// Audiobookshelf's library-item shape.
///
/// Modelled loosely on purpose. ABS returns a large object with fields that vary
/// by media type and server version, and decoding is deliberately tolerant:
/// anything not needed to browse or play is ignored, so a server upgrade that
/// adds or moves a field does not break the app.
public struct ABSLibraryItem: Decodable, Sendable {
    public let id: String
    public let mediaType: String?
    /// Which library it is in: not always the one the Library tab shows.
    public let libraryId: String?
    public let media: Media?
    public let numFiles: Int?
    /// The server's own verdict that the files behind this item have gone.
    public let isMissing: Bool?
    /// The server's own verdict that this item could not be read.
    public let isInvalid: Bool?

    public struct Media: Decodable, Sendable {
        public let metadata: Metadata?
        public let coverPath: String?
        public let duration: TimeInterval?
        public let numTracks: Int?
        /// **The field that separates an audiobook from an e-book.**
        ///
        /// An Audiobookshelf book library is not required to hold audio: the
        /// same library type stores EPUBs, and a great many real libraries do
        /// both. An e-book arrives here as an ordinary `book` item with
        /// `numAudioFiles: 0`, `numTracks: 0` and `duration: 0` — nothing in
        /// the item's *type* says it cannot be played. Absent on a podcast
        /// item, where the audio belongs to the episodes rather than the show,
        /// which is why `hasPlayableAudio(kind:)` answers per kind.
        public let numAudioFiles: Int?
        public let numChapters: Int?
        /// Present on an expanded book item.
        ///
        /// The same marks the play session returns, which is the point: a screen
        /// that only wants to *list* chapters can read them here instead of
        /// opening a play session it is not going to play. A session is a record
        /// on the server, and creating one every time someone looks at a book
        /// would fill their listening history with sessions of zero seconds.
        public let chapters: [ABSChapter]?
        /// Present on podcast libraries only.
        public let episodes: [ABSPodcastEpisode]?
        /// An expanded book's files, the same list a play session returns,
        /// which is what lets a download read them without opening one (C2).
        public let tracks: [ABSPlaybackSession.AudioTrack]?
    }

    public struct Metadata: Decodable, Sendable {
        public let title: String?
        public let subtitle: String?
        public let authorName: String?
        public let narratorName: String?
        public let seriesName: String?
        /// Each series the book is in. An expanded item sends a list, and a
        /// listing filtered by series a single object, which is not needed
        /// here and must not fail the decode.
        public let series: Series?

        public struct Series: Decodable, Sendable {
            public struct Entry: Decodable, Sendable { public let id: String }
            public let entries: [Entry]
            public init(from decoder: any Decoder) {
                let container = try? decoder.singleValueContainer()
                entries = (try? container?.decode([Entry].self)) ?? []
            }
        }
        public let publishedYear: String?
        /// Podcasts use `author` where books use `authorName`.
        public let author: String?
        public let description: String?
    }

    /// Whether QuietCast could play anything from this item at all.
    ///
    /// QuietCast is an audio player and has no reader, so an EPUB listed beside
    /// the audiobooks is a row that opens onto nothing — the same shape as the
    /// episode with no library item behind it that `browseRecentEpisodes`
    /// already drops, and for the same reason. Six of them sit in the E-Books
    /// library of the very Audiobookshelf demo instance the App Review notes
    /// send a reviewer to, so this is on the path of the first person to open
    /// the app who does not already own it.
    ///
    /// **Only ever `false` on positive evidence.** A field the server did not
    /// send is not a claim that there is no audio: Audiobookshelf's item shape
    /// varies by media type and by version, and hiding a real audiobook because
    /// a minified response left `numAudioFiles` out would be a far worse fault
    /// than showing an e-book. Every `guard`/`if let` below therefore falls
    /// through to `true`.
    ///
    /// - Parameter kind: a podcast show carries no audio of its own — its
    ///   episodes do — so none of the count fields below is present on one, and
    ///   a show with no episodes yet is still a legitimate thing to browse.
    public func hasPlayableAudio(kind: MediaKind) -> Bool {
        if isMissing == true || isInvalid == true { return false }
        guard kind != .podcast, let media else { return true }
        if let files = media.numAudioFiles { return files > 0 }
        // Older servers, and some collapsed responses, omit `numAudioFiles`.
        // A book with no tracks *and* no duration has nothing to play; either
        // one being positive is enough to keep it.
        if let tracks = media.numTracks { return tracks > 0 || (media.duration ?? 0) > 0 }
        return true
    }

    public var title: String {
        media?.metadata?.title ?? CoreStrings.text("Untitled")
    }

    /// Author for a book, publisher for a podcast.
    public var subtitle: String? {
        media?.metadata?.authorName ?? media?.metadata?.author
    }

    /// Sanitised: a server's seconds are not taken on trust (HS1).
    public var duration: TimeInterval? { ServerSeconds.sanitised(media?.duration) }

    /// What to show during playback — the item's own title/subtitle for a
    /// book, or one episode's own title (with the show as subtitle) when an
    /// episode id is given. A play session only ever carries the *show's*
    /// item id — the episode lives in `MediaID.subID` — so without this every
    /// episode of the same show reported identically, both in Now Playing and
    /// in what a download remembered itself as.
    public func playbackTitle(episodeID: String?) -> (title: String, subtitle: String?) {
        guard let episodeID, let episode = media?.episodes?.first(where: { $0.id == episodeID }) else {
            return (title, subtitle)
        }
        return (episode.title ?? title, title)
    }
}

public struct ABSPodcastEpisode: Decodable, Sendable {
    public let id: String
    public let title: String?
    public let subtitle: String?
    public let publishedAt: Double?
    public let audioFile: AudioFile?
    /// The episode's own chapter marks, when the publisher supplied them.
    ///
    /// The sibling of `Media.chapters`, and here for the same reason: a play
    /// session returns these too, and a session is a record on the listener's
    /// server. Absent from an older Audiobookshelf and from an episode whose
    /// file carries no marks, which decodes to `nil` and reads as "none" — the
    /// answer this field replaced when it did not exist.
    public let chapters: [ABSChapter]?
    /// An expanded episode's file, as a play session would list it (C2).
    public let audioTrack: ABSPlaybackSession.AudioTrack?

    public struct AudioFile: Decodable, Sendable {
        public let duration: TimeInterval?
    }

    public var duration: TimeInterval? { ServerSeconds.sanitised(audioFile?.duration) }

    /// When it was published, for the line under an episode title.
    ///
    /// A date is what tells you whether you have heard an episode; the show's
    /// name is already the screen you are looking at.
    ///
    /// **The date, and deliberately not a rendered "2 hr ago".** There was a
    /// `publishedDescription` here that formatted one against `Date()` at the
    /// moment of the fetch, and `browsePodcastEpisodes` put it in the entry's
    /// `subtitle` — where a cache, a download manifest and a Downloads group
    /// title all outlive the clock it was measured against. Formatting belongs
    /// where the pixels are (`Date.relativeDescription`); this type carries
    /// the fact.
    public var publishedDate: Date? {
        guard let publishedAt else { return nil }
        return Date(timeIntervalSince1970: publishedAt / 1_000)
    }
}

/// `GET /api/libraries/{id}/authors` — unpaged.
///
/// The endpoint returns every author in one response, so the page the caller
/// asked for is applied on this side.
public struct ABSAuthorsResponse: Decodable, Sendable {
    public let authors: [Author]

    public struct Author: Decodable, Sendable {
        public let id: String
        public let name: String?
        public let numBooks: Int?
        /// Where the server keeps a portrait, or nil when it has none. Only its
        /// presence is used: the image itself is fetched by author id.
        public let imagePath: String?

        public var displayName: String {
            let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? CoreStrings.text("Unknown author") : trimmed
        }
    }
}

/// `GET /api/libraries/{id}/series` — paged.
///
/// `books` gives the count and the series' cover. Audiobookshelf 2.36 inlines
/// each book whole and in reading order (checked on `audiobooks.dev`,
/// 2026-09-27); nothing here depends on more than an id per book, and a book
/// without `media` still counts.
public struct ABSSeriesResponse: Decodable, Sendable {
    public let results: [Series]
    public let total: Int?

    public struct Series: Decodable, Sendable {
        public let id: String
        public let name: String?
        public let books: [ABSLibraryItem]?

        public var displayName: String {
            let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? CoreStrings.text("Untitled series") : trimmed
        }
    }

    public func hasMore(loadedSoFar: Int) -> Bool {
        guard let total else { return !results.isEmpty }
        return loadedSoFar < total
    }
}

/// `GET /api/libraries/{id}/recent-episodes` — paged.
///
/// The one endpoint that answers "what is new across everything I subscribe
/// to". Doing it client-side costs a request per show, which is what the Home
/// shelf has to do and why it caps how many shows it consults.
public struct ABSRecentEpisodesResponse: Decodable, Sendable {
    public let episodes: [Episode]
    public let total: Int?

    public struct Episode: Decodable, Sendable {
        public let id: String
        public let libraryItemId: String?
        public let title: String?
        public let publishedAt: Double?
        public let audioFile: ABSPodcastEpisode.AudioFile?
        /// Servers have moved this around between versions, so both shapes the
        /// show's title has appeared under are accepted.
        public let podcast: Podcast?
        public let libraryItem: ABSLibraryItem?

        public struct Podcast: Decodable, Sendable {
            public let metadata: Metadata?
            public struct Metadata: Decodable, Sendable {
                public let title: String?
            }
        }

        public var duration: TimeInterval? { audioFile?.duration }

        public var showTitle: String? {
            podcast?.metadata?.title ?? libraryItem?.media?.metadata?.title
        }

        public var publishedDate: Date? {
            guard let publishedAt else { return nil }
            return Date(timeIntervalSince1970: publishedAt / 1_000)
        }
    }

    /// Whether a further page exists.
    ///
    /// The server sends `page` and `limit` here but no `total`, so the only
    /// sign of the end is a page shorter than the one asked for. Treating any
    /// non-empty page as "more to come" asked for the same page again: the
    /// server pages by number, and the next offset rounded down to page 0.
    public func hasMore(loadedSoFar: Int, pageSize: Int) -> Bool {
        guard let total else { return pageSize > 0 && episodes.count >= pageSize }
        return loadedSoFar < total
    }
}

/// `GET /api/libraries/{id}/items` — paged.
public struct ABSLibraryItemsResponse: Decodable, Sendable {
    public let results: [ABSLibraryItem]
    public let total: Int?
    public let page: Int?
    public let limit: Int?

    /// The server pages by page number, not offset, so the caller has to know
    /// whether a further page exists rather than inferring it from a count.
    public func hasMore(loadedSoFar: Int) -> Bool {
        guard let total else { return !results.isEmpty }
        return loadedSoFar < total
    }
}

/// `POST /api/items/{id}/play` — a play session.
///
/// This is the response the whole `Timeline` abstraction was designed around: a
/// book arrives as N audio tracks, each with its own `startOffset` into the
/// book, which maps onto `Timeline.Part.startOffset` exactly.
public struct ABSPlaybackSession: Decodable, Sendable {
    public let id: String?
    public let libraryItemId: String?
    public let mediaType: String?
    public let duration: TimeInterval?
    public let currentTime: TimeInterval?
    public let audioTracks: [AudioTrack]
    public let chapters: [ABSChapter]?
    /// A book's authors, by id, from `mediaMetadata.authors`: the one place
    /// a book's authors come with ids, because the library listing gives only
    /// `authorName`. Empty for a podcast, whose metadata names an author with
    /// no id, and whenever the block is missing or not in the expected shape:
    /// read leniently, because nothing about it may stop a book playing.
    public let authorIDs: [String]

    private struct MediaMetadata: Decodable {
        struct Author: Decodable { let id: String }
        let authors: [Author]?
    }

    public struct AudioTrack: Decodable, Sendable {
        public let index: Int?
        public let startOffset: TimeInterval?
        public let duration: TimeInterval?
        public let title: String?
        /// A server-relative path, not an absolute URL.
        public let contentUrl: String?
        public let mimeType: String?
    }

    private enum CodingKeys: String, CodingKey {
        case id, libraryItemId, mediaType, duration, currentTime, audioTracks, chapters, mediaMetadata
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id)
        libraryItemId = try container.decodeIfPresent(String.self, forKey: .libraryItemId)
        mediaType = try container.decodeIfPresent(String.self, forKey: .mediaType)
        duration = try container.decodeIfPresent(TimeInterval.self, forKey: .duration)
        currentTime = try container.decodeIfPresent(TimeInterval.self, forKey: .currentTime)
        audioTracks = try container.decodeIfPresent([AudioTrack].self, forKey: .audioTracks) ?? []
        chapters = try container.decodeIfPresent([ABSChapter].self, forKey: .chapters)
        let metadata = try? container.decodeIfPresent(MediaMetadata.self, forKey: .mediaMetadata)
        authorIDs = metadata?.authors?.map(\.id) ?? []
    }
}

public struct ABSChapter: Decodable, Sendable {
    public let id: Int?
    public let start: TimeInterval
    public let end: TimeInterval
    public let title: String?

    private enum CodingKeys: String, CodingKey { case id, start, end, title }

    /// Read leniently (pre-submission hardening HS5): one chapter missing
    /// `end`, or with a string id, made the whole play session fail to decode,
    /// and a book with chapters could not be played at all. A mark that is
    /// not usable is now dropped by `domainChapters` instead.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try? container.decodeIfPresent(Int.self, forKey: .id)
        start = (try? container.decodeIfPresent(TimeInterval.self, forKey: .start)) ?? -1
        end = (try? container.decodeIfPresent(TimeInterval.self, forKey: .end)) ?? -1
        title = try? container.decodeIfPresent(String.self, forKey: .title)
    }

    public init(id: Int?, start: TimeInterval, end: TimeInterval, title: String?) {
        self.id = id
        self.start = start
        self.end = end
        self.title = title
    }
}

public extension Array where Element == ABSChapter {
    /// Audiobookshelf's chapter marks as the domain's.
    ///
    /// One implementation, because the same marks arrive by two routes: with a
    /// play session when something is about to be played, and on the expanded
    /// item when a screen only wants to list them. Two copies of this would be
    /// two chances for the numbering to disagree between the book's page and the
    /// chapter list inside the player.
    ///
    /// **Normalised here, because the server's list is taken on trust
    /// everywhere after it.** Measured with a staged list
    /// (`HostileChapterTests`): an unsorted list sent "next chapter" to
    /// whichever later mark came first in it, since `chapter(after:)` takes the
    /// first match; a repeated id silently dropped a row from the chapter list,
    /// which is keyed on it (the `ForEach` trap in CLAUDE.md); and a mark that
    /// ends before it starts, or before the book does, is not a chapter.
    ///
    /// So: sorted by start, only marks with a positive length that end after
    /// zero, and numbered by position. The server's own id is not kept. It was
    /// only ever used to key the list, and position is unique by construction
    /// where the server's id was not.
    var domainChapters: [Chapter] {
        filter {
            $0.end > $0.start && $0.end > 0
                && ServerSeconds.sanitised($0.end) != nil && $0.start.isFinite
        }
            .sorted { $0.start < $1.start }
            .enumerated()
            .map { index, chapter in
                Chapter(
                    id: index,
                    // ABS omits a title on plenty of books.
                    title: chapter.title ?? CoreStrings.text("Chapter \(index + 1)"),
                    start: Swift.max(0, chapter.start),
                    end: chapter.end
                )
            }
    }
}

/// `GET /api/me/progress/{itemId}`.
public struct ABSMediaProgress: Decodable, Sendable {
    public let libraryItemId: String?
    public let episodeId: String?
    public let currentTime: TimeInterval?
    public let duration: TimeInterval?
    public let progress: Double?
    public let isFinished: Bool?
    public let lastUpdate: Double?

    /// ABS reports `lastUpdate` in milliseconds since the epoch.
    public var updatedAt: Date {
        guard let lastUpdate else { return .distantPast }
        return Date(timeIntervalSince1970: lastUpdate / 1_000)
    }
}

public extension ABSPlaybackSession {

    /// Turns a play session into a `Timeline`.
    ///
    /// Tracks are ordered by `startOffset` and their offsets are used as given
    /// rather than recomputed, because ABS is the authority on where each file
    /// sits within the book. Tracks with no usable duration are dropped: a
    /// zero-length part cannot be played and would only confuse the cursor.
    func timeline(resolvingURL: (String) -> URL?) -> Timeline {
        Self.timeline(of: audioTracks, resolvingURL: resolvingURL)
    }

    /// The same, from a track list read anywhere: a session's, or an
    /// expanded item's.
    static func timeline(of tracks: [AudioTrack], resolvingURL: (String) -> URL?) -> Timeline {
        let usable = tracks
            .compactMap { track -> (TimeInterval, TimeInterval, URL)? in
                // Every number checked, and the sum too: two finite offsets
                // near the top of a double add up to infinity, which then
                // reached a JSON body (HS2).
                guard let path = track.contentUrl,
                      let duration = ServerSeconds.sanitised(track.duration), duration > 0,
                      let start = ServerSeconds.sanitised(track.startOffset ?? 0),
                      ServerSeconds.sanitised(start + duration) != nil,
                      let url = resolvingURL(path)
                else { return nil }
                return (start, duration, url)
            }
            .sorted { $0.0 < $1.0 }

        return Timeline(
            parts: usable.enumerated().map { index, entry in
                Timeline.Part(
                    index: index,
                    startOffset: entry.0,
                    duration: entry.1,
                    source: .remote(entry.2)
                )
            }
        )
    }

    var domainChapters: [Chapter] { (chapters ?? []).domainChapters }
}

/// `GET /api/libraries/{id}/search`.
public struct ABSSearchResponse: Decodable, Sendable {
    public let libraryItems: [ABSLibraryItem]

    private enum CodingKeys: String, CodingKey {
        case book, podcast, libraryItems
    }

    private struct Match: Decodable {
        let libraryItem: ABSLibraryItem?
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Results arrive grouped by media type, each wrapping the item in a
        // match object alongside the field that matched.
        let books = try container.decodeIfPresent([Match].self, forKey: .book) ?? []
        let podcasts = try container.decodeIfPresent([Match].self, forKey: .podcast) ?? []
        let direct = try container.decodeIfPresent([ABSLibraryItem].self, forKey: .libraryItems) ?? []
        libraryItems = books.compactMap(\.libraryItem) + podcasts.compactMap(\.libraryItem) + direct
    }
}
