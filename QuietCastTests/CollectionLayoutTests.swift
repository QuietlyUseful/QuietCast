import Foundation
import Testing
@testable import QuietCastCore

struct CollectionLayoutTests {
    private let server = UUID()

    private func entry(_ role: MediaEntry.Role, kind: MediaKind) -> MediaEntry {
        MediaEntry(
            id: MediaID(serverID: server, kind: kind, remoteID: UUID().uuidString),
            role: role,
            title: "Title"
        )
    }

    @Test
    func anArtistsAlbumsAreCovers() {
        #expect(CollectionLayout(children: [entry(.album, kind: .music), entry(.album, kind: .music)]) == .covers)
    }

    /// A series or an author's page: books open, they do not play.
    @Test
    func booksAreCovers() {
        #expect(CollectionLayout(children: [entry(.book, kind: .audiobook)]) == .covers)
    }

    @Test
    func tracksAndEpisodesAreRows() {
        #expect(CollectionLayout(children: [entry(.track, kind: .music)]) == .tracks)
        #expect(CollectionLayout(children: [entry(.episode, kind: .podcast)]) == .tracks)
        #expect(CollectionLayout(children: []) == .tracks)
    }

    /// The lone track from a compilation, numbered 12 by its file.
    @Test
    func musicIsNumberedByPositionNotByItsFile() {
        let album = entry(.album, kind: .music)
        #expect(CollectionLayout.number(at: 0, under: album) == 1)
        #expect(CollectionLayout.number(at: 4, under: album) == 5)
    }

    @Test
    func episodesAndChaptersAreNotNumbered() {
        #expect(CollectionLayout.number(at: 0, under: entry(.podcast, kind: .podcast)) == nil)
        #expect(CollectionLayout.number(at: 0, under: entry(.series, kind: .audiobook)) == nil)
    }

    @Test("An album shuffles; a single does not, unless more of it is still to load")
    func shuffleNeedsTwoTracks() {
        let track = entry(.track, kind: .music)
        #expect(CollectionLayout.offersShuffle([track, track, track], hasMore: false))
        // Seen in the car, 19 Oct 2026: a single offered Shuffle.
        #expect(!CollectionLayout.offersShuffle([track], hasMore: false))
        // The first page of a long playlist is not a single.
        #expect(CollectionLayout.offersShuffle([track], hasMore: true))
    }

    @Test("Episodes, books and an empty page never shuffle")
    func shuffleIsMusicOnly() {
        let episode = entry(.episode, kind: .podcast)
        #expect(!CollectionLayout.offersShuffle([episode, episode, episode], hasMore: true))
        let book = entry(.book, kind: .audiobook)
        #expect(!CollectionLayout.offersShuffle([book, book], hasMore: false))
        #expect(!CollectionLayout.offersShuffle([], hasMore: true))
    }
}
