import Foundation

extension MediaEntry {
    /// Whoever made this, as a page the Library can open: a track's or an
    /// album's artist, a book's author, an episode's show.
    ///
    /// `nil` when the server did not name them by id, and never inferred from
    /// a name: Subsonic omits `artistId` on compilations, and a guess would
    /// send "Go to artist" to whichever artist happened to share it.
    /// Audiobookshelf's library listing gives an author's name and not their
    /// id, so a book browsed from it has no author to open.
    public var maker: MediaEntry? {
        switch role {
        case .track, .album:
            guard let artistID = parentID, let name = subtitle, !name.isEmpty else { return nil }
            return MediaEntry(
                id: MediaID(serverID: id.serverID, kind: .music, remoteID: artistID),
                role: .artist,
                title: name
            )
        case .book:
            guard let authorID = parentID, let name = subtitle, !name.isEmpty else { return nil }
            return MediaEntry(
                id: MediaID(serverID: id.serverID, kind: .audiobook, remoteID: authorID),
                role: .author,
                title: name
            )
        case .episode:
            return podcastShowEntry
        case .artist, .playlist, .podcast, .author, .series, .genre:
            return nil
        }
    }

    /// The album a track is on, as a page the Library can open, with the
    /// track's cover and artist to draw its header before it has loaded.
    /// `nil` unless the server gave both the album's id and its name.
    public var albumEntry: MediaEntry? {
        guard role == .track, let albumID, let name = album, !name.isEmpty else { return nil }
        return MediaEntry(
            id: MediaID(serverID: id.serverID, kind: .music, remoteID: albumID),
            role: .album,
            title: name,
            subtitle: subtitle,
            artwork: artwork,
            parentID: parentID
        )
    }
}

/// Where the player's two lines of text lead.
///
/// The title goes to what the item is part of, the line under it to whoever
/// made it: a track's album and artist, a book's own page and its author, an
/// episode's show. It is how Apple Music and Spotify both work, and the player
/// had none of it (tracker P3.3b). One decision, so the music player and the
/// spoken player cannot disagree, and a test can hold it.
public struct PlayerLinks: Equatable, Sendable {
    /// Where the title leads, if anywhere.
    public let title: MediaEntry?
    /// Where the line under the title leads, if anywhere.
    public let subtitle: MediaEntry?

    /// - Parameters:
    ///   - entry: the queue's current entry, which carries most of the ids.
    ///   - item: what is loaded, for the one id an entry can lack and an item
    ///     can have: an Audiobookshelf book's author, which only its play
    ///     session names (`PlaybackItem.makerID`). Read only while the item
    ///     **is** that entry: the queue moves on before the item is resolved,
    ///     and an id from the previous book would open the wrong author.
    public init(current entry: MediaEntry?, item: PlaybackItem?) {
        switch entry?.role {
        case .track:
            title = entry?.albumEntry
            subtitle = entry?.maker
        case .book:
            // Its own page: the chapters, the progress, the download.
            title = entry
            subtitle = entry?.maker ?? entry.flatMap { Self.author(of: $0, from: item) }
        case .episode:
            // The show is already the line under it; one link is enough.
            title = nil
            subtitle = entry?.maker
        default:
            title = nil
            subtitle = nil
        }
    }

    /// The menu's words for a link: "Go to album", "Go to author". iOS's
    /// `PlayerTitles` has its own copy as `Text`; Android's player draws
    /// these.
    public static func label(for destination: MediaEntry) -> String {
        switch destination.role {
        case .album: EntryAction.goToAlbum.title
        case .artist: EntryAction.goToArtist.title
        case .book: CoreStrings.text("Go to book")
        case .author: CoreStrings.text("Go to author")
        case .podcast: CoreStrings.text("Go to show")
        case .track, .playlist, .episode, .series, .genre: destination.title
        }
    }

    /// The links in the menu's order, title's first.
    public var destinations: [MediaEntry] { [title, subtitle].compactMap { $0 } }

    private static func author(of book: MediaEntry, from item: PlaybackItem?) -> MediaEntry? {
        guard let item, item.id == book.id,
              let authorID = item.makerID,
              let name = book.subtitle ?? item.subtitle, !name.isEmpty
        else { return nil }
        return MediaEntry(
            id: MediaID(serverID: book.id.serverID, kind: .audiobook, remoteID: authorID),
            role: .author,
            title: name
        )
    }
}
