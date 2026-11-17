import Foundation

/// What a long press on an entry offers, in order, moved from iOS's
/// `QuietEntryMenu` so Android's menu offers the same. Each app draws the
/// list as its own menu, **and as its screen reader's actions from the same
/// list**, so the two cannot drift (iOS CLAUDE.md, the context menu rule).
public enum EntryAction: String, CaseIterable, Sendable {
    case playNext
    case addToQueue
    case markPlayed
    case markUnplayed
    case addToFavourites
    case removeFromFavourites
    case addToPlaylist
    case download
    case removeDownload
    case goToAlbum
    case goToArtist
    case removeFromPlaylist
    case startRadio
    case renamePlaylist
    case deletePlaylist
    case moveUp
    case moveDown

    public var title: String {
        switch self {
        case .playNext: CoreStrings.text("Play next")
        case .addToQueue: CoreStrings.text("Add to queue")
        case .markPlayed: CoreStrings.text("Mark as played")
        case .markUnplayed: CoreStrings.text("Mark as unplayed")
        case .addToFavourites: CoreStrings.text("Add to favourites")
        case .removeFromFavourites: CoreStrings.text("Remove from favourites")
        case .addToPlaylist: CoreStrings.text("Add to playlist")
        case .download: CoreStrings.text("Download")
        case .removeDownload: CoreStrings.text("Remove download")
        case .goToAlbum: CoreStrings.text("Go to album")
        case .goToArtist: CoreStrings.text("Go to artist")
        case .removeFromPlaylist: CoreStrings.text("Remove from playlist")
        case .startRadio: CoreStrings.text("Start radio")
        case .renamePlaylist: CoreStrings.text("Rename playlist")
        case .deletePlaylist: CoreStrings.text("Delete playlist")
        case .moveUp: CoreStrings.text("Move up")
        case .moveDown: CoreStrings.text("Move down")
        }
    }

    /// Whether it removes something, which each app draws as such.
    public var isDestructive: Bool { self == .removeDownload || self == .removeFromPlaylist || self == .deletePlaylist }

    /// Said when a server refuses a favourite: a star that does not change,
    /// with nothing said, reads as a missed tap and gets tapped again.
    public static var favouriteRefused: String { CoreStrings.text("Couldn't update favourites") }
}

/// The facts about one entry that decide its menu.
public struct EntryActionContext: Sendable {
    public var isDownloaded = false
    public var isFavourite = false
    /// Whether the entry's server can store favourites at all.
    public var supportsFavourites = false
    /// Whether the entry's server can edit playlists: Navidrome only.
    public var supportsPlaylistEditing = false
    public var isFinished = false
    /// The page the entry is listed on, which the menu does not offer to
    /// go to: an album's own tracks have no "Go to album".
    public var page: MediaID?
    /// Whether `page` is a playlist the listener can edit, so a track on it
    /// offers Remove from playlist. Removing is a *position* in that list,
    /// which is why the page says so and the entry cannot.
    public var editsPage = false
    /// Whether the entry's server can find similar songs (`ServerStore
    /// .supportsRadio`): Start radio on a song or an artist.
    public var supportsRadio = false
    /// Whether the entry is a playlist the listener can rename and delete
    /// (`PlaylistAdding.canEdit`): offered from its row in the Library's
    /// list, not only from its page.
    public var editsEntry = false
    /// The row's place in `page` and how many rows there are, for Move up
    /// and Move down on a playlist the listener edits (`editsPage`): the
    /// reorder a screen reader can do, and the one Android has beside a
    /// swipe. A drag does the same on iOS.
    public var position: Int?
    public var count: Int?
    /// Which of the actions the screen can carry out; others are left out
    /// rather than offered and ignored.
    public var available: Set<EntryAction> = Set(EntryAction.allCases)

