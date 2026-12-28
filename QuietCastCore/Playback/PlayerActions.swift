import Foundation

/// What a player offers under its transport, and what is one step away
/// behind More (1.4, the quiet player).
///
/// **The row had grown to six round buttons on a book and five on a song**,
/// each added for a good reason, and together they were what a listener on a
/// real phone called too busy (28 December 2026): eighteen things to press
/// under one cover. The row now holds four at most, the last of them More,
/// and everything that left it is in More's menu. Nothing was taken away,
/// and `PlayerActionsTests` holds that: every action the 1.4 player offered
/// is in `row` or in `more` for its kind.
///
/// **One place for each action, by kind.** Whether a control is in the row
/// does not depend on what happens to be loaded, with one exception a
/// listener would expect: a podcast episode with no chapters has no Chapters
/// button, where a book with none keeps it, dimmed, since a book is expected
/// to have them and the gap would read as a fault.
///
/// A rule here and not in a view, so the iPhone's two players cannot come to
/// disagree, and so Android's can take the same answer when its player is
/// next worked on. Where each control leads, and its words, are the view's.
public struct PlayerActions: Equatable, Sendable {

    public enum Action: String, Sendable, Hashable, CaseIterable {
        /// Star the playing song, where its server keeps favourites.
        case favourite
        case download
        case sleep
        case chapters
        case speed
        /// The song into a playlist, where the server edits them.
        case addToPlaylist
        case lyrics
        /// A bookmark here, now. One tap, as it was in the row.
        case addBookmark
        /// The list of them. It was behind a long press on the button that
        /// makes them, and nowhere else: a hidden gesture as the only route.
        case bookmarks
        /// Mark played, or unplayed.
        case markPlayed
        /// The menu itself. Always last in a row, never in `more`.
        case more
    }

    /// The most a row holds, More included.
    public static let rowLimit = 4

    /// Under the transport, in order. At most `rowLimit`, ending in `.more`.
    public let row: [Action]
    /// In More's menu, in order: the actions. Where the titles lead
    /// (`PlayerLinks`) and what the file is follow them, drawn by the view.
    public let more: [Action]
    /// Chapters is in the row and has nothing to open: drawn dimmed.
    public let chaptersAreEmpty: Bool

    /// - Parameters:
    ///   - storesFavourites: the playing item's server keeps favourites
    ///     (`PlaybackController.currentFavourite != nil`).
    ///   - hasChapters: the item has at least one chapter.
    ///   - offersBookmarks: `PlayerDisplay.offersBookmarks`.
    ///   - hasLyrics: the server answered with lyrics for this song.
    ///   - offersAddToPlaylist: the server edits playlists and this is a song.
    public init(
        kind: MediaKind,
        storesFavourites: Bool,
        hasChapters: Bool,
        offersBookmarks: Bool,
        hasLyrics: Bool,
        offersAddToPlaylist: Bool
    ) {
        var row: [Action] = []
        var more: [Action] = []
        switch kind {
        case .music:
            if storesFavourites { row.append(.favourite) }
            row += [.download, .sleep]
            more.append(.speed)
            if offersAddToPlaylist { more.append(.addToPlaylist) }
            if hasLyrics { more.append(.lyrics) }
            chaptersAreEmpty = false
        case .audiobook:
            row += [.chapters, .speed, .sleep]
            more.append(.download)
            if offersBookmarks { more += [.addBookmark, .bookmarks] }
            more.append(.markPlayed)
            chaptersAreEmpty = !hasChapters
        case .podcast:
            if hasChapters { row.append(.chapters) }
            row += [.speed, .sleep]
            more.append(.download)
            if offersBookmarks { more += [.addBookmark, .bookmarks] }
            more.append(.markPlayed)
            chaptersAreEmpty = false
        }
        row.append(.more)
        self.row = row
        self.more = more
    }

    /// Everything a listener can reach from this player's row and its menu.
    public var reachable: Set<Action> { Set(row).union(more) }
}
