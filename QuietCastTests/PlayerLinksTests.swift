import Foundation
import Testing
@testable import QuietCastCore

/// Where the player's title and the line under it lead (tracker P3.3b).
@Suite("The player's title and artist lead somewhere", .serialized)
struct PlayerLinksTests {

    private let server = UUID()

    private func track(albumID: String? = "al-1", album: String? = "Harbour Lights", artistID: String? = "ar-1") -> MediaEntry {
        var entry = MediaEntry(
            id: MediaID(serverID: server, kind: .music, remoteID: "so-1"),
            role: .track,
            title: "First Ferry",
            subtitle: "Low Tide Radio",
            artwork: .remote(MediaID(serverID: server, kind: .music, remoteID: "al-1")),
            parentID: artistID
        )
        entry.album = album
        entry.albumID = albumID
        return entry
    }

    @Test("A track's title opens its album, and the line under it its artist")
    func track() throws {
        let links = PlayerLinks(current: track(), item: nil)
        let album = try #require(links.title)
        #expect(album.role == .album)
        #expect(album.id == MediaID(serverID: server, kind: .music, remoteID: "al-1"))
        #expect(album.title == "Harbour Lights")
        // Drawn before the page loads, so it has the cover and the artist.
        #expect(album.artwork == track().artwork)
        #expect(album.subtitle == "Low Tide Radio")

        let artist = try #require(links.subtitle)
        #expect(artist.role == .artist)
        #expect(artist.id == MediaID(serverID: server, kind: .music, remoteID: "ar-1"))
        #expect(artist.title == "Low Tide Radio")
    }

    /// `nil` is "not known": a compilation track has no `artistId`, and an
    /// entry saved before album ids were kept has none either. Nothing is
    /// guessed from a name.
    @Test("Without an id there is no link, never a guess")
    func missingIDs() {
        #expect(PlayerLinks(current: track(albumID: nil), item: nil).title == nil)
        #expect(PlayerLinks(current: track(album: nil), item: nil).title == nil)
        #expect(PlayerLinks(current: track(artistID: nil), item: nil).subtitle == nil)
        #expect(PlayerLinks(current: nil, item: nil) == PlayerLinks(current: nil, item: nil))
        #expect(PlayerLinks(current: nil, item: nil).title == nil)
    }

    @Test("A book's title opens the book, and its author when the server named them")
    func book() throws {
        let named = MediaEntry(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-1"),
            role: .book,
            title: "Treasure Island",
            subtitle: "Robert Louis Stevenson",
            parentID: "au-1"
        )
        let links = PlayerLinks(current: named, item: nil)
        #expect(links.title == named)
        let author = try #require(links.subtitle)
        #expect(author.role == .author)
        #expect(author.id == MediaID(serverID: server, kind: .audiobook, remoteID: "au-1"))

        // Audiobookshelf's library listing gives a name and no id.
        let unnamed = MediaEntry(
            id: named.id, role: .book, title: named.title, subtitle: named.subtitle
        )
        #expect(PlayerLinks(current: unnamed, item: nil).title == unnamed)
        #expect(PlayerLinks(current: unnamed, item: nil).subtitle == nil)
    }

    @Test("An episode's show opens the show, once")
    func episode() throws {
        let episode = MediaEntry(
            id: MediaID(serverID: server, kind: .podcast, remoteID: "sh-1", subID: "ep-2"),
            role: .episode,
            title: "Ferries of the Hebrides",
            subtitle: "The Long Way Round"
        )
        let links = PlayerLinks(current: episode, item: nil)
        #expect(links.title == nil)
        let show = try #require(links.subtitle)
        #expect(show.role == .podcast)
        #expect(show.id == MediaID(serverID: server, kind: .podcast, remoteID: "sh-1"))
        #expect(show.title == "The Long Way Round")
    }

