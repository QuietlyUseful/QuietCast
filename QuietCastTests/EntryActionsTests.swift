import Foundation
import Testing
@testable import QuietCastCore

/// The long-press menu's rules, which both apps draw from (`EntryAction`).
@Suite("What a long press offers")
struct EntryActionsTests {
    private func entry(_ kind: MediaKind, _ role: MediaEntry.Role) -> MediaEntry {
        MediaEntry(id: MediaID(serverID: UUID(), kind: kind, remoteID: "x"), role: role, title: "A")
    }

    @Test("A podcast show offers nothing to queue and no download")
    func showIsAContainer() {
        let actions = entry(.podcast, .podcast).actions(EntryActionContext())
        #expect(!actions.contains(.playNext))
        #expect(!actions.contains(.download))
    }

    @Test("An episode queues, marks played and downloads")
    func episode() {
        #expect(entry(.podcast, .episode).actions(EntryActionContext()) == [.playNext, .addToQueue, .markPlayed, .download])
    }

    @Test("Music is never marked played: Navidrome keeps no position")
    func musicHasNoPlayed() {
        let actions = entry(.music, .track).actions(EntryActionContext())
        #expect(!actions.contains(.markPlayed) && !actions.contains(.markUnplayed))
    }

    @Test("An album or a playlist downloads; an artist does not")
    func boundedContainers() {
        #expect(entry(.music, .album).actions(EntryActionContext()).contains(.download))
        #expect(entry(.music, .playlist).actions(EntryActionContext()).contains(.download))
        #expect(!entry(.music, .artist).actions(EntryActionContext()).contains(.download))
    }

    @Test("Add to playlist for a track or an album, where the server can edit playlists")
    func playlists() {
        let editing = EntryActionContext(supportsPlaylistEditing: true)
        #expect(entry(.music, .track).actions(editing).contains(.addToPlaylist))
        // An album goes in whole (1.3, the tester's playlist complaint).
        #expect(entry(.music, .album).actions(editing).contains(.addToPlaylist))
        #expect(!entry(.music, .artist).actions(editing).contains(.addToPlaylist))
        #expect(!entry(.music, .track).actions(EntryActionContext()).contains(.addToPlaylist))
    }

    @Test("Each toggle says which way it goes")
    func toggles() {
        let context = EntryActionContext(isDownloaded: true, isFavourite: true, supportsFavourites: true, isFinished: true)
        let actions = entry(.audiobook, .book).actions(context)
        #expect(actions.contains(.markUnplayed) && actions.contains(.removeFromFavourites) && actions.contains(.removeDownload))
    }

    @Test("Only what the screen can carry out is offered")
    func available() {
        let context = EntryActionContext(available: [.download, .removeDownload])
        #expect(entry(.music, .track).actions(context) == [.download])
    }

    /// A song as `search3` names it: its album and its artist by id.
    private func song() -> MediaEntry {
        var song = MediaEntry(
            id: MediaID(serverID: UUID(), kind: .music, remoteID: "s1"),
            role: .track,
            title: "Beautiful Crazy",
            subtitle: "Luke Combs",
            parentID: "ar1"
        )
        song.albumID = "al1"
        song.album = "This One's for You"
        return song
    }

    @Test("A song leads to its album and its artist, last")
    func songGoesTo() {
        let song = song()
        let actions = song.actions(EntryActionContext())
        #expect(actions.suffix(2) == [.goToAlbum, .goToArtist])
        #expect(song.destination(for: .goToAlbum)?.id.remoteID == "al1")
        #expect(song.destination(for: .goToAlbum)?.role == .album)
        #expect(song.destination(for: .goToArtist)?.id.remoteID == "ar1")
        #expect(song.destination(for: .goToArtist)?.role == .artist)
    }

    @Test("Not to the page the menu is on")
    func notToItsOwnPage() {
        let song = song()
        let onAlbum = song.actions(EntryActionContext(page: song.destination(for: .goToAlbum)?.id))
        #expect(!onAlbum.contains(.goToAlbum) && onAlbum.contains(.goToArtist))
        let onArtist = song.actions(EntryActionContext(page: song.destination(for: .goToArtist)?.id))
        #expect(onArtist.contains(.goToAlbum) && !onArtist.contains(.goToArtist))
    }

    @Test("Nowhere the server did not name, and never a book's author as an artist")
    func onlyNamedPages() {
        #expect(!entry(.music, .track).actions(EntryActionContext()).contains(.goToArtist))
        #expect(!entry(.music, .track).actions(EntryActionContext()).contains(.goToAlbum))
        let book = MediaEntry(id: MediaID(serverID: UUID(), kind: .audiobook, remoteID: "b"), role: .book, title: "B", subtitle: "Author", parentID: "au")
        #expect(!book.actions(EntryActionContext()).contains(.goToArtist))
    }

    @Test("Not on a screen that cannot open a page")
    func goToNeedsNavigation() {
        let actions = song().actions(EntryActionContext(available: Set(EntryAction.allCases).subtracting([.goToAlbum, .goToArtist])))
        #expect(!actions.contains(.goToAlbum) && !actions.contains(.goToArtist))
    }
}
