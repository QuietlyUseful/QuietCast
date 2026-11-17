import Foundation

/// How a collection page draws what is in it: an artist's albums, an album's
/// tracks, a show's episodes, a series' books.
///
/// Was decided in iOS's `CollectionDetailView`; here so the Android page
/// draws the same thing.
public enum CollectionLayout: Equatable, Sendable {
    /// A grid of covers, each opening its own page: an artist's albums, an
    /// author's or a series' books.
    ///
    /// **A book opens, never plays, from here too.** Series and author pages
    /// used to fall through to the track list, so a tap started twenty hours
    /// of audio: the same jolt `EntryTap` stops in the Library.
    case covers
    /// Rows that play: an album's or a playlist's tracks, a show's episodes.
    case tracks

    public init(children: [MediaEntry]) {
        self = children.contains { $0.role == .album || $0.role == .book } ? .covers : .tracks
    }

    /// The number beside a row in `.tracks`, from 1, or nil for none.
    ///
    /// **The position in this list, not the server's track number.**
    /// `MediaEntry.ordinal` is whatever the file's metadata says, so a
    /// one-track album pulled out of a compilation showed a lone row numbered
    /// "12", counting something the listener cannot see. The server's number
    /// is only right when the list is the whole record, which is exactly when
    /// it agrees with the position anyway. Music only: an episode's number is
    /// not its place on the page.
    public static func number(at position: Int, under parent: MediaEntry) -> Int? {
        parent.id.kind == .music ? position + 1 : nil
    }

    /// Whether Play has a Shuffle beside it: the phone's page on both
    /// platforms, and the car's (`CarPlayContent.actions`).
    ///
    /// - **Music only.** Rearranging a podcast feed scrambles something whose
    ///   order is the point. Android offered it on every show until this
    ///   decided for it.
    /// - **Two tracks or more.** A single has one order, and the button was
    ///   only something more to read (seen in the car, 19 Oct 2026).
    ///   `hasMore`: the list is only the first page of a longer one, so one
    ///   track loaded is not one track.
    public static func offersShuffle(_ children: [MediaEntry], hasMore: Bool) -> Bool {
        if offersPlayOfAlbums(children) { return true }
        let playable = children.filter(\.isPlayable)
        guard !playable.isEmpty, playable.allSatisfy({ $0.role == .track }) else { return false }
        return playable.count > 1 || hasMore
    }

    /// Whether the page leads with Play (and Shuffle, `offersShuffle`): a
    /// page of tracks or episodes, or an artist's albums, which Spotify and
    /// Apple Music both play from the top of the artist's page and this app
    /// did not, on either platform. Never a grid of books: twenty hours of
    /// audio is not something to start from a header.
    public static func offersPlay(_ children: [MediaEntry]) -> Bool {
        (CollectionLayout(children: children) == .tracks && children.contains(where: \.isPlayable))
            || offersPlayOfAlbums(children)
    }

    /// An artist's page: every child an album, so Play means all of them,
    /// album by album, and Shuffle means across them (`AppServices.playAll`).
    static func offersPlayOfAlbums(_ children: [MediaEntry]) -> Bool {
        !children.isEmpty && children.allSatisfy { $0.role == .album && $0.id.kind == .music }
    }
}
