import Foundation
import Testing
@testable import QuietCastCore

/// Genres as a way into the music library (1.3): the list, a genre's albums,
/// what Play means on one, and what a genre is not offered.
@Suite("Music genres", .serialized)
struct GenreTests {

    final class StubProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) private static var bodies: [String: String] = [:]
        nonisolated(unsafe) private static var requested: [URL] = []
        private static let lock = NSLock()

        static func install(_ bodies: [String: String]) {
            lock.withLock {
                self.bodies = bodies
                requested = []
            }
        }

        static func queries(for path: String) -> [[URLQueryItem]] {
            lock.withLock {
                requested.filter { $0.path() == path }.map {
                    URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems ?? []
                }
            }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let url = request.url!
            let body = Self.lock.withLock { () -> String? in
                Self.requested.append(url)
                return Self.bodies[url.path()]
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: body == nil ? 404 : 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data((body ?? "{}").utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    /// As the developer's Navidrome answers: counts on each, in no order,
    /// and a genre whose songs are all on albums filed under another.
    static let genres = #"""
    {"subsonic-response":{"status":"ok","version":"1.16.1","genres":{"genre":[
      {"value":"Jazz","songCount":2771,"albumCount":175},
      {"value":"Pop","songCount":7971,"albumCount":603},
      {"value":"acid jazz","songCount":40,"albumCount":3},
      {"value":"Blues","songCount":30,"albumCount":3},
      {"value":"Interlude","songCount":4,"albumCount":0},
      {"value":"","songCount":9,"albumCount":2}
    ]}}}
    """#
    static let noGenres = #"{"subsonic-response":{"status":"ok","version":"1.16.1","genres":{}}}"#
    static let albums = #"""
    {"subsonic-response":{"status":"ok","version":"1.16.1","albumList2":{"album":[
      {"id":"al1","name":"Kind of Blue","artist":"Miles Davis","artistId":"a1","songCount":5},
      {"id":"al2","name":"Blue Train","artist":"John Coltrane","artistId":"a2","songCount":5}
    ]}}}
    """#
    static let songs = #"""
    {"subsonic-response":{"status":"ok","version":"1.16.1","randomSongs":{"song":[
      {"id":"s1","title":"So What","artist":"Miles Davis","artistId":"a1","album":"Kind of Blue","albumId":"al1","duration":545}
    ]}}}
    """#

    private func server(_ bodies: [String: String]) -> NavidromeServer {
        StubProtocol.install(bodies)
        let descriptor = ServerDescriptor(
            kind: .navidrome,
            displayName: "Music",
            baseURL: URL(string: "https://music.example.test")!,
            username: "jacob"
        )
        return NavidromeServer(descriptor: descriptor, credential: .password("secret"), protocolClasses: [StubProtocol.self])
    }

    private func value(_ name: String, in query: [URLQueryItem]) -> [String] {
        query.filter { $0.name == name }.compactMap(\.value)
    }

    @Test("Genres come with the most albums first, and one with no albums or no name is left out")
    func list() async throws {
        let page = try await server(["/rest/getGenres.view": Self.genres]).browse(BrowseRequest(target: .genres))
        #expect(page.entries.map(\.title) == ["Pop", "Jazz", "acid jazz", "Blues"])
        #expect(page.entries.allSatisfy { $0.role == .genre && !$0.isPlayable })
        #expect(page.entries[0].childCount == 603)
        // Its name is how it is asked for: Subsonic gives a genre no id.
        #expect(page.entries[1].id.remoteID == "Jazz")
    }

    @Test("A library with no genre tags is an empty list, not an error")
    func none() async throws {
        let page = try await server(["/rest/getGenres.view": Self.noGenres]).browse(BrowseRequest(target: .genres))
        #expect(page.entries.isEmpty)
    }

    @Test("A genre opens onto its albums, asked for by name, a page at a time")
    func albumsOfAGenre() async throws {
        let server = server(["/rest/getAlbumList2.view": Self.albums])
        let page = try await server.browse(BrowseRequest(target: .genre(name: "Hip-Hop & Rap"), offset: 60, limit: 60))
        #expect(page.entries.map(\.title) == ["Kind of Blue", "Blue Train"])
        #expect(page.entries.allSatisfy { $0.role == .album })

        let query = try #require(StubProtocol.queries(for: "/rest/getAlbumList2.view").first)
        #expect(value("type", in: query) == ["byGenre"])
        // The name whole, ampersand and all.
        #expect(value("genre", in: query) == ["Hip-Hop & Rap"])
        #expect(value("offset", in: query) == ["60"])
        #expect(value("size", in: query) == ["60"])
    }

    @Test("Play on a genre asks the server for random songs of that genre")
    func randomSongs() async throws {
        let server = server(["/rest/getRandomSongs.view": Self.songs])
        let songs = try await server.randomSongs(count: 100, genre: "Jazz")
        #expect(songs.map(\.title) == ["So What"])
        let query = try #require(StubProtocol.queries(for: "/rest/getRandomSongs.view").first)
        #expect(value("genre", in: query) == ["Jazz"])
        #expect(value("size", in: query) == ["100"])
    }

    @Test("Genres is one of Music's lists, drawn as rows, with no layout or sort to choose")
    func filter() {
        #expect(LibraryTab.music.filters.contains(.genres))
        #expect(LibraryFilter.genres.tab == .music)
        #expect(LibraryFilter.genres.target == .genres)
        // No covers to make a grid of.
        #expect(LibraryFilter.genres.defaultLayout == .list)
        #expect(!LibraryFilter.genres.offersLayoutChoice)
        #expect(LibraryFilter.genres.sorts(on: .navidrome).isEmpty)
    }

    private func genre(_ name: String = "Jazz") -> MediaEntry {
        MediaEntry(id: MediaID(serverID: UUID(), kind: .music, remoteID: name), role: .genre, title: name)
    }

    @Test("A genre opens; it is never queued, downloaded or starred")
    func whatAGenreIsOffered() {
        let entry = genre()
        #expect(entry.tap(in: .browsing) == .open(entry))
        let actions = entry.actions(EntryActionContext(supportsFavourites: true, supportsPlaylistEditing: true, supportsRadio: true))
        // The server has nothing by that name to star: only a word on tags.
        #expect(!actions.contains(.addToFavourites))
        #expect(!actions.contains(.playNext))
        #expect(!actions.contains(.addToPlaylist))
        #expect(!actions.contains(.download))
    }

    @Test("A genre's page counts albums, and its cached page is filed under its name")
    func page() {
        #expect(CollectionHeader.countText(3, under: genre()).contains("3"))
        let server = UUID()
        let jazz = LibraryCache.key(serverID: server, target: .genre(name: "Jazz"))
        let pop = LibraryCache.key(serverID: server, target: .genre(name: "Pop"))
        #expect(jazz != pop)
        #expect(jazz != LibraryCache.key(serverID: server, target: .genres))
    }

    // MARK: - Similar artists

    static let artistInfo = #"""
    {"subsonic-response":{"status":"ok","version":"1.16.1","artistInfo2":{
      "biography":"Words from an agent.","largeImageUrl":"https://music.example.test/share/img/x",
      "similarArtist":[
        {"id":"a2","name":"Etta James","albumCount":2,"coverArt":"ar-a2"},
        {"id":"a1","name":"Aretha Franklin","albumCount":4,"coverArt":"ar-a1"},
        {"id":"a3","name":"Otis Redding","albumCount":1,"coverArt":"ar-a3"}
      ]}}}
    """#
    static let artistInfoWithoutAgent = #"{"subsonic-response":{"status":"ok","version":"1.16.1","artistInfo2":{}}}"#

    @Test("Similar artists are the ones the library holds, as artists that open, never the artist whose page it is")
    func similarArtists() async throws {
        let server = server(["/rest/getArtistInfo2.view": Self.artistInfo])
        let artist = MediaID(serverID: server.descriptor.id, kind: .music, remoteID: "a1")
        let similar = try await server.similarArtists(to: artist)
        #expect(similar.map(\.title) == ["Etta James", "Otis Redding"])
        #expect(similar.allSatisfy { $0.role == .artist && $0.id.serverID == artist.serverID })
        let query = try #require(StubProtocol.queries(for: "/rest/getArtistInfo2.view").first)
        #expect(value("id", in: query) == ["a1"])
        // Not asked for artists the library does not have.
        #expect(value("includeNotPresent", in: query).isEmpty)
    }

    @Test("A server with no agent has no similar artists, and that is not an error")
    func noSimilarArtists() async throws {
        let server = server(["/rest/getArtistInfo2.view": Self.artistInfoWithoutAgent])
        let similar = try await server.similarArtists(to: MediaID(serverID: UUID(), kind: .music, remoteID: "a1"))
        #expect(similar.isEmpty)
    }
}
