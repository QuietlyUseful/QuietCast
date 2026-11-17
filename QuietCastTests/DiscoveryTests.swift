import Foundation
import Testing
@testable import QuietCastCore

/// 1.3's second pass: a Home that feels like Spotify's rather than a file
/// browser. Shuffle all and Start radio over calls Core never made
/// (`getRandomSongs`, `getSimilarSongs2`), and Favourites led by the starred
/// songs as one playable list. Over the same stub as
/// `PlaylistManagementTests`.
@Suite("Shuffle all, radio and Favourite songs", .serialized)
struct DiscoveryTests {
    /// Its own stub, not `PlaylistManagementTests`': the fixtures are
    /// static, and Android runs suites in parallel, so two suites sharing
    /// one stub raced each other there (2026-10-25).
    final class Stub: URLProtocol, @unchecked Sendable {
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

    static let starred = #"""
    {"subsonic-response":{"status":"ok","version":"1.16.1","starred2":{
      "artist":[{"id":"a1","name":"Luke Combs","albumCount":2}],
      "album":[{"id":"al1","name":"This One's for You","artist":"Luke Combs","artistId":"a1","songCount":12}],
      "song":[
        {"id":"s1","title":"Hurricane","artist":"Luke Combs","artistId":"a1","album":"This One's for You","albumId":"al1","coverArt":"c1","duration":200},
        {"id":"s2","title":"Beautiful Crazy","artist":"Luke Combs","artistId":"a1","album":"This One's for You","albumId":"al1","duration":190}
      ]}}}
    """#
    static let nothingStarred = #"{"subsonic-response":{"status":"ok","version":"1.16.1","starred2":{}}}"#
    static let random = #"""
    {"subsonic-response":{"status":"ok","version":"1.16.1","randomSongs":{"song":[
      {"id":"s7","title":"Seven","artist":"A","artistId":"a7","duration":100},
      {"id":"s8","title":"Eight","artist":"B","artistId":"a8","duration":100}
    ]}}}
    """#
    static let similar = #"""
    {"subsonic-response":{"status":"ok","version":"1.16.1","similarSongs2":{"song":[
      {"id":"s2","title":"Beautiful Crazy","artist":"Luke Combs","artistId":"a1","duration":190}
    ]}}}
    """#
    static let nothingSimilar = #"{"subsonic-response":{"status":"ok","version":"1.16.1","similarSongs2":{}}}"#

    private func server(_ bodies: [String: String]) -> NavidromeServer {
        Stub.install(bodies)
        let descriptor = ServerDescriptor(
            kind: .navidrome,
            displayName: "Music",
            baseURL: URL(string: "https://music.example.test")!,
            username: "jacob"
        )
        return NavidromeServer(descriptor: descriptor, credential: .password("secret"), protocolClasses: [Stub.self])
    }

    private func value(_ name: String, in query: [URLQueryItem]) -> [String] {
        query.filter { $0.name == name }.compactMap(\.value)
    }

    // MARK: - 2.3 Favourites

    @Test("Favourites lead with the starred songs as one list, then artists, then albums")
    func favourites() async throws {
        let server = server(["/rest/getStarred2.view": Self.starred])
        let page = try await server.browse(BrowseRequest(target: .favourites(kind: .music), offset: 0, limit: 60))
        #expect(page.entries.map(\.role) == [.playlist, .artist, .album])
        let songs = page.entries[0]
        #expect(songs.id.remoteID == NavidromeServer.favouriteSongsID)
        #expect(songs.childCount == 2)
        #expect(songs.isReadOnly, "never offered to add to or rename: the server does not know it")
        #expect(songs.title == NavidromeServer.favouriteSongsTitle)
    }

    @Test("Nothing starred is an empty Favourites, with no empty songs list")
    func nothingStarred() async throws {
        let server = server(["/rest/getStarred2.view": Self.nothingStarred])
        let page = try await server.browse(BrowseRequest(target: .favourites(kind: .music), offset: 0, limit: 60))
        #expect(page.entries.isEmpty)
    }

    @Test("The Favourite songs page is every starred song, in order, numbered by position")
    func favouriteSongsPage() async throws {
        let server = server(["/rest/getStarred2.view": Self.starred])
        let page = try await server.browse(BrowseRequest(target: .playlist(id: NavidromeServer.favouriteSongsID), offset: 0, limit: 60))
        #expect(page.entries.map(\.title) == ["Hurricane", "Beautiful Crazy"])
        #expect(page.entries.map(\.ordinal) == [1, 2])
        #expect(CollectionLayout(children: page.entries) == .tracks)
        #expect(CollectionLayout.offersShuffle(page.entries, hasMore: false))
    }

    // MARK: - 2.2 Shuffle all and radio

    @Test("Shuffle all asks getRandomSongs for the number wanted")
    func randomSongs() async throws {
        let server = server(["/rest/getRandomSongs.view": Self.random])
        let songs = try await server.randomSongs(count: 100)
        #expect(songs.map(\.title) == ["Seven", "Eight"])
        #expect(value("size", in: Stub.queries(for: "/rest/getRandomSongs.view")[0]) == ["100"])
    }

    @Test("A radio asks getSimilarSongs2 by the song's or artist's id, and none is none")
    func similarSongs() async throws {
        let server = server(["/rest/getSimilarSongs2.view": Self.similar])
        let songs = try await server.similarSongs(to: MediaID(serverID: UUID(), kind: .music, remoteID: "a1"), count: 50)
        #expect(songs.map(\.title) == ["Beautiful Crazy"])
        #expect(value("id", in: Stub.queries(for: "/rest/getSimilarSongs2.view")[0]) == ["a1"])

        let bare = self.server(["/rest/getSimilarSongs2.view": Self.nothingSimilar])
        #expect(try await bare.similarSongs(to: MediaID(serverID: UUID(), kind: .music, remoteID: "a1"), count: 50).isEmpty)
    }

    @Test("Start radio is offered on a song or an artist where the server finds similar songs, never an album")
    func radioOffered() {
        func entry(_ role: MediaEntry.Role) -> MediaEntry {
            MediaEntry(id: MediaID(serverID: UUID(), kind: .music, remoteID: "x"), role: role, title: "A")
        }
        let radio = EntryActionContext(supportsRadio: true)
        #expect(entry(.track).actions(radio).contains(.startRadio))
        #expect(entry(.artist).actions(radio).contains(.startRadio))
        #expect(!entry(.album).actions(radio).contains(.startRadio))
        #expect(!entry(.track).actions(EntryActionContext()).contains(.startRadio))
    }

    // MARK: - 2.1 Home

    @Test("A Home shelf knows its sort, and two music shelves are two shelves")
    func shelves() {
        let added = HomeStore.Shelf(kind: .music, entries: [])
        let played = HomeStore.Shelf(kind: .music, entries: [], sort: .recentlyPlayed)
        let most = HomeStore.Shelf(kind: .music, entries: [], sort: .mostPlayed)
        #expect(Set([added.id, played.id, most.id]).count == 3)
        #expect(played.seeAll == .albums)
        #expect(LibrarySort.recentlyPlayed.subsonicListType == "recent")
        #expect(LibrarySort.mostPlayed.subsonicListType == "frequent")
    }

    @Test("Most played on Home is getAlbumList2 frequent, a dozen at a time")
    func mostPlayedRequest() async throws {
        let albums = #"{"subsonic-response":{"status":"ok","version":"1.16.1","albumList2":{"album":[{"id":"al1","name":"X","artist":"Y","artistId":"a1"}]}}}"#
        let server = server(["/rest/getAlbumList2.view": albums])
        let page = try await server.browse(BrowseRequest(target: .recentlyAdded(kind: .music), offset: 0, limit: 12, sort: .mostPlayed))
        #expect(page.entries.count == 1)
        let query = Stub.queries(for: "/rest/getAlbumList2.view")[0]
        #expect(value("type", in: query) == ["frequent"])
        #expect(value("size", in: query) == ["12"])
    }
}