    public init(
        isDownloaded: Bool = false,
        isFavourite: Bool = false,
        supportsFavourites: Bool = false,
        supportsPlaylistEditing: Bool = false,
        isFinished: Bool = false,
        page: MediaID? = nil,
        editsPage: Bool = false,
        supportsRadio: Bool = false,
        editsEntry: Bool = false,
        position: Int? = nil,
        count: Int? = nil,
        available: Set<EntryAction> = Set(EntryAction.allCases)
    ) {
        self.isDownloaded = isDownloaded
        self.isFavourite = isFavourite
        self.supportsFavourites = supportsFavourites
        self.supportsPlaylistEditing = supportsPlaylistEditing
        self.isFinished = isFinished
        self.page = page
        self.editsPage = editsPage
        self.supportsRadio = supportsRadio
        self.editsEntry = editsEntry
        self.position = position
        self.count = count
        self.available = available
    }
}

extension MediaEntry {
    /// The long-press menu for this entry, in order. An entry offers only
    /// what makes sense for it: a podcast *show* has no audio to queue, and
    /// "download this show" means an unbounded number of episodes, which
    /// nobody means.
    public func actions(_ context: EntryActionContext) -> [EntryAction] {
        var actions: [EntryAction] = []
        // Queueing needs something to queue. A show or an author is a container.
        if isPlayable {
            actions += [.playNext, .addToQueue]
        }
        // Only for things with a position to clear: Navidrome keeps none for
        // music, so marking an album played would silently do nothing.
        if isPlayable, id.kind.resumesPosition {
            actions.append(context.isFinished ? .markUnplayed : .markPlayed)
        }
        // Not a genre: the server has nothing of that name to star, only a
        // word on its albums' tags.
        if context.supportsFavourites, role != .genre {
            actions.append(context.isFavourite ? .removeFromFavourites : .addToFavourites)
        }
        // A track or a whole album, where the server can honour it: a
        // playlist holds tracks, and Audiobookshelf has no editable playlists.
        // An album was left out, and a listener making a playlist from
        // records had to add twelve songs one at a time.
        if role == .track || role == .album, context.supportsPlaylistEditing {
            actions.append(.addToPlaylist)
        }
        // A track on a playlist of the listener's own moves and leaves from
        // here.
        if role == .track, context.editsPage {
            if let position = context.position, let count = context.count {
                if position > 0 { actions.append(.moveUp) }
                if position < count - 1 { actions.append(.moveDown) }
            }
            actions.append(.removeFromPlaylist)
        }
        // A radio from a song or an artist: Spotify's "Go to song radio".
        if role == .track || role == .artist, context.supportsRadio {
            actions.append(.startRadio)
        }
        // A playlist or an album is a bounded, curated container; a show, an
        // artist, an author or a series can hold far more than anyone
        // downloading it meant.
        if isPlayable || role == .album || role == .playlist {
            actions.append(context.isDownloaded ? .removeDownload : .download)
        }
        // Where it comes from, last. A search for an artist can find only
        // their songs, which led nowhere (tester, 2026-10-25).
        for action in [EntryAction.goToAlbum, .goToArtist] {
            if let target = destination(for: action), target.id != context.page {
                actions.append(action)
            }
        }
        // A playlist of the listener's own, from its row: Rename, and Delete
        // last of all, as on its page.
        if role == .playlist, context.editsEntry {
            actions += [.renamePlaylist, .deletePlaylist]
        }
        return actions.filter(context.available.contains)
    }

    /// The page a Go to action opens: a track's album, a track's or an
    /// album's artist (`albumEntry`, `maker`), when the server named them.
    public func destination(for action: EntryAction) -> MediaEntry? {
        switch action {
        case .goToAlbum: albumEntry
        case .goToArtist: role == .track || role == .album ? maker : nil
        default: nil
        }
    }
}

/// What carrying out a menu action came to: something to say, a download's
/// outcome (which has its own words and its own paywall), or nothing.
public enum EntryActionResult: Equatable, Sendable {
    case said(String)
    case download(DownloadRequestOutcome)
    case nothing
}

extension AppServices {
    /// The facts for an entry's menu that Core knows; the favourite flag is
    /// the screen's, from the store that holds the entry.
    public func actionContext(for entry: MediaEntry, isFavourite: Bool, page: MediaID? = nil, editsPage: Bool = false, position: Int? = nil, count: Int? = nil, available: Set<EntryAction>) -> EntryActionContext {
        EntryActionContext(
            isDownloaded: downloads.isDownloaded(entry.id),
            isFavourite: isFavourite,
            supportsFavourites: servers.supportsFavourites(for: entry.id.kind),
            supportsPlaylistEditing: servers.supportsPlaylistEditing(for: entry.id.kind),
            isFinished: progress.progress(for: entry.id)?.isFinished ?? false,
            page: page,
            editsPage: editsPage,
            supportsRadio: servers.supportsRadio(for: entry.id.kind),
            editsEntry: PlaylistAdding.canEdit(entry, servers: servers),
            position: position,
            count: count,
            available: available
        )
    }

