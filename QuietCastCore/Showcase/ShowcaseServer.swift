#if DEBUG
import Foundation

/// A server that answers from `ShowcaseLibrary`, with no network.
///
/// One instance stands in for Navidrome and serves the music; another stands
/// in for Audiobookshelf and serves the books and the podcasts. Everything
/// above this (the stores, the screens, the player) is the real app, asked
/// the questions it always asks. Only the answers are made up.
actor ShowcaseServer: MediaServer {

    nonisolated let descriptor: ServerDescriptor
    private var favouriteAlbums: Set<String>
    private var favouriteTracks: Set<String>
    private var savedBookmarks: [Bookmark] = []

    init(descriptor: ServerDescriptor) {
        self.descriptor = descriptor
        favouriteAlbums = Set(ShowcaseLibrary.albums.filter(\.isFavourite).map(\.id))
        favouriteTracks = Set(ShowcaseLibrary.favouriteTracks.map { "\($0.album)/\($0.index)" })
    }

    private var servesMusic: Bool { descriptor.kind == .navidrome }

    var capabilities: ServerCapabilities {
        get async {
            servesMusic
                ? .navidrome(serverType: "navidrome", protocolVersion: "1.16.1")
                // An admin, so Add a podcast can be photographed: the public
                // demo account is not one. Never one who can remove a show.
                : .audiobookshelf(canAddPodcasts: true)
        }
    }

    var persistableCredential: ServerCredential {
        get async throws { .password("showcase") }
    }

    func authenticate() async throws {}

    func libraries() async throws -> [RemoteLibrary] {
        if servesMusic {
            return [RemoteLibrary(id: "music", name: "Music", kind: .music, itemCount: ShowcaseLibrary.albums.count)]
        }
        return [
            RemoteLibrary(id: "books", name: "Audiobooks", kind: .audiobook, itemCount: ShowcaseLibrary.books.count),
            RemoteLibrary(id: "shows", name: "Podcasts", kind: .podcast, itemCount: ShowcaseLibrary.shows.count)
        ]
    }

    // MARK: - Ids

    private func id(_ kind: MediaKind, _ remoteID: String, _ subID: String? = nil) -> MediaID {
        MediaID(serverID: descriptor.id, kind: kind, remoteID: remoteID, subID: subID)
    }

    // MARK: - Music entries

    private func entry(for album: ShowcaseLibrary.Album) -> MediaEntry {
        MediaEntry(
            id: id(.music, album.id),
            role: .album,
            title: album.title,
            subtitle: album.artist,
            artwork: .remote(id(.music, album.id)),
            duration: album.tracks.reduce(0) { $0 + $1.seconds },
            childCount: album.tracks.count,
            isFavourite: favouriteAlbums.contains(album.id),
            parentID: album.artistID
        )
    }

    private func trackID(_ album: ShowcaseLibrary.Album, _ index: Int) -> String { "\(album.id)/\(index)" }

    private func entry(forTrack index: Int, of album: ShowcaseLibrary.Album, ordinal: Int? = nil) -> MediaEntry {
        let track = album.tracks[index]
        let key = trackID(album, index)
        var entry = MediaEntry(
            id: id(.music, key),
            role: .track,
            title: track.title,
            subtitle: album.artist,
            artwork: .remote(id(.music, album.id)),
            duration: track.seconds,
            ordinal: ordinal ?? index + 1,
            isFavourite: favouriteTracks.contains(key),
            parentID: album.artistID,
            quality: album.quality
        )
        entry.album = album.title
        entry.albumID = album.id
        return entry
    }

    private var artists: [MediaEntry] {
        ShowcaseLibrary.albums.map { album in
            let count = ShowcaseLibrary.albums.filter { $0.artistID == album.artistID }.count
            return MediaEntry(
                id: id(.music, album.artistID),
                role: .artist,
                title: album.artist,
                subtitle: CoreStrings.text("\(count) albums"),
                artwork: .remote(id(.music, album.artistID)),
                childCount: count
            )
        }
        .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    private func entry(for playlist: ShowcaseLibrary.Playlist) -> MediaEntry {
        MediaEntry(
            id: id(.music, playlist.id),
            role: .playlist,
            title: playlist.title,
            subtitle: CoreStrings.text("\(playlist.tracks.count) tracks"),
            artwork: .remote(id(.music, playlist.id)),
            childCount: playlist.tracks.count
        )
    }

    private func album(_ albumID: String) -> ShowcaseLibrary.Album? {
        ShowcaseLibrary.albums.first { $0.id == albumID }
    }

    /// `al-1/3` to its album and position.
    private func track(_ key: String) -> (album: ShowcaseLibrary.Album, index: Int)? {
        let pieces = key.split(separator: "/")
        guard pieces.count == 2, let index = Int(pieces[1]), let album = album(String(pieces[0])),
              album.tracks.indices.contains(index) else { return nil }
        return (album, index)
    }

    // MARK: - Book entries

    private func entry(for book: ShowcaseLibrary.Book) -> MediaEntry {
        MediaEntry(
            id: id(.audiobook, book.id),
            role: .book,
            title: book.title,
            subtitle: book.author,
            artwork: .remote(id(.audiobook, book.id)),
            duration: length(of: book),
            ordinal: book.series?.sequence,
            parentID: book.authorID
        )
    }

    private var authors: [MediaEntry] {
        var seen: Set<String> = []
        return ShowcaseLibrary.books.compactMap { book in
            guard seen.insert(book.authorID).inserted else { return nil }
            let count = ShowcaseLibrary.books.filter { $0.authorID == book.authorID }.count
            return MediaEntry(
                id: id(.audiobook, book.authorID),
                role: .author,
                title: book.author,
                subtitle: CoreStrings.text("\(count) books"),
                artwork: .remote(id(.audiobook, book.authorID)),
                childCount: count
            )
        }
        .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    private var series: [MediaEntry] {
        var seen: Set<String> = []
        return ShowcaseLibrary.books.compactMap { book in
            guard let series = book.series, seen.insert(series.id).inserted else { return nil }
            let books = ShowcaseLibrary.books.filter { $0.series?.id == series.id }
            return MediaEntry(
                id: id(.audiobook, series.id),
                role: .series,
                title: series.name,
                subtitle: CoreStrings.text("\(books.count) books"),
                artwork: .remote(id(.audiobook, books.first?.id ?? book.id)),
                duration: books.reduce(0) { $0 + length(of: $1) },
                childCount: books.count
            )
        }
    }

    /// The book's length as its chapters add up, which is what its timeline
    /// says; `hours` rounded a chapter at a time would disagree by seconds.
    private func length(of book: ShowcaseLibrary.Book) -> TimeInterval {
        chapters(of: book).last?.end ?? book.hours * 3_600
    }

    private func chapters(of book: ShowcaseLibrary.Book) -> [Chapter] {
        // Unequal on purpose, so the list reads like a book and not a ruler.
        let weights = book.chapters.indices.map { 0.7 + Double(($0 * 7 + 3) % 6) * 0.12 }
        let total = weights.reduce(0, +)
        let length = book.hours * 3_600
        var start: TimeInterval = 0
        return book.chapters.enumerated().map { index, title in
            let duration = (length * weights[index] / total).rounded()
            defer { start += duration }
            return Chapter(id: index, title: title, start: start, end: start + duration)
        }
    }

    // MARK: - Podcast entries

    private func entry(for show: ShowcaseLibrary.Show) -> MediaEntry {
        MediaEntry(
            id: id(.podcast, show.id),
            role: .podcast,
            title: show.title,
            subtitle: show.author,
            artwork: .remote(id(.podcast, show.id)),
            childCount: show.episodes.count
        )
    }

    private func entry(for episode: ShowcaseLibrary.Episode, of show: ShowcaseLibrary.Show) -> MediaEntry {
        MediaEntry(
            id: id(.podcast, show.id, episode.id),
            role: .episode,
            title: episode.title,
            subtitle: show.title,
            artwork: .remote(id(.podcast, show.id)),
            duration: TimeInterval(episode.minutes * 60),
            publishedAt: Calendar.current.date(byAdding: .day, value: -episode.daysAgo, to: Date())
        )
    }

    private var allEpisodes: [MediaEntry] {
        ShowcaseLibrary.shows
            .flatMap { show in show.episodes.map { entry(for: $0, of: show) } }
            .sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
    }

    // MARK: - Browse

    func browse(_ request: BrowseRequest) async throws -> BrowsePage {
        let entries = try entries(for: request)
        let page = Array(entries.dropFirst(request.offset).prefix(request.limit))
        return BrowsePage(
            entries: page,
            offset: request.offset,
            totalCount: entries.count,
            hasMore: request.offset + page.count < entries.count
        )
    }

    private func entries(for request: BrowseRequest) throws -> [MediaEntry] {
        switch request.target {
        case .libraryRoot:
            return servesMusic ? sorted(ShowcaseLibrary.albums.map(entry(for:)), by: request.sort)
                : ShowcaseLibrary.books.map(entry(for:))
        case let .recentlyAdded(kind), let .recentlyPlayed(kind):
            switch kind {
            case .music: return sorted(ShowcaseLibrary.albums.map(entry(for:)), by: request.sort)
            case .audiobook: return sorted(ShowcaseLibrary.books.map(entry(for:)), by: request.sort)
            case .podcast: return ShowcaseLibrary.shows.map(entry(for:))
            }
        case .artists:
            return artists
        case let .artist(artistID):
            return ShowcaseLibrary.albums.filter { $0.artistID == artistID }.map(entry(for:))
        case let .album(albumID):
            guard let album = album(albumID) else { throw ServerError.notFound(id(.music, albumID)) }
            return album.tracks.indices.map { entry(forTrack: $0, of: album) }
        case .playlists:
            return ShowcaseLibrary.playlists.map(entry(for:))
        case let .playlist(playlistID):
            guard let playlist = ShowcaseLibrary.playlists.first(where: { $0.id == playlistID }) else {
                throw ServerError.notFound(id(.music, playlistID))
            }
            return playlist.tracks.enumerated().compactMap { position, reference in
                album(reference.album).map { entry(forTrack: reference.index, of: $0, ordinal: position + 1) }
            }
        case let .favourites(kind):
            guard kind == .music else { return [] }
            let albums = ShowcaseLibrary.albums.filter { favouriteAlbums.contains($0.id) }.map(entry(for:))
            let tracks = favouriteTracks.sorted().compactMap { key in
                track(key).map { entry(forTrack: $0.index, of: $0.album) }
            }
            return albums + tracks
        case let .inProgress(kind):
            switch kind {
            case .music:
                return []
            case .audiobook:
                return ShowcaseLibrary.books.filter { $0.id == ShowcaseLibrary.bookInProgress.id }.map(entry(for:))
            case .podcast:
                return allEpisodes.filter {
                    $0.id.remoteID == ShowcaseLibrary.episodeInProgress.show
                        && $0.id.subID == ShowcaseLibrary.episodeInProgress.episode
                }
            }
        case let .podcast(showID):
            guard let show = ShowcaseLibrary.shows.first(where: { $0.id == showID }) else {
                throw ServerError.notFound(id(.podcast, showID))
            }
            return show.episodes.map { entry(for: $0, of: show) }
        case .latestEpisodes:
            return allEpisodes
        case .authors:
            return authors
        case let .author(authorID):
            return ShowcaseLibrary.books.filter { $0.authorID == authorID }.map(entry(for:))
        case .series:
            return series
        case .genres, .genre:
            return []
        case let .seriesBooks(seriesID):
            return ShowcaseLibrary.books
                .filter { $0.series?.id == seriesID }
                .sorted { ($0.series?.sequence ?? 0) < ($1.series?.sequence ?? 0) }
                .map(entry(for:))
        }
    }

    private func sorted(_ entries: [MediaEntry], by sort: LibrarySort) -> [MediaEntry] {
        switch sort {
        case .title:
            entries.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case .creator:
            entries.sorted {
                ($0.subtitle ?? "").localizedCaseInsensitiveCompare($1.subtitle ?? "") == .orderedAscending
            }
        case .recentlyAdded, .recentlyPlayed, .mostPlayed, .random:
            entries
        }
    }

    // MARK: - Search and lookup

    private var everything: [MediaEntry] {
        if servesMusic {
            let tracks = ShowcaseLibrary.albums.flatMap { album in
                album.tracks.indices.map { entry(forTrack: $0, of: album) }
            }
            return artists + ShowcaseLibrary.albums.map(entry(for:)) + tracks + ShowcaseLibrary.playlists.map(entry(for:))
        }
        return ShowcaseLibrary.books.map(entry(for:)) + authors + series
            + ShowcaseLibrary.shows.map(entry(for:)) + allEpisodes
    }

    func search(_ query: String, scope: SearchScope) async throws -> SearchResults {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return .empty }
        let found = everything.filter { entry in
            if case let .kind(kind) = scope, entry.id.kind != kind { return false }
            return entry.title.localizedCaseInsensitiveContains(needle)
                || (entry.subtitle?.localizedCaseInsensitiveContains(needle) ?? false)
        }
        return SearchResults(entries: found)
    }

    func entry(for id: MediaID) async throws -> MediaEntry {
        guard let found = everything.first(where: { $0.id == id }) else { throw ServerError.notFound(id) }
        return found
    }

    // MARK: - Playing

    func playbackItem(for id: MediaID) async throws -> PlaybackItem {
        switch id.kind {
        case .music:
            guard let found = track(id.remoteID) else { throw ServerError.notFound(id) }
            let track = found.album.tracks[found.index]
            var item = PlaybackItem(
                id: id,
                title: track.title,
                subtitle: found.album.artist,
                artwork: .remote(self.id(.music, found.album.id)),
                duration: track.seconds,
                timeline: .single(duration: track.seconds, source: .remote(ShowcaseAudio.url(seconds: track.seconds))),
                quality: found.album.quality
            )
            item.album = found.album.title
            return item

        case .audiobook:
            guard let book = ShowcaseLibrary.books.first(where: { $0.id == id.remoteID }) else {
                throw ServerError.notFound(id)
            }
            let chapters = chapters(of: book)
            // A part to a chapter: a book is files, and this is what makes the
            // player cross a file boundary the way a real one does.
            let parts = chapters.map { chapter in
                Timeline.Part(
                    index: chapter.id,
                    startOffset: chapter.start,
                    duration: chapter.duration,
                    source: .remote(ShowcaseAudio.url(seconds: chapter.duration))
                )
            }
            return PlaybackItem(
                id: id,
                title: book.title,
                subtitle: book.author,
                artwork: .remote(self.id(.audiobook, book.id)),
                duration: chapters.last?.end,
                timeline: Timeline(parts: parts),
                chapters: chapters
            )

        case .podcast:
            guard let show = ShowcaseLibrary.shows.first(where: { $0.id == id.remoteID }),
                  let episode = show.episodes.first(where: { $0.id == id.subID }) else {
                throw ServerError.notFound(id)
            }
            let seconds = TimeInterval(episode.minutes * 60)
            var item = PlaybackItem(
                id: id,
                title: episode.title,
                subtitle: show.title,
                artwork: .remote(self.id(.podcast, show.id)),
                duration: seconds,
                timeline: .single(duration: seconds, source: .remote(ShowcaseAudio.url(seconds: seconds)))
            )
            item.publishedAt = Calendar.current.date(byAdding: .day, value: -episode.daysAgo, to: Date())
            return item
        }
    }

    func chapters(for id: MediaID) async throws -> [Chapter] {
        guard id.kind == .audiobook, let book = ShowcaseLibrary.books.first(where: { $0.id == id.remoteID }) else {
            return []
        }
        return chapters(of: book)
    }

    func lyrics(for id: MediaID) async throws -> Lyrics? {
        let wanted = "\(ShowcaseLibrary.lyricsTrack.album)/\(ShowcaseLibrary.lyricsTrack.index)"
        guard id.kind == .music, id.remoteID == wanted else { return nil }
        return Lyrics(lines: ShowcaseLibrary.lyrics.map { Lyrics.Line(start: $0.0, text: $0.1) }, isSynced: true)
    }

    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        let item = try await playbackItem(for: id)
        guard let source = item.timeline.part(at: part)?.source else { throw ServerError.notFound(id) }
        return URLRequest(url: source.url)
    }

    /// Nothing to download from: the library is already on the device, and a
    /// background `URLSession` will not fetch a file URL.
    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        throw ServerError.notSupported(capability: "downloads from the showcase library")
    }

    // MARK: - Covers

    func artworkURL(for id: MediaID, size: Int) async throws -> URL {
        let key = id.remoteID
        if let album = album(key) {
            return ShowcaseArtwork.url(for: key) {
                ShowcaseArtwork.albumCover(
                    title: album.title, artist: album.artist, style: album.style, palette: album.palette, in: $0
                )
            }
        }
        if let album = ShowcaseLibrary.albums.first(where: { $0.artistID == key }) {
            return ShowcaseArtwork.url(for: key) {
                ShowcaseArtwork.portrait(name: album.artist, palette: album.palette, in: $0)
            }
        }
        if let playlist = ShowcaseLibrary.playlists.first(where: { $0.id == key }) {
            return ShowcaseArtwork.url(for: key) {
                ShowcaseArtwork.playlistCover(title: playlist.title, palette: playlist.palette, in: $0)
            }
        }
        if let book = ShowcaseLibrary.books.first(where: { $0.id == key }) {
            return ShowcaseArtwork.url(for: key) {
                ShowcaseArtwork.bookCover(title: book.title, author: book.author, palette: book.palette, in: $0)
            }
        }
        if let book = ShowcaseLibrary.books.first(where: { $0.authorID == key }) {
            return ShowcaseArtwork.url(for: key) {
                ShowcaseArtwork.portrait(name: book.author, palette: book.palette + 5, in: $0)
            }
        }
        if let show = ShowcaseLibrary.shows.first(where: { $0.id == key }) {
            return ShowcaseArtwork.url(for: key) {
                ShowcaseArtwork.showCover(title: show.title, palette: show.palette, in: $0)
            }
        }
        throw ServerError.notFound(id)
    }

    // MARK: - Positions

    /// A book and an episode part way through, so Home has something to
    /// carry on with before anything has been played.
    func fetchProgress(since: Date?) async throws -> [RemoteProgress] {
        guard !servesMusic else { return [] }
        var progress: [RemoteProgress] = []
        if let book = ShowcaseLibrary.books.first(where: { $0.id == ShowcaseLibrary.bookInProgress.id }) {
            let duration = length(of: book)
            progress.append(RemoteProgress(
                id: id(.audiobook, book.id),
                position: duration * ShowcaseLibrary.bookInProgress.fraction,
                duration: duration,
                isFinished: false,
                updatedAt: Date().addingTimeInterval(-3_600)
            ))
        }
        let marker = ShowcaseLibrary.episodeInProgress
        if let show = ShowcaseLibrary.shows.first(where: { $0.id == marker.show }),
           let episode = show.episodes.first(where: { $0.id == marker.episode }) {
            let duration = TimeInterval(episode.minutes * 60)
            progress.append(RemoteProgress(
                id: id(.podcast, show.id, episode.id),
                position: duration * marker.fraction,
                duration: duration,
                isFinished: false,
                updatedAt: Date().addingTimeInterval(-7_200)
            ))
        }
        return progress
    }

    func pushProgress(_ progress: [LocalProgress]) async throws {}

    func setFavourite(_ id: MediaID, favourite: Bool) async throws {
        let key = id.remoteID
        if album(key) != nil {
            if favourite { favouriteAlbums.insert(key) } else { favouriteAlbums.remove(key) }
        } else {
            if favourite { favouriteTracks.insert(key) } else { favouriteTracks.remove(key) }
        }
    }

    // MARK: - Bookmarks

    func bookmarks(for id: MediaID) async throws -> [Bookmark] {
        savedBookmarks.filter { $0.itemID == id }.sorted { $0.time < $1.time }
    }

    func addBookmark(_ id: MediaID, at time: TimeInterval, title: String) async throws -> Bookmark {
        let bookmark = Bookmark(itemID: id, time: time, title: title, createdAt: Date())
        savedBookmarks.append(bookmark)
        return bookmark
    }

    func removeBookmark(_ id: MediaID, at time: TimeInterval) async throws {
        savedBookmarks.removeAll { $0.itemID == id && Int($0.time) == Int(time) }
    }

    // MARK: - Adding a podcast
    //
    // Enough to draw the sheet: a directory of invented shows, one of them
    // already in the library, and a feed for whichever is opened. Nothing
    // can be subscribed to: the showcase edits nothing.

    private static let directory: [(title: String, author: String)] = [
        ("Small Hours History", "Lamplight Audio"),
        ("The History of Tea", "Steeped Productions"),
        ("History on Foot", "Old Roads Audio"),
        ("A Brief History of Maps", "Chart Room Radio")
    ]

    func podcastAccess() async throws -> PodcastAccess {
        guard !servesMusic else { return .none }
        return PodcastAccess(
            canAdd: true,
            canRemove: false,
            libraries: [PodcastLibrary(id: "shows", name: "Podcasts", folders: [.init(id: "folder", path: "/podcasts")])]
        )
    }

    func searchPodcastDirectory(_ term: String, region: String?) async throws -> [PodcastDirectoryResult] {
        Self.directory.enumerated().compactMap { index, show in
            URL(string: "https://feeds.example.invalid/\(index)").map {
                PodcastDirectoryResult(title: show.title, author: show.author, feedURL: $0, directoryID: "showcase-\(index)")
            }
        }
    }

    func subscribedPodcasts(inLibrary libraryID: String) async throws -> [SubscribedPodcast] {
        ShowcaseLibrary.shows.map { SubscribedPodcast(title: $0.title, directoryID: nil, itemID: $0.id) }
    }

    func podcastFeed(at url: URL) async throws -> PodcastFeed {
        let index = Int(url.lastPathComponent) ?? 0
        let show = Self.directory[min(max(index, 0), Self.directory.count - 1)]
        let day: TimeInterval = 86_400
        let episodes = [("Where It Began", 2.0, 41.0), ("The Long Road East", 9.0, 37.0), ("What Was Left Behind", 16.0, 44.0)]
        return PodcastFeed(
            title: show.title,
            author: show.author,
            summary: "A story told slowly, one episode a week, by people who went and looked.",
            feedURL: url,
            episodes: episodes.map { title, daysAgo, minutes in
                PodcastFeed.Episode(
                    title: title,
                    publishedAt: Date().addingTimeInterval(-daysAgo * day),
                    duration: minutes * 60,
                    raw: Data(title.utf8)
                )
            }
        )
    }

    func subscribe(to request: PodcastSubscription) async throws -> MediaEntry {
        throw ServerError.notSupported(capability: "the showcase library adds nothing")
    }
}
#endif
