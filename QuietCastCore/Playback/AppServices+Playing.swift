import Foundation

/// Starting playback from a screen: the rules every screen that plays
/// something followed, each with its own copy, moved here so Android's screens
/// follow them too. Each one installs the resolver first
/// (`prepareForPlayback`): without it the player has nothing to resolve an
/// entry with and stays idle, saying nothing (found on Android, 2026-10-17).
extension AppServices {

    /// A tap on one entry of a list (a shelf, a search result, a filtered
    /// Library list): the queue is the list's playable entries, from the one
    /// tapped. An entry not in the list plays on its own.
    public func play(_ entry: MediaEntry, within entries: [MediaEntry]) async {
        guard entry.isPlayable else { return }
        prepareForPlayback()
        let playable = entries.filter(\.isPlayable)
        guard let index = playable.firstIndex(of: entry) else {
            await player.play(entry: entry)
            return
        }
        await player.play(entries: playable, startingAt: index)
    }

    /// A tap on a track of a collection's page (an album, a playlist, a
    /// show): its playable children, from that one, remembering where they
    /// came from so the player can go back to it.
    public func play(_ entry: MediaEntry, in parent: MediaEntry, children: [MediaEntry]) async {
        let tracks = children.filter(\.isPlayable)
        guard entry.isPlayable, let index = tracks.firstIndex(of: entry) else { return }
        prepareForPlayback()
        await player.play(entries: tracks, startingAt: index, from: parent)
    }

    /// Play, or Shuffle, on a collection's page.
    ///
    /// Shuffle starts on a random track, then shuffles: it is applied *after*
    /// `play(entries:)`, which builds a fresh queue and clears the flag, but
    /// the start index is fixed before that, and it was always 0. So Shuffle
    /// opened on track one every time, which is immediately obvious on an
    /// album you know well.
    public func playAll(of parent: MediaEntry, children: [MediaEntry], shuffled: Bool) async {
        // A genre is not played album by album: there may be hundreds, and
        // nobody means "all of Pop, in the order it was added". Play and
        // Shuffle are both a hundred of its songs, picked by the server.
        if parent.role == .genre {
            await playGenre(parent)
            return
        }
        let tracks = await tracks(within: children)
        guard !tracks.isEmpty else { return }
        prepareForPlayback()
        let start = shuffled ? Int.random(in: tracks.indices) : 0
        await player.play(entries: tracks, startingAt: start, from: parent)
        if shuffled { player.setShuffled(true) }
    }

    /// How many songs a genre's Play asks the server for.
    public static let genreQueueLength = 100

    private func playGenre(_ genre: MediaEntry) async {
        guard let server = servers.server(providing: .music),
              let songs = try? await server.randomSongs(count: Self.genreQueueLength, genre: genre.id.remoteID)
                .filter(\.isPlayable),
              !songs.isEmpty else { return }
        prepareForPlayback()
        await player.play(entries: songs, startingAt: 0, from: genre)
    }

    /// What a page's children come to as a queue: the playable ones as they
    /// are, or, on an artist's page, every album's tracks in the albums'
    /// order (`CollectionLayout.offersPlayOfAlbums`). Fetched album by album
    /// through the Library's cache; an album that cannot be fetched is left
    /// out rather than stopping the rest.
    public func tracks(within children: [MediaEntry]) async -> [MediaEntry] {
        guard CollectionLayout.offersPlayOfAlbums(children) else { return children.filter(\.isPlayable) }
        guard let server = servers.server(providing: .music) else { return [] }
        var tracks: [MediaEntry] = []
        for album in children {
            let page = try? await server.browse(BrowseRequest(target: .album(id: album.id.remoteID), offset: 0, limit: 500))
            tracks += (page?.entries ?? []).filter(\.isPlayable)
        }
        return tracks
    }

    /// A book, from a chapter's start (or from where the listener left it,
    /// when `start` is nil).
    ///
    /// Through the queue path, which asks the disk first and fetches a
    /// downloaded book's chapters behind playback. Resolving the book here,
    /// server first, made a downloaded book wait on the network before it made
    /// a sound (forensic audit V9, the §3.51 rule).
    public func playBook(_ book: MediaEntry, from start: TimeInterval?) async {
        prepareForPlayback()
        await player.play(entries: [book], startingAt: 0, startAt: start)
    }

    /// The playing song's lyrics, when its server has any: asked of the music
    /// server only, which answers nil without a request when it does not
    /// advertise them. Books and podcasts have none.
    public func lyrics(for item: PlaybackItem) async -> Lyrics? {
        guard item.kind == .music, let server = servers.server(providing: .music) else { return nil }
        return try? await server.lyrics(for: item.id)
    }
}

// MARK: - Asked for by name

extension AppServices {
    /// Plays a thing asked for by name: Siri's "Play Treasure Island in
    /// QuietCast" (iOS's `PlayMediaIntent`), and Google's "play Treasure
    /// Island on QuietCast" (Android Auto and the phone, through the media
    /// session). What it expands to, an album's tracks or a show's newest
    /// episode, is `MediaLookup.queue`; with no server, what is downloaded
    /// of it (`offlineQueue`). Disk first, then the server, the rule every
    /// screen follows.
    ///
    /// - Returns: false when there is nothing to play there right now.
    @discardableResult
    public func playFound(_ entry: MediaEntry) async -> Bool {
        prepareForOfflinePlayback()
        var queue: [MediaEntry] = []
        if let server = servers.server(providing: entry.id.kind) {
            queue = (try? await MediaLookup.queue(for: entry, server: server)) ?? []
        }
        if queue.isEmpty {
            queue = MediaLookup.offlineQueue(for: entry, downloads: downloads.manifests)
        }
        guard !queue.isEmpty else { return false }
        switch entry.role {
        case .album, .playlist, .artist:
            await player.play(entries: queue, startingAt: 0, from: entry)
        default:
            await player.play(entries: queue, startingAt: 0)
        }
        return true
    }

    /// The best match for `query` across the servers and the downloads, and
    /// plays it. An empty query means "play something": carry on with what
    /// the listener was doing (`resume(for: .listenerAsked)`).
    @discardableResult
    public func play(named query: String) async -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            switch await resume(for: .listenerAsked) {
            case .play, .cue: return true
            case .declined: return false
            }
        }
        let found = await MediaLookup.find(trimmed, servers: servers.serversByKind, downloads: downloads.manifests)
        guard let best = found.first else { return false }
        return await playFound(best)
    }
}