    /// Carries out a menu action, apart from favourites, Add to playlist,
    /// Remove from playlist and the Go to actions, which belong to the
    /// screen's store, its sheet, its own list and its navigation.
    ///
    /// - Parameter children: a container's contents, for downloading an album
    ///   or a playlist from a list.
    public func perform(
        _ action: EntryAction,
        on entry: MediaEntry,
        children: @escaping () async throws -> [MediaEntry] = { [] }
    ) async -> EntryActionResult {
        switch action {
        case .playNext:
            prepareForPlayback()
            await player.playNextOrStart(entry)
            return .said(CoreStrings.text("Playing next"))
        case .addToQueue:
            prepareForPlayback()
            await player.addToQueueOrStart(entry)
            return .said(CoreStrings.text("Added to queue"))
        case .markPlayed, .markUnplayed:
            // Said, as well as done: on a show's page Mark as played sat
            // beside Download, and a tap on the wrong one marked an episode
            // played with nothing to say it had (seen 2026-09-26).
            let finished = action == .markPlayed
            await progress.setFinished(finished, for: entry.id, duration: entry.duration)
            return .said(finished ? CoreStrings.text("Marked as played") : CoreStrings.text("Marked as unplayed"))
        case .download, .removeDownload:
            let outcome = await downloads.toggle(
                entry,
                children: children,
                resolve: { [servers] entry in
                    guard let server = servers.server(providing: entry.id.kind) else { throw ServerError.notAuthenticated }
                    return try await server.downloadItem(for: entry)
                }
            )
            return .download(outcome)
        case .startRadio:
            return await startRadio(from: entry)
        case .addToFavourites, .removeFromFavourites, .addToPlaylist, .removeFromPlaylist, .goToAlbum, .goToArtist,
             .renamePlaylist, .deletePlaylist, .moveUp, .moveDown:
            return .nothing
        }
    }
}

// MARK: - Radio and Shuffle all

extension AppServices {
    /// What a radio with nothing in it says: never a silent tap.
    public static var nothingSimilar: String { CoreStrings.text("Nothing similar on your server") }
    public static var couldNotReachServer: String { CoreStrings.text("Can't reach your server") }
    public static var shuffleAllTitle: String { CoreStrings.text("Shuffle all") }

    /// Start radio: the song itself first, then what the server finds like
    /// it (an artist's radio is all theirs and their neighbours'). Said when
    /// the server has nothing similar, or cannot be reached.
    public func startRadio(from entry: MediaEntry) async -> EntryActionResult {
        guard let server = servers.server(providing: entry.id.kind) else { return .said(Self.couldNotReachServer) }
        let similar: [MediaEntry]
        do {
            similar = try await server.similarSongs(to: entry.id, count: 50).filter(\.isPlayable)
        } catch {
            return .said(Self.couldNotReachServer)
        }
        guard !similar.isEmpty else { return .said(Self.nothingSimilar) }
        let queue = (entry.isPlayable ? [entry] : []) + similar.filter { $0.id != entry.id }
        prepareForPlayback()
        await player.play(entries: queue, startingAt: 0)
        return .nothing
    }

    /// Shuffle all: a hundred songs the server picked at random, played
    /// from the first. Said when the server cannot be reached or has none.
    public func shuffleAll() async -> EntryActionResult {
        guard let server = servers.server(providing: .music) else { return .said(Self.couldNotReachServer) }
        let songs: [MediaEntry]
        do {
            songs = try await server.randomSongs(count: 100).filter(\.isPlayable)
        } catch {
            return .said(Self.couldNotReachServer)
        }
        guard !songs.isEmpty else { return .said(CoreStrings.text("Nothing to play on your server")) }
        prepareForPlayback()
        await player.play(entries: songs, startingAt: 0)
        return .nothing
    }
}