    /// Through the adapter, because the id has to survive the trip from
    /// Subsonic's JSON to the entry the queue holds: a test of the decision
    /// alone would pass with the adapter dropping it.
    @Test("A Navidrome track keeps its album's id")
    func navidromeKeepsTheAlbum() async throws {
        AlbumStub.body = #"""
        {"subsonic-response":{"status":"ok","version":"1.16.1","album":{
          "id":"al-9","name":"Paper Moons","artist":"Marlowe","artistId":"ar-9",
          "songCount":1,"duration":200,
          "song":[{"id":"so-9","title":"Lantern","album":"Paper Moons","albumId":"al-9",
                   "artist":"Marlowe","artistId":"ar-9","duration":200,"track":1}]}}}
        """#
        let navidrome = NavidromeServer(
            descriptor: ServerDescriptor(
                kind: .navidrome,
                displayName: "Test",
                baseURL: URL(string: "https://example.invalid")!,
                username: "demo"
            ),
            credential: .password("demo"),
            protocolClasses: [AlbumStub.self]
        )
        let page = try await navidrome.browse(BrowseRequest(target: .album(id: "al-9")))
        let song = try #require(page.entries.first)
        #expect(song.albumID == "al-9")
        #expect(PlayerLinks(current: song, item: nil).title?.id.remoteID == "al-9")
        #expect(PlayerLinks(current: song, item: nil).subtitle?.id.remoteID == "ar-9")
    }

    /// Audiobookshelf's listing names a book's author without an id; its play
    /// session names them with one, and the item carries it.
    @Test("A book's author comes from the play session when its entry has none")
    func authorFromTheSession() throws {
        let book = MediaEntry(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-1"),
            role: .book,
            title: "Treasure Island",
            subtitle: "Robert Louis Stevenson"
        )
        var item = PlaybackItem(
            id: book.id,
            title: book.title,
            subtitle: book.subtitle,
            duration: 60,
            timeline: Timeline(parts: [])
        )
        item.makerID = "au-7"
        let author = try #require(PlayerLinks(current: book, item: item).subtitle)
        #expect(author.role == .author)
        #expect(author.id == MediaID(serverID: server, kind: .audiobook, remoteID: "au-7"))
        #expect(author.title == "Robert Louis Stevenson")

        // The queue moves on before the next item is resolved: an id from the
        // book still loaded must not be offered for the one now current.
        var previous = item
        previous = PlaybackItem(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-0"),
            title: "Kidnapped",
            subtitle: "Robert Louis Stevenson",
            duration: 60,
            timeline: Timeline(parts: [])
        )
        previous.makerID = "au-9"
        #expect(PlayerLinks(current: book, item: previous).subtitle == nil)
    }

    @Test("A play session's authors are read by id, and nothing about them stops a book playing")
    func sessionAuthors() throws {
        func session(_ metadata: String) throws -> ABSPlaybackSession {
            try JSONDecoder().decode(ABSPlaybackSession.self, from: Data("""
            {"id":"play_1","mediaType":"book","duration":60,
             "audioTracks":[{"index":1,"startOffset":0,"duration":60,"contentUrl":"/f/1"}]
             \(metadata)}
            """.utf8))
        }
        #expect(try session(#","mediaMetadata":{"authors":[{"id":"au-1","name":"A"},{"id":"au-2","name":"B"}]}"#).authorIDs == ["au-1", "au-2"])
        // A podcast names its author with no id.
        #expect(try session(#","mediaMetadata":{"author":"Slow Roads Radio"}"#).authorIDs.isEmpty)
        // Missing, or not in the shape expected: still a book with audio.
        #expect(try session("").authorIDs.isEmpty)
        let odd = try session(#","mediaMetadata":{"authors":"Robert Louis Stevenson"}"#)
        #expect(odd.authorIDs.isEmpty)
        #expect(odd.audioTracks.count == 1)
    }

    @Test("Playing an Audiobookshelf book carries its first author's id")
    func audiobookshelfCarriesTheAuthor() async throws {
        SessionStub.body = #"""
        {"id":"play_1","libraryItemId":"bk-3","mediaType":"book","duration":60,
         "audioTracks":[{"index":1,"startOffset":0,"duration":60,"contentUrl":"/api/items/bk-3/file/1"}],
         "mediaMetadata":{"title":"Treasure Island","authors":[{"id":"au-3","name":"Robert Louis Stevenson"}]}}
        """#
        let books = AudiobookshelfServer(
            descriptor: ServerDescriptor(
                kind: .audiobookshelf,
                displayName: "Books",
                baseURL: URL(string: "https://books.example.invalid")!,
                username: "demo"
            ),
            credential: .audiobookshelfTokens(access: "token", refresh: nil),
            protocolClasses: [SessionStub.self]
        )
        let book = MediaEntry(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-3"),
            role: .book,
            title: "Treasure Island",
            subtitle: "Robert Louis Stevenson"
        )
        let item = try await books.playbackItem(for: book)
        #expect(item.makerID == "au-3")
        #expect(PlayerLinks(current: book, item: item).subtitle?.id.remoteID == "au-3")
    }

    /// Answers every request with one play session.
    final class SessionStub: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var body = ""
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(Self.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    /// Answers every request with one album.
    final class AlbumStub: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var body = ""
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(Self.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
}
