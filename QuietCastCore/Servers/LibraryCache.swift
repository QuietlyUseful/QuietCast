import Foundation

/// On-disk cache of browse results.
///
/// The plan called for SwiftData here. This is a file-backed `Codable` store
/// instead, for three reasons:
///
/// 1. The data is **page-shaped**, not relational — a list of `MediaEntry` per
///    browse target. Nothing queries across it, so SwiftData's predicate and
///    relationship machinery would buy nothing.
/// 2. It lives in `QuietCastCore`, so `swift test` can exercise it. The
///    SwiftData container is in the app target, where the fast test loop cannot
///    reach — the same trap that hid the two `ServerStore` bugs.
/// 3. The existing schema is entirely RSS-era models that are due for deletion.
///
/// The plan's actual requirement — "a cache, not a source of truth; on
/// incompatible change, drop and re-sync" — is met either way, and is why a
/// version mismatch here simply discards the file.
///
/// Phases 6 and 7 still want real persistence: the sync outbox and download
/// manifests are local state that must survive, and those are exactly the cases
/// where losing data matters. This is not that.
public actor LibraryCache {

    /// Bump when `MediaEntry` or `Entry` changes shape. A mismatch drops the
    /// cache rather than attempting migration, which is safe precisely because
    /// everything here can be re-fetched.
    private static let formatVersion = 3

    private struct Entry: Codable {
        let version: Int
        let storedAt: Date
        let entries: [MediaEntry]
        let hasMore: Bool
        let totalCount: Int?
        /// See `BrowsePage.consumedCount`. Stored rather than recomputed,
        /// because a page served from here is the starting point the next
        /// page's offset is counted from, and `entries.count` is the wrong
        /// number whenever the adapter filtered something out.
        let consumedCount: Int
        /// The language the page's text was written in. Optional, so a file
        /// from before this field decodes rather than being discarded; it
        /// reads as "unknown", which is stale.
        let language: String?
    }

    public struct CachedPage: Sendable {
        public let entries: [MediaEntry]
        public let hasMore: Bool
        public let storedAt: Date
        /// See `BrowsePage.consumedCount`.
        public let consumedCount: Int
        /// The language its text was written in, where that is known.
        public let language: String?

        /// Whether this is old enough to be worth refreshing. Callers should
        /// still show it while the refresh runs — stale content beats a spinner.
        ///
        /// **Or written in another language.** An adapter writes a row's
        /// count ("3 albums") in the reader's language at the moment it
        /// fetches, and that string is what gets stored. A phone switched to
        /// German went on reading "3 albums" for the rest of the hour, beside
        /// playlists that had already refreshed into "12 Titel". The same
        /// shape as the relative date in CLAUDE.md: text rendered against
        /// something that can change must not outlive it. A page in the wrong
        /// language is therefore stale at once, which costs one background
        /// request per page after a language change and nothing otherwise.
        public func isStale(
            after interval: TimeInterval,
            now: Date = Date(),
            language current: String = CoreStrings.language
        ) -> Bool {
            language != current || now.timeIntervalSince(storedAt) > interval
        }
    }

    /// How long a browse result is considered fresh.
    ///
    /// A self-hosted library changes when its owner adds files, which is rare
    /// compared with how often they open the app. An hour keeps the app instant
    /// without showing yesterday's library.
    public static let defaultStaleness: TimeInterval = 3_600

    /// How long a page whose membership is **derived** stays fresh.
    ///
    /// `defaultStaleness` rests on a library changing only when its owner adds
    /// files. That holds for artists, albums and authors. It does not hold for
    /// anything whose contents are computed:
    ///
    /// - a Navidrome **smart playlist** is a saved query re-run against the
    ///   library, so it gains and loses tracks with no action by the listener,
    ///   and the count on its row is whatever the server last evaluated;
    /// - **Recently played**, **In progress** and **Favourites** change as a
    ///   direct result of the listener using the app, which makes an hour of
    ///   staleness a shelf that disagrees with what they just did;
    /// - **Recently added** is the one shelf whose entire purpose is to be new.
    ///
    /// Cheap, because a cached page is still shown while the refresh runs — the
    /// cost of a shorter window is one background request, not a spinner.
    public static let derivedStaleness: TimeInterval = 120

    /// The freshness window that applies to one browse target.
    public static func staleness(for target: BrowseRequest.Target) -> TimeInterval {
        // Every playlist is already on the short window; the Favourite
        // songs page (`NavidromeServer.favouriteSongsID`) is one of them.
        switch target {
        case .playlists, .playlist,
             .recentlyAdded, .recentlyPlayed, .favourites, .inProgress,
             .latestEpisodes:
            derivedStaleness
        case .libraryRoot, .artists, .artist, .album, .podcast,
             .authors, .author, .series, .seriesBooks, .genres, .genre:
            defaultStaleness
        }
    }

    private let directory: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.directory = base.appending(path: "QuietCast/LibraryCache", directoryHint: .isDirectory)
        }
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    // MARK: - Reading and writing

    public func page(forKey key: String) -> CachedPage? {
        let url = fileURL(for: key)
        guard let data = try? Data(contentsOf: url) else { return nil }

        guard let entry = try? decoder.decode(Entry.self, from: data), entry.version == Self.formatVersion else {
            // Wrong shape or unreadable. Discard rather than keep something we
            // cannot interpret.
            try? FileManager.default.removeItem(at: url)
            return nil
        }

        return CachedPage(
            entries: entry.entries,
            hasMore: entry.hasMore,
            storedAt: entry.storedAt,
            consumedCount: entry.consumedCount,
            language: entry.language
        )
    }

    public func store(
        _ page: BrowsePage,
        forKey key: String,
        now: Date = Date(),
        language: String = CoreStrings.language
    ) {
        let entry = Entry(
            version: Self.formatVersion,
            storedAt: now,
            entries: page.entries,
            hasMore: page.hasMore,
            totalCount: page.totalCount,
            consumedCount: page.consumedCount,
            language: language
        )
        do {
            try encoder.encode(entry).write(to: fileURL(for: key), options: .atomic)
        } catch {
            // A cache write failing is not worth surfacing — the app works
            // without it, just more slowly.
            ServerLog.library.debug(
                "Cache write failed for \(key, privacy: .public): \(LogSafe.describe(error), privacy: .public)"
            )
        }
    }

    /// Drops one page, for when a mutation makes it wrong rather than merely
    /// stale — adding a track to a playlist, say, where waiting out
    /// `defaultStaleness` would show its old track count for up to an hour.
    public func remove(forKey key: String) {
        try? FileManager.default.removeItem(at: fileURL(for: key))
    }

    public func removeAll() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// What the cached pages take up, for the Settings row that offers to drop
    /// them.
    ///
    /// Reported rather than assumed small: a library of tens of thousands of
    /// tracks caches a lot of `MediaEntry`, and a number a listener can see is
    /// the difference between an action they can judge and one they have to
    /// trust.
    public func bytesOnDisk() -> Int64 {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }

        return files.reduce(into: Int64(0)) { total, file in
            let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize
            total += Int64(size ?? 0)
        }
    }

    /// How many pages are held. Zero is the honest reason to disable the button
    /// rather than leave it offering to clear nothing.
    public func pageCount() -> Int {
        (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
            .count ?? 0
    }

    /// Drops everything belonging to one server, for when it is disconnected.
    public func removeAll(forServer serverID: UUID) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return }

        let prefix = Self.sanitise(serverID.uuidString)
        for file in files where file.lastPathComponent.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: - Keys

    /// A stable, filesystem-safe key for one browse target on one server.
    /// - Parameter sort: part of the key, because the same target under two
    ///   orderings is two different pages. Left out, switching from Newest to
    ///   Title would be served the previous ordering's cached results and look
    ///   as though the sort had not applied — then apply on the next launch.
    ///   `nil` for callers with no ordering to vary, which keeps their keys the
    ///   shape they already are on disk.
    public nonisolated static func key(
        serverID: UUID,
        target: BrowseRequest.Target,
        sort: LibrarySort? = nil
    ) -> String {
        let base = "\(sanitise(serverID.uuidString))-\(sanitise(describe(target)))"
        guard let sort, sort != .recentlyAdded else { return base }
        return "\(base)-\(sanitise(sort.rawValue))"
    }

    private nonisolated static func describe(_ target: BrowseRequest.Target) -> String {
        switch target {
        case let .libraryRoot(libraryID): "root_\(libraryID)"
        case .artists: "artists"
        case let .artist(id): "artist_\(id)"
        case let .album(id): "album_\(id)"
        case .playlists: "playlists"
        case let .playlist(id): "playlist_\(id)"
        case let .recentlyAdded(kind): "recent_\(kind.rawValue)"
        case let .recentlyPlayed(kind): "played_\(kind.rawValue)"
        case let .favourites(kind): "fav_\(kind.rawValue)"
        case let .inProgress(kind): "progress_\(kind.rawValue)"
        case let .podcast(id): "podcast_\(id)"
        case .authors: "authors"
        case let .author(id): "author_\(id)"
        case .series: "series"
        case let .seriesBooks(id): "series_\(id)"
        case .latestEpisodes: "latest_episodes"
        case .genres: "genres"
        case let .genre(name): "genre_\(name)"
        }
    }

    /// Server IDs are opaque strings we do not control, so anything that is not
    /// plainly safe in a filename is replaced. A hash suffix keeps two values
    /// that sanitise to the same string from colliding.
    private nonisolated static func sanitise(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = String(value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        let needsHash = cleaned != value || cleaned.count > 64
        guard needsHash else { return cleaned }
        // `StableHash`, not `hashValue`: these keys name files that outlive the
        // launch that wrote them. The standard hash is seeded per process, so
        // any ID needing a suffix — anything with a character outside the safe
        // set, which now includes the base64 in an author or series filter — got
        // a different filename every launch: the cache never hit, and each
        // launch left another orphan behind.
        return "\(cleaned.prefix(64))_\(StableHash.of(value))"
    }

    private func fileURL(for key: String) -> URL {
        directory.appending(path: "\(key).json")
    }
}
