import Testing
@testable import QuietCastCore

/// The quiet player's budget (1.4): four round buttons at most, the last of
/// them More, and nothing the player offered before taken away.
@Suite("What a player offers under its transport, and behind More")
struct PlayerActionsTests {

    /// Every combination of what a server and an item can offer.
    private static var everyOffer: [PlayerActions] {
        var all: [PlayerActions] = []
        for kind in MediaKind.allCases {
            for bits in 0..<32 {
                all.append(PlayerActions(
                    kind: kind,
                    storesFavourites: bits & 1 != 0,
                    hasChapters: bits & 2 != 0,
                    offersBookmarks: bits & 4 != 0,
                    hasLyrics: bits & 8 != 0,
                    offersAddToPlaylist: bits & 16 != 0
                ))
            }
        }
        return all
    }

    private func everything(_ kind: MediaKind) -> PlayerActions {
        PlayerActions(
            kind: kind, storesFavourites: true, hasChapters: true, offersBookmarks: true,
            hasLyrics: true, offersAddToPlaylist: true
        )
    }

    @Test("A row never holds more than four, and its last is More")
    func rowIsWithinItsBudget() {
        #expect(Self.everyOffer.count == MediaKind.allCases.count * 32)
        for actions in Self.everyOffer {
            #expect(actions.row.count <= PlayerActions.rowLimit)
            #expect(actions.row.last == .more)
            #expect(actions.row.filter { $0 == .more }.count == 1)
            #expect(!actions.more.contains(.more))
        }
    }

    @Test("Nothing is in the row and in the menu, or anywhere twice")
    func nothingIsOfferedTwice() {
        for actions in Self.everyOffer {
            let all = actions.row + actions.more
            #expect(Set(all).count == all.count)
        }
    }

    /// What 1.4's players had under their transport before this, by kind,
    /// where the server and the item allow each. The speaker button moved to
    /// the bar and is not an action here.
    @Test("Everything the music player offered is still reachable")
    func musicKeepsEverything() {
        let actions = everything(.music)
        let before: Set<PlayerActions.Action> = [.speed, .sleep, .download, .favourite, .addToPlaylist, .lyrics]
        #expect(before.isSubset(of: actions.reachable))
        #expect(actions.row == [.favourite, .download, .sleep, .more])
    }

    @Test("Everything the book player offered is still reachable, the list of bookmarks without a long press")
    func bookKeepsEverything() {
        let actions = everything(.audiobook)
        let before: Set<PlayerActions.Action> = [.chapters, .speed, .sleep, .addBookmark, .bookmarks, .markPlayed, .download]
        #expect(before.isSubset(of: actions.reachable))
        #expect(actions.row == [.chapters, .speed, .sleep, .more])
        #expect(actions.more.contains(.bookmarks))
    }

    @Test("Everything the podcast player offered is still reachable")
    func podcastKeepsEverything() {
        let actions = PlayerActions(
            kind: .podcast, storesFavourites: false, hasChapters: true, offersBookmarks: false,
            hasLyrics: false, offersAddToPlaylist: false
        )
        let before: Set<PlayerActions.Action> = [.chapters, .speed, .sleep, .markPlayed, .download]
        #expect(before.isSubset(of: actions.reachable))
        #expect(actions.row == [.chapters, .speed, .sleep, .more])
    }

    @Test("A server with no favourites leaves no star, and nothing takes its place")
    func noFavouritesNoStar() {
        let actions = PlayerActions(
            kind: .music, storesFavourites: false, hasChapters: false, offersBookmarks: false,
            hasLyrics: false, offersAddToPlaylist: false
        )
        #expect(actions.row == [.download, .sleep, .more])
        #expect(actions.more == [.speed])
    }

    @Test("A book with no chapters keeps the button, dimmed; an episode with none has no button")
    func chaptersWhereThereAreNone() {
        let book = PlayerActions(
            kind: .audiobook, storesFavourites: false, hasChapters: false, offersBookmarks: true,
            hasLyrics: false, offersAddToPlaylist: false
        )
        #expect(book.row.first == .chapters)
        #expect(book.chaptersAreEmpty)

        let episode = PlayerActions(
            kind: .podcast, storesFavourites: false, hasChapters: false, offersBookmarks: false,
            hasLyrics: false, offersAddToPlaylist: false
        )
        #expect(!episode.row.contains(.chapters))
        #expect(!episode.chaptersAreEmpty)
        #expect(episode.row == [.speed, .sleep, .more])
    }

    @Test("Bookmarks are offered only where the server keeps them")
    func bookmarksOnlyWhereKept() {
        let without = PlayerActions(
            kind: .audiobook, storesFavourites: false, hasChapters: true, offersBookmarks: false,
            hasLyrics: false, offersAddToPlaylist: false
        )
        #expect(!without.reachable.contains(.addBookmark))
        #expect(!without.reachable.contains(.bookmarks))
        #expect(without.more == [.download, .markPlayed])
    }
}
