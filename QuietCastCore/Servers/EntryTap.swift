import Foundation

/// What a tap on an entry does, wherever a list of them is drawn.
///
/// Decided here rather than in each list, because each list used to decide
/// for itself (`LibraryView`, `SearchView`, `HomeView`) and the Android app
/// would have been a fourth copy. Two rules hold everywhere:
///
/// - **A book opens, despite being playable.** It is twenty hours long with
///   fifty chapters, a blurb and a narrator; a tap that dropped you into hour
///   one with no way to look first was the odd one out. An album of the same
///   length opens; so does a podcast.
/// - **A track plays.** It has nothing to open.
///
/// And one that differs by where the list is:
///
/// - **An episode opens its show when browsing, and plays when searching.**
///   Library's episode lists are always Latest or Unplayed, a shelf of things
///   not yet started, and Home's New episodes is the same; there the show is
///   what a listener wants to see. A search result is a thing asked for by
///   name.
public enum EntryTap: Equatable, Sendable {
    case play
    /// Open this entry's page. Not always the entry tapped: an episode
    /// opens its show.
    case open(MediaEntry)

    public enum Context: Sendable {
        /// The Library and Home's shelves.
        case browsing
        /// Search results.
        case searching
    }
}

extension MediaEntry {
    public func tap(in context: EntryTap.Context) -> EntryTap {
        switch role {
        case .track:
            return .play
        case .episode:
            switch context {
            case .searching: return .play
            // `podcastShowEntry` is never nil for an episode; the fallback
            // keeps this total.
            case .browsing: return .open(podcastShowEntry ?? self)
            }
        case .book, .album, .artist, .playlist, .podcast, .author, .series, .genre:
            return .open(self)
        }
    }
}
