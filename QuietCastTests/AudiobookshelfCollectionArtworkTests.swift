import Foundation
import Testing
@testable import QuietCastCore

/// A series and an author carry a picture (forensic audit V4).
///
/// Audiobooks, Series was a grid of coloured letter tiles although every
/// series in the response already carries its books, covers and all; authors
/// were the same, although Audiobookshelf keeps an image for most of them.
/// The shapes below were read from `audiobooks.dev` (Audiobookshelf 2.36.1) on
/// 2026-09-27: series books arrive whole and in reading order, and 7 of 9
/// authors had an `imagePath`.
struct AudiobookshelfCollectionArtworkTests {

    private let serverID = UUID(uuidString: "5B3F2C1A-0000-4000-8000-0000000000B4")!

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    @Test("A series shows the cover of its first book that has one")
    func seriesTakesItsFirstCover() throws {
        let response = try decode(ABSSeriesResponse.self, """
        {"total": 1, "results": [{"id": "ser-1", "name": "Aesop's Fables", "books": [
          {"id": "bk-no-cover", "media": {"metadata": {"title": "Volume 1"}}},
          {"id": "bk-2", "media": {"coverPath": "/metadata/items/bk-2/cover.jpg", "metadata": {"title": "Volume 2"}}},
          {"id": "bk-3", "media": {"coverPath": "/metadata/items/bk-3/cover.jpg", "metadata": {"title": "Volume 3"}}}
        ]}]}
        """)

        let entries = AudiobookshelfServer.seriesEntries(from: response, serverID: serverID)

        #expect(entries.count == 1)
        #expect(entries[0].role == .series)
        #expect(entries[0].artwork == .remote(MediaID(serverID: serverID, kind: .audiobook, remoteID: "bk-2")))
        #expect(entries[0].childCount == 3)
    }

    @Test("A series whose books have no cover still asks for the first book's")
    func seriesWithoutCoverPathsFallsBackToTheFirstBook() throws {
        // `coverPath` is what the server says it has; asking for the first
        // book's cover anyway costs one request and is answered with the
        // server's own placeholder, which is better than a letter tile.
        let response = try decode(ABSSeriesResponse.self, """
        {"results": [{"id": "ser-2", "name": "Moral Letters", "books": [{"id": "bk-a"}, {"id": "bk-b"}]}]}
        """)
        let entries = AudiobookshelfServer.seriesEntries(from: response, serverID: serverID)
        #expect(entries[0].artwork == .remote(MediaID(serverID: serverID, kind: .audiobook, remoteID: "bk-a")))
    }

    @Test("A series with no books inline has no cover to offer")
    func seriesWithoutBooksHasNoCover() throws {
        let response = try decode(ABSSeriesResponse.self, """
        {"results": [{"id": "ser-3", "name": "Empty"}]}
        """)
        let entries = AudiobookshelfServer.seriesEntries(from: response, serverID: serverID)
        #expect(entries[0].artwork == .none)
    }

    @Test("An author with an image shows it; one without draws the placeholder")
    func authorsCarryTheirImage() throws {
        let response = try decode(ABSAuthorsResponse.self, """
        {"authors": [
          {"id": "au-1", "name": "Marion Zimmer Bradley", "numBooks": 1, "imagePath": "/metadata/authors/au-1.jpg"},
          {"id": "au-2", "name": "Scott Hemphill", "numBooks": 1, "imagePath": null}
        ]}
        """)

        let entries = AudiobookshelfServer.authorEntries(from: response, serverID: serverID)

        #expect(entries.map(\.title) == ["Marion Zimmer Bradley", "Scott Hemphill"])
        #expect(entries[0].artwork == .remote(AudiobookshelfServer.authorImageID(serverID: serverID, authorID: "au-1")))
        #expect(entries[1].artwork == .none)
    }

    @Test("An author's image reference is told apart from a book's cover")
    func authorImageReferenceIsDistinct() {
        // Both are `.remote` tokens under the audiobook kind, and the resolver
        // decides the path from the token alone, so the two must not collide.
        let author = AudiobookshelfServer.authorImageID(serverID: serverID, authorID: "au-1")
        let book = MediaID(serverID: serverID, kind: .audiobook, remoteID: "au-1")
        #expect(author != book)
        #expect(AudiobookshelfServer.isAuthorImage(author))
        #expect(!AudiobookshelfServer.isAuthorImage(book))
    }
}
