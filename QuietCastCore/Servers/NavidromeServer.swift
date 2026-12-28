import Foundation

/// Navidrome, over the Subsonic / OpenSubsonic REST API.
///
/// Phase 1 implements authentication, capability discovery and library listing —
/// enough to connect a server and prove the credentials work. Browse, playback
/// and progress arrive in Phase 2, and each currently throws
/// `ServerError.notSupported` rather than returning empty results, so an
/// unfinished path fails loudly instead of looking like an empty library.
actor NavidromeServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    nonisolated var route: ServerRoute { http.route }
    nonisolated func follow(_ route: ServerRoute) { http.follow(route) }

    private let http: ServerHTTPClient
    private let credential: ServerCredential
    private var discoveredCapabilities: ServerCapabilities?

    /// The whole playlist list, for search. See `allPlaylists()`.
    private var playlistCache: (playlists: [SubsonicPlaylist], fetchedAt: Date)?
    private static let playlistCacheWindow: TimeInterval = 120

    /// Whole responses from the endpoints Subsonic offers no paging for.
    ///
    /// **Five of the eight browse targets here fetch everything and slice it
    /// client-side**, because the protocol gives them no `offset` — artists, an
    /// artist's albums, an album's tracks, a playlist's tracks, and favourites
    /// all go through `page(_:request:alreadyPaged: false)`. `MusicLibraryStore`
    /// pages at 60, so scrolling the Artists tab through five pages issued five
    /// identical `getArtists.view` requests and threw away four fifths of each.
    /// This project's own logs put that payload at 190–248 KB; over a phone
    /// connection to a home server it is the difference between the Library tab
    /// feeling instant and feeling broken, and it is invisible in the Simulator
    /// on the same LAN, which is why it survived.
    ///
    /// `browsePlaylists` was worse again: it runs `evaluateCounts`, up to one
    /// extra round trip per unevaluated smart playlist, and did so on *every*
    /// page — eighteen extra requests per page on the library the docs measure
    /// against, rather than eighteen per visit.
    ///
    /// The window matches `playlistCache` above and `LibraryCache
    /// .derivedStaleness`, for the same reason both give: these lists are
    /// computed rather than static, so they must not be held for long. This is
    /// **not** a replacement for `LibraryCache` — that one persists across
    /// launches and decides what a screen may show; this one exists only so
    /// that paging one screenful does not re-fetch the screenful before it.
    private var unpagedCache: [String: (entries: [MediaEntry], fetchedAt: Date)] = [:]
    private static let unpagedCacheWindow: TimeInterval = 120
    /// Deliberately small. A whole artist index is thousands of `MediaEntry`
    /// values, and §3.52 was four unbounded things holding memory the app was
    /// then killed for. Four covers paging one list while another is a tab away.
    private static let maximumCachedUnpagedResponses = 4

    /// - Parameter protocolClasses: see `ServerHTTPClient.init` — a way for a
    ///   test to answer this adapter's requests without a server. `nil` in
    ///   production.
    init(
        descriptor: ServerDescriptor,
        credential: ServerCredential,
        protocolClasses: [AnyClass]? = nil
    ) {
        self.descriptor = descriptor
        self.credential = credential
        http = ServerHTTPClient(descriptor: descriptor, protocolClasses: protocolClasses)
    }

    var capabilities: ServerCapabilities {
        get async {
            discoveredCapabilities ?? .navidrome()
        }
    }

    // MARK: - Auth

    private var authMode: SubsonicAuth.Mode {
        get throws {
            switch credential {
            case let .apiKey(key):
                .apiKey(key)
            case let .password(password):
                .saltedToken(username: descriptor.username, password: password)
            case .bearerToken, .audiobookshelfTokens:
                throw ServerError.unsupportedServer(
                    detail: CoreStrings.text("Navidrome doesn't use bearer tokens. Use a password or an API key.")
                )
            }
        }
    }

    /// Subsonic derives a fresh salted token per request, so the password has to
    /// be kept. There is nothing shorter-lived to store in its place.
    var persistableCredential: ServerCredential {
        get async { credential }
    }

    func authenticate() async throws {
        let envelope: SubsonicEnvelope = try await get("rest/ping.view")
        try envelope.check()

        // **The envelope is now read rather than described.** This comment used
        // to say "Navidrome identifies itself in `type`… capabilities may be
        // wrong" for anything else — and nothing below looked at `type` at all,
        // so every Subsonic implementation was handed Navidrome's capability set
        // on the strength of this adapter's class name. `supportsPlaylistEditing`
        // is decided by the protocol version the server states, which is the
        // fact that actually governs it. See `SubsonicVersion`.
        let extensions = envelope.openSubsonic == true ? await fetchExtensions() : []
        discoveredCapabilities = .navidrome(
            serverType: envelope.type,
            protocolVersion: envelope.version,
            serverVersion: envelope.serverVersion,
            extensions: extensions
        )

        ServerLog.connection.info(
            """
            Connected to \(envelope.type ?? "an unnamed Subsonic server", privacy: .public) \
            \(envelope.serverVersion ?? "?", privacy: .public), protocol \
            \(envelope.version.isEmpty ? "?" : envelope.version, privacy: .public), \
            \(extensions.count, privacy: .public) OpenSubsonic extension(s)
            """
        )
    }

    /// Best-effort: a server that doesn't implement this simply has no
    /// extensions, which is not an error.
    private func fetchExtensions() async -> Set<String> {
        do {
            let response: SubsonicExtensionsResponse = try await get("rest/getOpenSubsonicExtensions.view")
            return response.names
        } catch {
            return []
        }
    }

    // MARK: - Lyrics

    /// Through OpenSubsonic's `getLyricsBySongId`, and only when the server
    /// said it has the `songLyrics` extension: asking one that does not would
    /// be a request per track that can only fail.
    func lyrics(for id: MediaID) async throws -> Lyrics? {
        guard discoveredCapabilities?.extensions.contains("songLyrics") == true else { return nil }
        let response: SubsonicLyricsResponse = try await get(
            "rest/getLyricsBySongId.view",
            query: [URLQueryItem(name: "id", value: id.remoteID)]
        )
        return Lyrics.best(of: response.lyrics)
    }

    // MARK: - Libraries

    func libraries() async throws -> [RemoteLibrary] {
        // Subsonic has no library concept — a server is one music collection.
        // Reporting a single synthetic library keeps the setup UI uniform across
        // both adapters instead of special-casing one of them.
        //
        // No request is made: `authenticate` has already pinged, and an earlier
        // version pinged a second time here purely to have something to await.
        guard discoveredCapabilities != nil else { throw ServerError.notAuthenticated }
        return [
            RemoteLibrary(id: "music", name: "Music", kind: .music, itemCount: nil)
        ]
    }

    // MARK: - Requests

    private func url(_ path: String, query: [URLQueryItem] = []) throws -> URL {
        try http.url(path: path, query: SubsonicAuth.queryItems(for: authMode) + query)
    }

    private func get<T: Decodable & Sendable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        do {
            return try await http.decode(T.self, from: URLRequest(url: url(path, query: query)))
        } catch ServerError.credentialsRejected {
            // Nothing to renew: a Subsonic sign-in is the password itself.
            signInRefused?(.credentialsRejected)
            throw ServerError.credentialsRejected
        }
    }

    private var signInRefused: (@Sendable (ServerError) -> Void)?

    func onSignInRefused(_ handler: @escaping @Sendable (ServerError) -> Void) {
        signInRefused = handler
    }

    // MARK: - Browse

    func browse(_ request: BrowseRequest) async throws -> BrowsePage {
        switch request.target {
        case .artists, .libraryRoot:
            return try await browseArtists(request)
        case let .artist(id):
            return try await browseArtist(id: id, request: request)
        case let .album(id):
            return try await browseAlbum(id: id, request: request)
        case .playlists:
            return try await browsePlaylists(request)
        case let .playlist(id):
            return try await browsePlaylist(id: id, request: request)
        case .recentlyAdded:
            // The sort the caller asked for, falling back to the target's own
            // meaning when the server has no type for it.
            return try await browseAlbumList(
                type: request.sort.subsonicListType ?? "newest",
                request: request
            )
        case .recentlyPlayed:
            return try await browseAlbumList(type: "recent", request: request)
        case .favourites:
            return try await browseFavourites(request)
        case .inProgress:
            // Subsonic has no resume position, so there is nothing to be part
            // way through. Returning empty is the honest answer, not a stub.
            return .empty
        case .podcast, .latestEpisodes:
            throw ServerError.notSupported(capability: "Navidrome does not serve podcasts")
        case .authors, .author, .series, .seriesBooks:
            throw ServerError.notSupported(capability: "Navidrome has no authors or series")
        case .genres:
            return try await browseGenres(request)
        case let .genre(name):
            return try await browseAlbumList(
                type: "byGenre",
                request: request,
                extra: [URLQueryItem(name: "genre", value: name)]
            )
        }
    }

    /// Every genre, the ones with the most albums first: a library tagged by
    /// many hands has a long tail of genres with one album each, and the
    /// alphabet would put "Acid Jazz" above "Rock". One response, no paging
    /// in the protocol, so held briefly like the artist index.
    private func browseGenres(_ request: BrowseRequest) async throws -> BrowsePage {
        let entries = try await unpaged("genres") {
            let response: SubsonicGenresResponse = try await self.get("rest/getGenres.view")
            return Self.genreEntries(from: response.genres, serverID: self.descriptor.id)
        }
        return page(entries, request: request, alreadyPaged: false)
    }

    /// Genres as entries that open. One with no albums is left out: its
    /// songs are all on albums filed under another genre, and opening it
    /// would be an empty page.
    static func genreEntries(from genres: [SubsonicGenresResponse.Genre], serverID: UUID) -> [MediaEntry] {
        genres
            .filter { !$0.value.isEmpty && ($0.albumCount ?? 0) > 0 }
            .sorted {
                let (a, b) = ($0.albumCount ?? 0, $1.albumCount ?? 0)
                return a != b ? a > b : $0.value.localizedCaseInsensitiveCompare($1.value) == .orderedAscending
            }
            .map { genre in
                MediaEntry(
                    // Subsonic gives a genre no id: its name is how it is
                    // asked for (`getAlbumList2 type=byGenre`).
                    id: MediaID(serverID: serverID, kind: .music, remoteID: genre.value),
                    role: .genre,
                    title: genre.value,
                    subtitle: genre.albumCount.map { CoreStrings.text("\($0) albums") },
                    childCount: genre.albumCount
                )
            }
    }

    /// Serves an unpaged endpoint's whole response from the cache when it is
    /// fresh, and fetches it otherwise. See `unpagedCache`.
    private func unpaged(
        _ key: String,
        now: Date = Date(),
        build: () async throws -> [MediaEntry]
    ) async throws -> [MediaEntry] {
        if let cached = unpagedCache[key],
           now.timeIntervalSince(cached.fetchedAt) < Self.unpagedCacheWindow {
            return cached.entries
        }

        let entries = try await build()

        // Expired first, then the oldest, so this stays bounded.
        unpagedCache = unpagedCache.filter {
            now.timeIntervalSince($0.value.fetchedAt) < Self.unpagedCacheWindow
        }
        if unpagedCache.count >= Self.maximumCachedUnpagedResponses,
           let oldest = unpagedCache.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
            unpagedCache.removeValue(forKey: oldest)
        }
        unpagedCache[key] = (entries, now)
        return entries
    }

    /// Drops every cached response.
    ///
    /// Called from each mutation rather than the one list it obviously touches:
    /// `starred` is embedded in artist, album *and* song entries, so a
    /// favourite changes several of these at once, and the cost of being
    /// exhaustive is at most four small re-fetches within two minutes.
    private func invalidateUnpagedCache() {
        unpagedCache.removeAll()
        playlistCovers.removeAll()
    }

    /// Each playlist's cover token as `getPlaylist` last gave it, for as long
    /// as its songs are held. A change to a playlist changes the token.
    private var playlistCovers: [String: String] = [:]

    private func browseArtists(_ request: BrowseRequest) async throws -> BrowsePage {
        // `getArtists` returns the whole index in one response — the protocol has
        // no paging for it — so the page is applied client-side, and the response
        // is held briefly so the *next* page does not fetch it again.
        let entries = try await unpaged("artists") {
            let response: SubsonicArtistsResponse = try await self.get("rest/getArtists.view")
            return response.artists.map(self.entry(for:))
        }
        return page(entries, request: request, alreadyPaged: false)
    }

    private func browseArtist(id: String, request: BrowseRequest) async throws -> BrowsePage {
        let entries = try await unpaged("artist:\(id)") {
            let response: SubsonicArtistResponse = try await self.get(
                "rest/getArtist.view",
                query: [URLQueryItem(name: "id", value: id)]
            )
            let albums = response.artist.album.map(self.entry(for:))
            if !albums.isEmpty { return albums }
            // `getArtist` lists the albums this artist is the *album* artist
            // of. An artist who only appears on compilations, or as a
            // featured name, has none, and "Go to artist" landed on an empty
            // page (the tester's "Luke Combs", 2026-10-25). Their songs are
            // still findable: `search3` by name, kept to the ones that name
            // this very id, so a namesake's are not shown as theirs.
            return try await self.songs(byArtistID: id, named: response.artist.name)
        }
        return page(entries, request: request, alreadyPaged: false)
    }

    /// The songs that credit artist `id`, found by `name`: `search3` ranks
    /// by name, so the id is checked on each one.
    private func songs(byArtistID id: String, named name: String) async throws -> [MediaEntry] {
        let response = try await search3(name, counts: [.songs: 200], offset: 0)
        return response.songs.filter { $0.artistId == id }.map { entry(for: $0) }
    }

    func topSongs(byArtistNamed name: String) async throws -> [MediaEntry] {
        let response: SubsonicTopSongsResponse = try await get(
            "rest/getTopSongs.view",
            query: [URLQueryItem(name: "artist", value: name), URLQueryItem(name: "count", value: "10")]
        )
        return response.songs.map { entry(for: $0) }
    }

    func similarArtists(to artist: MediaID) async throws -> [MediaEntry] {
        let response: SubsonicArtistInfoResponse = try await get(
            "rest/getArtistInfo2.view",
            query: [
                URLQueryItem(name: "id", value: artist.remoteID),
                URLQueryItem(name: "count", value: String(Self.similarArtistCount))
            ]
        )
        // Never the artist whose page it is, whatever the agent says.
        return response.similar.filter { $0.id != artist.remoteID }.map(entry(for:))
    }

    static let similarArtistCount = 12

    private func browseAlbum(id: String, request: BrowseRequest) async throws -> BrowsePage {
        let entries = try await unpaged("album:\(id)") {
            let response: SubsonicAlbumResponse = try await self.get(
                "rest/getAlbum.view",
                query: [URLQueryItem(name: "id", value: id)]
            )
            return response.album.song.map {
                self.entry(for: $0, albumCoverArt: response.album.coverArt)
            }
        }
        return page(entries, request: request, alreadyPaged: false)
    }

    private func browseAlbumList(
        type: String,
        request: BrowseRequest,
        extra: [URLQueryItem] = []
    ) async throws -> BrowsePage {
        let response: SubsonicAlbumListResponse = try await get(
            "rest/getAlbumList2.view",
            query: [
                URLQueryItem(name: "type", value: type),
                URLQueryItem(name: "size", value: String(request.limit)),
                URLQueryItem(name: "offset", value: String(request.offset))
            ] + extra
        )
        return page(response.albums.map(entry(for:)), request: request, alreadyPaged: true)
    }

    private func browsePlaylists(_ request: BrowseRequest) async throws -> BrowsePage {
        // Cached whole, which matters more here than anywhere else: the
        // evaluation below is up to one round trip *per unevaluated smart
        // playlist*, and without this it ran again for every page of a list
        // the server hands over in one response anyway.
        let entries = try await unpaged("playlists") {
            try await self.playlistEntries()
        }
        return page(entries, request: request, alreadyPaged: false)
    }

    private func playlistEntries() async throws -> [MediaEntry] {
        let response: SubsonicPlaylistsResponse = try await get("rest/getPlaylists.view")

        // **Smart playlists arrive unevaluated, and the fix is to ask.**
        // Navidrome only runs a `.nsp` rule set when something requests the
        // playlist's contents, so `getPlaylists.view` reports `songCount: 0`
        // until then — and reports the truth for as long as its own cache
        // lasts afterwards. One detail fetch per unevaluated playlist is the
        // whole cost of a correct number, it is paid once per cache window
        // rather than per launch, and it is only paid for playlists that
        // actually need it: on a real library, 18 of 24 the first time and
        // none the second.
        let counts = await evaluateCounts(for: response.playlists.filter(\.hasUnevaluatedCount))
        return response.playlists.map { playlist in
            entry(for: playlist, knownTrackCount: counts[playlist.id])
        }
    }

    /// Resolves the real track count of each playlist by fetching it.
    ///
    /// Concurrent, because these are independent round trips and a library can
    /// hold dozens — but **bounded**, because firing all of them at a
    /// self-hosted server on a Raspberry Pi at once is not a kindness. A
    /// playlist that fails to resolve is simply left out: its row falls back to
    /// the `.nsp` description rather than to a wrong number.
    private func evaluateCounts(for playlists: [SubsonicPlaylist]) async -> [String: Int] {
        guard !playlists.isEmpty else { return [:] }

        var counts: [String: Int] = [:]
        for batch in stride(from: 0, to: playlists.count, by: 6).map({ offset in
            playlists[offset..<min(offset + 6, playlists.count)]
        }) {
            await withTaskGroup(of: (String, Int)?.self) { group in
                for playlist in batch {
                    group.addTask {
                        guard let response: SubsonicPlaylistResponse = try? await self.get(
                            "rest/getPlaylist.view",
                            query: [URLQueryItem(name: "id", value: playlist.id)]
                        ) else { return nil }
                        return (playlist.id, response.playlist.entry.count)
                    }
                }
                for await resolved in group {
                    guard let resolved else { continue }
                    counts[resolved.0] = resolved.1
                }
            }
        }
        ServerLog.library.info(
            "Evaluated \(counts.count, privacy: .public) of \(playlists.count, privacy: .public) smart playlist(s) for their track counts"
        )
        return counts
    }

    /// The id of the Favourites' "Favourite songs" page: every starred song
    /// as one playable list, Spotify's Liked Songs. Not a playlist the
    /// server knows, so it is read-only and never offered to add to.
    static let favouriteSongsID = "quietcast:favourite-songs"

    private func browsePlaylist(id: String, request: BrowseRequest) async throws -> BrowsePage {
        if id == Self.favouriteSongsID {
            let entries = try await unpaged("favourite-songs") {
                let response: SubsonicStarredResponse = try await self.get("rest/getStarred2.view")
                return response.songs.enumerated().map { position, song in
                    self.entry(for: song, ordinalOverride: position + 1)
                }
            }
            return page(entries, request: request, alreadyPaged: false)
        }
        let entries = try await unpaged("playlist:\(id)") {
            let response: SubsonicPlaylistResponse = try await self.get(
                "rest/getPlaylist.view",
                query: [URLQueryItem(name: "id", value: id)]
            )
            // Kept beside the songs it came with, and as long: see
            // `BrowsePage.parentArtwork`.
            self.playlistCovers[id] = response.playlist.coverArt
            return response.playlist.entry.enumerated().map { position, song in
                self.entry(for: song, ordinalOverride: position + 1)
            }
        }
        return page(entries, request: request, alreadyPaged: false)
            .with(parentArtwork: playlistCovers[id].map { artworkID(for: $0) })
    }

    /// Favourites: the starred songs as one playable list first (opened as
    /// `favouriteSongsID`, with Play and Shuffle at its top), then starred
    /// artists, then starred albums. It was albums and songs in one list,
    /// with no way to play the songs together and the artists dropped.
    private func browseFavourites(_ request: BrowseRequest) async throws -> BrowsePage {
        let entries = try await unpaged("favourites") {
            let response: SubsonicStarredResponse = try await self.get("rest/getStarred2.view")
            var entries: [MediaEntry] = []
            if let first = response.songs.first {
                entries.append(MediaEntry(
                    id: self.mediaID(Self.favouriteSongsID),
                    role: .playlist,
                    title: Self.favouriteSongsTitle,
                    artwork: self.artworkID(for: first.coverArt ?? first.albumId),
                    childCount: response.songs.count,
                    isReadOnly: true
                ))
            }
            return entries
                + response.artists.map(self.entry(for:))
                + response.albums.map(self.entry(for:))
        }
        return page(entries, request: request, alreadyPaged: false)
    }

    static var favouriteSongsTitle: String { CoreStrings.text("Favourite songs") }

    func randomSongs(count: Int) async throws -> [MediaEntry] {
        let response: SubsonicSongListResponse = try await get(
            "rest/getRandomSongs.view",
            query: [URLQueryItem(name: "size", value: String(count))]
        )
        return response.songs.map { entry(for: $0) }
    }

    func randomSongs(count: Int, genre: String) async throws -> [MediaEntry] {
        let response: SubsonicSongListResponse = try await get(
            "rest/getRandomSongs.view",
            query: [URLQueryItem(name: "size", value: String(count)), URLQueryItem(name: "genre", value: genre)]
        )
        return response.songs.map { entry(for: $0) }
    }

    func similarSongs(to id: MediaID, count: Int) async throws -> [MediaEntry] {
        let response: SubsonicSongListResponse = try await get(
            "rest/getSimilarSongs2.view",
            query: [URLQueryItem(name: "id", value: id.remoteID), URLQueryItem(name: "count", value: String(count))]
        )
        return response.songs.map { entry(for: $0) }
    }

    /// Applies the requested window to a full result set, or reports the server's
    /// own paging when it did the work.
    private func page(
        _ entries: [MediaEntry],
        request: BrowseRequest,
        alreadyPaged: Bool
    ) -> BrowsePage {
        if alreadyPaged {
            return BrowsePage(
                entries: entries,
                offset: request.offset,
                totalCount: nil,
                // The protocol gives no total, so a full page is taken to mean
                // there may be more. A short page definitely ends the list.
                hasMore: entries.count >= request.limit
            )
        }

        let total = entries.count
        guard request.offset < total else {
            return BrowsePage(entries: [], offset: request.offset, totalCount: total, hasMore: false)
        }
        let end = min(request.offset + request.limit, total)
        return BrowsePage(
            entries: Array(entries[request.offset..<end]),
            offset: request.offset,
            totalCount: total,
            hasMore: end < total
        )
    }

    // MARK: - Search

    func search(_ query: String, scope: SearchScope) async throws -> SearchResults {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }

        // Navidrome only holds music, so a search scoped to books or podcasts has
        // no answer here rather than a wrong one.
        if case let .kind(kind) = scope, kind != .music {
            return .empty
        }

        // **`search3` has no playlist result type at all** — not a count this
        // app forgot to ask for, a gap in the protocol. So a playlist could not
        // be found by searching for it, on any server, for any query, and the
        // one screen a listener goes to in order to ask "is this still there?"
        // answered no for every list they had grouped by hand. Matched here,
        // against the list the server hands over whole in a single request.
        //
        // Started before the search request rather than after it, so the two
        // round trips overlap instead of stacking.
        async let playlists = matchingPlaylists(named: trimmed)

        let response = try await search3(trimmed, counts: Self.searchPageSizes, offset: 0)

        // Playlists first. There are only ever a handful, their names are
        // written by the listener rather than harvested from tags, so a match is
        // deliberate — and below fifty song matches is indistinguishable from
        // not returning them.
        return SearchResults(
            entries: await playlists
                + response.artists.map(entry(for:))
                + response.albums.map(entry(for:))
                + response.songs.map { entry(for: $0) },
            more: Self.fullGroups(of: response)
        )
    }

    /// One page of artists, albums or songs past the first, for "Load more".
    /// A group `search3` does not page (playlists) has no more to give.
    func search(_ query: String, more group: SearchLayout.Group, offset: Int) async throws -> SearchResults {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let size = Self.searchPageSizes[group] else { return .empty }

        // The other two groups asked for none: Navidrome skips a count of 0.
        let response = try await search3(trimmed, counts: [group: size], offset: offset)
        let entries: [MediaEntry] = switch group {
        case .artists: response.artists.map(entry(for:))
        case .albums: response.albums.map(entry(for:))
        default: response.songs.map { entry(for: $0) }
        }
        return SearchResults(entries: entries, more: Self.fullGroups(of: response).intersection([group]))
    }

    /// How many of each `search3` asks for in one page. Listeners reported 20
    /// artists or albums as the end of a search for a common word, with no way
    /// past it, so a whole page now offers "Load more".
    static let searchPageSizes: [SearchLayout.Group: Int] = [.artists: 20, .albums: 20, .songs: 50]

    /// `offset` applies to every group asked for; a group missing from
    /// `counts` is asked for none.
    private func search3(
        _ query: String,
        counts: [SearchLayout.Group: Int],
        offset: Int
    ) async throws -> SubsonicSearchResponse {
        let groups: [(SearchLayout.Group, String)] = [(.artists, "artist"), (.albums, "album"), (.songs, "song")]
        var items = [URLQueryItem(name: "query", value: query)]
        for (group, name) in groups {
            items.append(URLQueryItem(name: "\(name)Count", value: String(counts[group] ?? 0)))
            items.append(URLQueryItem(name: "\(name)Offset", value: String(offset)))
        }
        return try await get("rest/search3.view", query: items)
    }

    /// The groups that came back a whole page long, which is the only sign
    /// `search3` gives that there is more: it reports no totals.
    private static func fullGroups(of response: SubsonicSearchResponse) -> Set<SearchLayout.Group> {
        var full: Set<SearchLayout.Group> = []
        if response.artists.count >= searchPageSizes[.artists] ?? .max { full.insert(.artists) }
        if response.albums.count >= searchPageSizes[.albums] ?? .max { full.insert(.albums) }
        if response.songs.count >= searchPageSizes[.songs] ?? .max { full.insert(.songs) }
        return full
    }

    /// Playlists whose name contains `query`, case- and diacritic-insensitively.
    ///
    /// `localizedStandardContains` rather than a lowercased `contains`: it is the
    /// comparison Finder and Spotlight use, so "cafe" finds "Café Sessions" and
    /// "STRASSE" finds "Straße".
    ///
    /// **Deliberately does not resolve track counts.** `browsePlaylists` spends
    /// one round trip per unevaluated smart playlist to earn a number worth
    /// trusting, which is right for a screen someone has navigated to and wrong
    /// for something that runs while they are still typing — up to eighteen
    /// extra requests per keystroke on a real library. A row with no count falls
    /// back to the playlist's own description, which `entry(for:)` already does.
    ///
    /// Never throws: a search that found songs must not be turned into an error
    /// because the playlist list happened to fail.
    private func matchingPlaylists(named query: String) async -> [MediaEntry] {
        await allPlaylists()
            .filter { $0.name.localizedStandardContains(query) }
            .map { entry(for: $0) }
    }

    /// Every playlist on the server, cached for as long as a burst of typing
    /// lasts.
    ///
    /// One `getPlaylists.view` is ~8KB against a real library, and search is
    /// debounced per query rather than per session — without this, refining a
    /// search from "mus" to "musicals" would fetch the whole list five times over
    /// a phone connection. The window matches `LibraryCache.derivedStaleness`,
    /// for the same reason it exists there: a playlist set is computed, not
    /// static, so it must not be held for long.
    private func allPlaylists() async -> [SubsonicPlaylist] {
        if let cached = playlistCache, Date().timeIntervalSince(cached.fetchedAt) < Self.playlistCacheWindow {
            return cached.playlists
        }
        guard let response: SubsonicPlaylistsResponse = try? await get("rest/getPlaylists.view") else {
            // The previous answer beats no answer: this runs beside a search that
            // may well have succeeded, and one failed refresh should not empty
            // the playlist half of the results.
            return playlistCache?.playlists ?? []
        }
        playlistCache = (response.playlists, Date())
        return response.playlists
    }

    /// Dropped whenever this app changes the playlist set, so a playlist created
    /// here is searchable immediately rather than after the window expires.
    private func invalidatePlaylistCache() {
        playlistCache = nil
    }

    // MARK: - Playback

    func playbackItem(for id: MediaID) async throws -> PlaybackItem {
        guard id.kind == .music else {
            throw ServerError.notSupported(capability: "Navidrome serves music only")
        }

        // One song is one file, so the timeline is the single-part degenerate
        // case. Routing it through `Timeline` anyway is what lets the playback
        // engine stay ignorant of the difference between a song and a book.
        let song = try await song(id: id.remoteID)
        let streamURL = try url("rest/stream.view", query: Self.streamQuery(id: id.remoteID, source: song.quality))

        // Resolved to a concrete URL here rather than left as `.remote`: the
        // player has no route back to the server to look up an opaque coverArt
        // token. **Unsigned**, like every cover URL: it is signed when it is
        // fetched, and this one is copied into queue entries and saved queues.
        let artwork: ArtworkRef = if let coverArt = song.coverArt ?? song.albumId {
            .url(try coverURL(id: coverArt, size: 600))
        } else {
            .none
        }

        var item = PlaybackItem(
            id: id,
            title: song.title,
            subtitle: song.displayArtist,
            artwork: artwork,
            duration: ServerSeconds.sanitised(song.duration.map(TimeInterval.init)),
            timeline: .single(
                duration: ServerSeconds.sanitised(TimeInterval(song.duration ?? 0)) ?? 0,
                source: .remote(streamURL)
            ),
            quality: song.quality
        )
        item.album = song.album
        item.replayGain = song.loudness
        return item
    }

    /// Builds directly from a browse result, with no request at all.
    ///
    /// A Subsonic track is one file, its stream URL is derived from its ID, and
    /// browse already returned the title, artist, duration and cover-art token.
    /// The `getSong` round trip this replaces was pure waste — visible in the
    /// logs as a request on every single track tap.
    func playbackItem(for entry: MediaEntry) async throws -> PlaybackItem {
        guard entry.role == .track, entry.id.kind == .music else {
            return try await playbackItem(for: entry.id)
        }

        let streamURL = try url("rest/stream.view", query: Self.streamQuery(id: entry.id.remoteID, source: entry.quality))

        let artwork: ArtworkRef = if case let .remote(coverID) = entry.artwork {
            .url(try coverURL(id: coverID.remoteID, size: 600))
        } else {
            .none
        }

        var item = PlaybackItem(
            id: entry.id,
            title: entry.title,
            subtitle: entry.subtitle,
            artwork: artwork,
            duration: entry.duration,
            timeline: .single(duration: entry.duration ?? 0, source: .remote(streamURL)),
            // Carried over rather than re-fetched. This path exists precisely to
            // avoid the `getSong` round trip, and the browse result the tap came
            // from already holds it.
            quality: entry.quality
        )
        item.album = entry.album
        item.replayGain = entry.replayGain
        return item
    }

    /// The stream's query: the file as it is, or converted when this device
    /// cannot play it (pre-submission hardening C1).
    ///
    /// Without a `format` the server sends the original, so an Ogg Vorbis,
    /// APE, WavPack, WMA or DSD library streamed files `AVPlayer` refused.
    /// Converted streams also ask for `estimateContentLength`, a Navidrome
    /// parameter other servers ignore, so the player knows a length to show
    /// and seek in; downloads never do, because a download is checked against
    /// its `Content-Length` and an estimate would fail that check.
    static func streamQuery(id: String, source: AudioQuality?) -> [URLQueryItem] {
        var query = [URLQueryItem(name: "id", value: id)]
        if source?.needsConversionToPlay == true, case let .transcoded(maxBitRateKbps, format) = StreamQuality.playable {
            query.append(URLQueryItem(name: "format", value: format))
            query.append(URLQueryItem(name: "maxBitRate", value: String(maxBitRateKbps)))
            query.append(URLQueryItem(name: "estimateContentLength", value: "true"))
        }
        return query
    }

    /// Fetches one song's metadata.
    ///
    /// `getSong` is not in the base Subsonic spec but Navidrome implements it,
    /// and it is the only single-round-trip way to resolve a track. Callers that
    /// already hold the song from a browse should build the `PlaybackItem`
    /// themselves rather than paying for this.
    private func song(id: String) async throws -> SubsonicSong {
        let response: SubsonicSongResponse = try await get(
            "rest/getSong.view",
            query: [URLQueryItem(name: "id", value: id)]
        )
        return response.song
    }

    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        var query = [URLQueryItem(name: "id", value: id.remoteID)]
        if case let .transcoded(maxBitRateKbps, format) = quality {
            query.append(URLQueryItem(name: "maxBitRate", value: String(maxBitRateKbps)))
            if let format {
                query.append(URLQueryItem(name: "format", value: format))
            }
        }
        return URLRequest(url: try url("rest/stream.view", query: query))
    }

    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        // `download` always returns the original file; `stream` honours quality.
        if case .original = quality {
            return URLRequest(url: try url("rest/download.view", query: [
                URLQueryItem(name: "id", value: id.remoteID)
            ]))
        }
        return try await streamRequest(for: id, part: part, quality: quality)
    }

    func artworkURL(for id: MediaID, size: Int) async throws -> URL {
        try coverURL(id: id.remoteID, size: size)
    }

    /// A cover, **unsigned**. See `MediaServer.artworkURL(for:size:)`.
    ///
    /// It carried `u`, `t` and `s` until 2026-10-03, which is the salted token
    /// *and* the salt: an offline guess at the password for anyone holding
    /// one, and a pair Navidrome accepts again for as long as the password
    /// stands. 77 of them were in one simulator's download records. A fresh
    /// salt per call also meant the same cover had a different URL every time
    /// it was resolved, so the artwork cache, keyed by URL, never hit.
    private func coverURL(id: String, size: Int) throws -> URL {
        try http.url(path: "rest/getCoverArt.view", query: [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "size", value: String(size))
        ])
    }

    /// Signs a cover URL with this server's credential, for the one request it
    /// is about to make. See `MediaServer.signedRequest(for:)`.
    ///
    /// Every Subsonic parameter is replaced rather than appended to, so a URL
    /// an older build signed and saved comes out with one set, the current one.
    func signedRequest(for url: URL) async -> URLRequest? {
        guard let url = http.route.rebased(url),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let auth = try? SubsonicAuth.queryItems(for: authMode)
        else { return nil }
        let replaced = Set(auth.map(\.name)).union(CredentialRedaction.queryNames)
        let kept = (components.queryItems ?? []).filter { !replaced.contains($0.name) }
        components.queryItems = kept + auth
        // A `+` in a username or key is a space to the server otherwise.
        ServerHTTPClient.encodePlus(&components)
        return components.url.map { URLRequest(url: $0) }
    }

    // MARK: - Mapping

    /// Subsonic entities → the app's `MediaEntry`.
    ///
    /// Cover art is its own opaque ID in Subsonic, not the entity's ID, so it is
    /// carried in the artwork reference rather than assumed. Songs frequently
    /// omit `coverArt` and inherit the album's, which is why `browseAlbum` passes
    /// the album's down.

    private func mediaID(_ remoteID: String) -> MediaID {
        MediaID(serverID: descriptor.id, kind: .music, remoteID: remoteID)
    }

    /// Artwork is addressed by the `coverArt` token, which is a different
    /// identifier space from entity IDs.
    private func artworkID(for coverArt: String?) -> ArtworkRef {
        guard let coverArt else { return .none }
        return .remote(mediaID(coverArt))
    }

    private func entry(for artist: SubsonicArtist) -> MediaEntry {
        MediaEntry(
            id: mediaID(artist.id),
            role: .artist,
            title: artist.name,
            // Through the catalogue, with its plural forms: a hand-made
            // "album"/"albums" is an English rule, and it read "4 albums" in
            // German (seen on screen, 2026-10-02).
            subtitle: artist.albumCount.map { CoreStrings.text("\($0) albums") },
            artwork: artworkID(for: artist.coverArt),
            childCount: artist.albumCount,
            isFavourite: artist.isFavourite
        )
    }

    private func entry(for album: SubsonicAlbum) -> MediaEntry {
        MediaEntry(
            id: mediaID(album.id),
            role: .album,
            title: album.name,
            subtitle: album.artist,
            artwork: artworkID(for: album.coverArt ?? album.id),
            duration: ServerSeconds.sanitised(album.duration.map(TimeInterval.init)),
            ordinal: album.year,
            childCount: album.songCount,
            isFavourite: album.isFavourite,
            // Kept so an album can offer "Go to artist". Absent on a
            // compilation, which is exactly when there is no single artist to
            // go to.
            parentID: album.artistId
        )
    }

    private func entry(
        for song: SubsonicSong,
        albumCoverArt: String? = nil,
        ordinalOverride: Int? = nil
    ) -> MediaEntry {
        var entry = MediaEntry(
            id: mediaID(song.id),
            role: .track,
            title: song.title,
            subtitle: song.displayArtist,
            // Falls back to the album, and then to the song itself, because the
            // two routes to a track's cover disagreed otherwise.
            // `playbackItem(for:)` — the by-id path — already tried `albumId`,
            // while `playbackItem(for entry:)`, which browse results take to
            // save a round trip, only had whatever was put here. So a track
            // whose `coverArt` the server omitted got a cover when it was looked
            // up and none when it was played from a list, which is how a
            // playlist track reached CarPlay with a blank grey background.
            artwork: artworkID(for: song.coverArt ?? albumCoverArt ?? song.albumId),
            duration: ServerSeconds.sanitised(song.duration.map(TimeInterval.init)),
            ordinal: ordinalOverride ?? song.track,
            isFavourite: song.isFavourite,
            parentID: song.artistId,
            quality: song.quality
        )
        entry.album = song.album
        entry.albumID = song.albumId
        entry.replayGain = song.loudness
        return entry
    }

    /// - Parameter knownTrackCount: the real number of tracks, when the caller
    ///   has just fetched them. `browsePlaylist` has, and a smart playlist's
    ///   own `songCount` is not to be believed without it.
    private func entry(
        for playlist: SubsonicPlaylist,
        knownTrackCount: Int? = nil
    ) -> MediaEntry {
        // A smart playlist that has not been evaluated says 0, and 0 is a lie —
        // see `SubsonicPlaylist.hasUnevaluatedCount`. Saying nothing is the
        // honest answer, and the `.nsp` file's own description is a better
        // subtitle than a number nobody can trust.
        let count = knownTrackCount
            ?? (playlist.hasUnevaluatedCount ? nil : playlist.songCount)
        let description = playlist.comment?.trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle = count.map { CoreStrings.text("\($0) tracks") }
            ?? (description?.isEmpty == false ? description : nil)

        // Duration is unevaluated in exactly the same way, and a smart playlist
        // claiming 0 seconds long reads as broken rather than as unknown.
        let duration = playlist.hasUnevaluatedCount && knownTrackCount == nil
            ? nil
            : ServerSeconds.sanitised(playlist.duration.map(TimeInterval.init))

        return MediaEntry(
            id: mediaID(playlist.id),
            role: .playlist,
            title: playlist.name,
            subtitle: subtitle,
            artwork: artworkID(for: playlist.coverArt),
            duration: duration,
            childCount: count,
            isReadOnly: playlist.readonly ?? false
        )
    }

    // MARK: - Phase 6

    /// Always empty, and that is correct rather than unfinished.
    ///
    /// Subsonic has no per-track resume position — `scrobble` records *that* you
    /// played something, never *where you stopped*. Music resume is local-only;
    /// see `ServerCapabilities.syncsResumePosition`.
    func fetchProgress(since: Date?) async throws -> [RemoteProgress] {
        []
    }

    /// Nothing to push, and no error either.
    ///
    /// Subsonic cannot store a position, so there is genuinely nothing to send —
    /// but this used to throw `notSupported`, which the outbox logs as a failed
    /// push and keeps the entries queued for. Succeeding with nothing to do is
    /// the honest answer. What *can* be recorded is a completed play, which goes
    /// through `scrobble`.
    func pushProgress(_ progress: [LocalProgress]) async throws {}

    /// `submission=true` is what distinguishes a finished play from a "now
    /// playing" ping. QuietCast only ever reports the former, because a
    /// now-playing notification that outlives the app looks like a stuck client
    /// on the server's dashboard.
    func scrobble(_ id: MediaID) async throws {
        let envelope: SubsonicEnvelope = try await get(
            "rest/scrobble.view",
            query: [
                URLQueryItem(name: "id", value: id.remoteID),
                URLQueryItem(name: "submission", value: "true")
            ]
        )
        try envelope.check()
    }

    func setFavourite(_ id: MediaID, favourite: Bool) async throws {
        let envelope: SubsonicEnvelope = try await get(
            favourite ? "rest/star.view" : "rest/unstar.view",
            query: [URLQueryItem(name: "id", value: id.remoteID)]
        )
        try envelope.check()
        // `starred` is embedded in artist, album and song entries alike, so a
        // star changes several cached responses at once — and the Favourites
        // list itself gains or loses a row. See `invalidateUnpagedCache`.
        invalidateUnpagedCache()
    }

    // MARK: - Playlists

    func createPlaylist(name: String) async throws -> MediaEntry {
        let response: SubsonicPlaylistResponse = try await get(
            "rest/createPlaylist.view",
            query: [URLQueryItem(name: "name", value: name)]
        )
        invalidatePlaylistCache()
        invalidateUnpagedCache()
        return entry(for: response.playlist)
    }

    /// `updatePlaylist` with `songIdToAdd` — one round trip, no need to fetch
    /// the playlist first to find where the new entry landed.
    func addToPlaylist(_ playlistID: MediaID, trackID: MediaID) async throws {
        let envelope: SubsonicEnvelope = try await get(
            "rest/updatePlaylist.view",
            query: [
                URLQueryItem(name: "playlistId", value: playlistID.remoteID),
                URLQueryItem(name: "songIdToAdd", value: trackID.remoteID)
            ]
        )
        try envelope.check()
        invalidatePlaylistCache()
        invalidateUnpagedCache()
    }

    /// One `updatePlaylist`, `songIdToAdd` repeated: an album of twenty is one
    /// round trip, not twenty, and lands in order.
    func addToPlaylist(_ playlistID: MediaID, trackIDs: [MediaID]) async throws {
        guard !trackIDs.isEmpty else { return }
        let envelope: SubsonicEnvelope = try await get(
            "rest/updatePlaylist.view",
            query: [URLQueryItem(name: "playlistId", value: playlistID.remoteID)]
                + trackIDs.map { URLQueryItem(name: "songIdToAdd", value: $0.remoteID) }
        )
        try envelope.check()
        invalidatePlaylistCache()
        invalidateUnpagedCache()
    }

    /// `updatePlaylist` with `name`.
    func renamePlaylist(_ playlistID: MediaID, to name: String) async throws {
        let envelope: SubsonicEnvelope = try await get(
            "rest/updatePlaylist.view",
            query: [
                URLQueryItem(name: "playlistId", value: playlistID.remoteID),
                URLQueryItem(name: "name", value: name)
            ]
        )
        try envelope.check()
        invalidatePlaylistCache()
        invalidateUnpagedCache()
    }

    /// `createPlaylist` with `playlistId` and every `songId`: the one way
    /// Subsonic rewrites an order.
    func replacePlaylist(_ playlistID: MediaID, with trackIDs: [MediaID]) async throws {
        let response: SubsonicPlaylistResponse = try await get(
            "rest/createPlaylist.view",
            query: [URLQueryItem(name: "playlistId", value: playlistID.remoteID)]
                + trackIDs.map { URLQueryItem(name: "songId", value: $0.remoteID) }
        )
        _ = response
        invalidatePlaylistCache()
        invalidateUnpagedCache()
    }

    /// `deletePlaylist`.
    func deletePlaylist(_ playlistID: MediaID) async throws {
        let envelope: SubsonicEnvelope = try await get(
            "rest/deletePlaylist.view",
            query: [URLQueryItem(name: "id", value: playlistID.remoteID)]
        )
        try envelope.check()
        invalidatePlaylistCache()
        invalidateUnpagedCache()
    }

    /// `updatePlaylist` with `songIndexToRemove` — position in the playlist,
    /// never the track's own id. See the protocol doc comment for why: a
    /// playlist can hold the same track more than once.
    func removeFromPlaylist(_ playlistID: MediaID, songIndex: Int) async throws {
        let envelope: SubsonicEnvelope = try await get(
            "rest/updatePlaylist.view",
            query: [
                URLQueryItem(name: "playlistId", value: playlistID.remoteID),
                URLQueryItem(name: "songIndexToRemove", value: String(songIndex))
            ]
        )
        try envelope.check()
        invalidatePlaylistCache()
        invalidateUnpagedCache()
    }
}
