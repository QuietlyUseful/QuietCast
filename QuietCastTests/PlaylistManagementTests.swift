import Foundation
import Testing
@testable import QuietCastCore

/// 1.3's playlist and artist pass, from a tester's two complaints: "no way
/// to create a playlist" (a playlist could be made, then neither renamed,
/// deleted nor, on Android, shortened) and "I can't click the artist to get
/// his page" (an artist's page was a grid of albums with no Play, no Top
/// songs, and nothing at all for an artist with no albums of their own).
///
/// The server side runs over a stubbed `URLProtocol` that keeps every URL
/// asked for, so a test can hold the exact query Navidrome was sent.
@Suite("Playlist management and artist pages", .serialized)
struct PlaylistManagementTests {

    // MARK: - Stub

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

        /// The requests to `path`, each as its query items.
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

    static let ok = #"{"subsonic-response":{"status":"ok","version":"1.16.1"}}"#
    static let noTopSongs = #"{"subsonic-response":{"status":"ok","version":"1.16.1","topSongs":{}}}"#
    static let topSongs = #"""
    {"subsonic-response":{"status":"ok","version":"1.16.1","topSongs":{"song":[
      {"id":"s1","title":"Hurricane","artist":"Luke Combs","artistId":"a1","album":"This One's for You","albumId":"al1","duration":200},
      {"id":"s2","title":"Beautiful Crazy","artist":"Luke Combs","artistId":"a1","album":"This One's for You","albumId":"al1","duration":190}
    ]}}}
    """#
    static let artistWithoutAlbums = #"{"subsonic-response":{"status":"ok","version":"1.16.1","artist":{"id":"a1","name":"Luke Combs","albumCount":0}}}"#
    static let artistWithAlbum = #"{"subsonic-response":{"status":"ok","version":"1.16.1","artist":{"id":"a1","name":"Luke Combs","albumCount":1,"album":[{"id":"al1","name":"This One's for You","artist":"Luke Combs","artistId":"a1","songCount":12}]}}}"#
    /// A namesake's song beside the artist's own: only the id decides.
    static let searchSongs = #"""
    {"subsonic-response":{"status":"ok","version":"1.16.1","searchResult3":{"song":[
      {"id":"s1","title":"Hurricane","artist":"Luke Combs","artistId":"a1","album":"Now 97","albumId":"c1","duration":200},
      {"id":"s9","title":"Other","artist":"Luke Combs Tribute","artistId":"a9","album":"Covers","albumId":"c2","duration":100}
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

    private func id(_ remote: String) -> MediaID {
        MediaID(serverID: UUID(), kind: .music, remoteID: remote)
    }

    private func entry(_ role: MediaEntry.Role, title: String = "A", readOnly: Bool = false) -> MediaEntry {
        MediaEntry(id: id("x"), role: role, title: title, isReadOnly: readOnly)
    }

    private func value(_ name: String, in query: [URLQueryItem]) -> [String] {
        query.filter { $0.name == name }.compactMap(\.value)
    }

    // MARK: - 1.1 The server calls

    @Test("Rename is updatePlaylist with the playlist's id and the new name")
    func rename() async throws {
        let server = server(["/rest/updatePlaylist.view": Self.ok])
        try await server.renamePlaylist(id("pl1"), to: "Road trip")
        let queries = StubProtocol.queries(for: "/rest/updatePlaylist.view")
        #expect(queries.count == 1)
        #expect(value("playlistId", in: queries[0]) == ["pl1"])
        #expect(value("name", in: queries[0]) == ["Road trip"])
    }

    @Test("Delete is deletePlaylist with the id")
    func delete() async throws {
        let server = server(["/rest/deletePlaylist.view": Self.ok])
        try await server.deletePlaylist(id("pl1"))
        let queries = StubProtocol.queries(for: "/rest/deletePlaylist.view")
        #expect(queries.count == 1)
        #expect(value("id", in: queries[0]) == ["pl1"])
    }

    @Test("Several tracks go in one updatePlaylist, in order")
    func addSeveral() async throws {
        let server = server(["/rest/updatePlaylist.view": Self.ok])
        try await server.addToPlaylist(id("pl1"), trackIDs: [id("s1"), id("s2"), id("s3")])
        let queries = StubProtocol.queries(for: "/rest/updatePlaylist.view")
        #expect(queries.count == 1)
        #expect(value("songIdToAdd", in: queries[0]) == ["s1", "s2", "s3"])
    }

    @Test("A reorder is createPlaylist with the playlist's id and every song, in the new order")
    func reorder() async throws {
        let server = server(["/rest/createPlaylist.view": #"{"subsonic-response":{"status":"ok","version":"1.16.1","playlist":{"id":"pl1","name":"P","songCount":3,"duration":1}}}"#])
        try await server.replacePlaylist(id("pl1"), with: [id("s2"), id("s1"), id("s2")])
        let queries = StubProtocol.queries(for: "/rest/createPlaylist.view")
        #expect(queries.count == 1)
        #expect(value("playlistId", in: queries[0]) == ["pl1"])
        #expect(value("songId", in: queries[0]) == ["s2", "s1", "s2"], "positions, not ids: a track held twice is sent twice")
    }

    @Test("Moving a track lands it where it was dropped; out of range changes nothing")
    func moved() {
        let tracks = ["a", "b", "c", "d"].map { entry(.track, title: $0) }
        #expect(PlaylistAdding.moved(tracks, from: 0, to: 2).map(\.title) == ["b", "c", "a", "d"])
        #expect(PlaylistAdding.moved(tracks, from: 3, to: 0).map(\.title) == ["d", "a", "b", "c"])
        #expect(PlaylistAdding.moved(tracks, from: 1, to: 1) == tracks)
        #expect(PlaylistAdding.moved(tracks, from: 9, to: 0) == tracks)
    }

    @Test("Move up and Move down follow the row's place on a playlist the listener edits")
    func moveActions() {
        func actions(at position: Int) -> [EntryAction] {
            entry(.track).actions(EntryActionContext(supportsPlaylistEditing: true, editsPage: true, position: position, count: 3))
        }
        #expect(!actions(at: 0).contains(.moveUp) && actions(at: 0).contains(.moveDown))
        #expect(actions(at: 1).contains(.moveUp) && actions(at: 1).contains(.moveDown))
        #expect(actions(at: 2).contains(.moveUp) && !actions(at: 2).contains(.moveDown))
        #expect(actions(at: 1).firstIndex(of: .moveDown)! < actions(at: 1).firstIndex(of: .removeFromPlaylist)!)
        #expect(!entry(.track).actions(EntryActionContext(supportsPlaylistEditing: true, position: 1, count: 3)).contains(.moveUp))
    }

    @Test("A refused rename throws rather than reporting success")
    func refusedRename() async {
        let refused = #"{"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":50,"message":"not allowed"}}}"#
        let server = server(["/rest/updatePlaylist.view": refused])
        await #expect(throws: (any Error).self) {
            try await server.renamePlaylist(id("pl1"), to: "X")
        }
    }

    // MARK: - 1.1 and 1.2 The menus

    @Test("An album offers Add to playlist; a show and an artist do not")
    func albumAddsToPlaylist() {
        let editing = EntryActionContext(supportsPlaylistEditing: true)
        #expect(entry(.album).actions(editing).contains(.addToPlaylist))
        #expect(!entry(.artist).actions(editing).contains(.addToPlaylist))
        #expect(!MediaEntry(id: MediaID(serverID: UUID(), kind: .podcast, remoteID: "p"), role: .podcast, title: "P").actions(editing).contains(.addToPlaylist))
    }

    @Test("Remove from playlist only for a track on a playlist the listener edits, and last but for Go to")
    func removeFromPlaylist() {
        let onOwnPlaylist = EntryActionContext(supportsPlaylistEditing: true, editsPage: true)
        let actions = entry(.track).actions(onOwnPlaylist)
        #expect(actions.contains(.removeFromPlaylist))
        #expect(actions.firstIndex(of: .removeFromPlaylist)! > actions.firstIndex(of: .addToPlaylist)!)
        #expect(!entry(.track).actions(EntryActionContext(supportsPlaylistEditing: true)).contains(.removeFromPlaylist))
        #expect(!entry(.album).actions(onOwnPlaylist).contains(.removeFromPlaylist))
        #expect(EntryAction.removeFromPlaylist.isDestructive)
    }

    @Test("A playlist's row offers Rename and Delete last, only when it is the listener's to edit")
    func playlistRowMenu() {
        let own = EntryActionContext(editsEntry: true)
        let actions = entry(.playlist).actions(own)
        #expect(actions.suffix(2) == [.renamePlaylist, .deletePlaylist])
        #expect(!entry(.playlist).actions(EntryActionContext()).contains(.deletePlaylist))
        #expect(!entry(.album).actions(own).contains(.renamePlaylist))
        #expect(EntryAction.deletePlaylist.isDestructive && !EntryAction.renamePlaylist.isDestructive)
    }

    @Test("A playlist's own menu ends with Rename and Delete only when it is the listener's to edit")
    func playlistMenu() {
        let header = CollectionHeader(parent: entry(.playlist), children: [entry(.track)])
        let editable = header.actions(downloadedCount: 1, editsPlaylist: true)
        #expect(editable == [.addSongs, .playNext, .addToQueue, .renamePlaylist, .removeDownloads, .deletePlaylist])
        #expect(header.actions(downloadedCount: 0) == [.playNext, .addToQueue])
        #expect(CollectionAction.deletePlaylist.isDestructive)
        #expect(!CollectionAction.renamePlaylist.isDestructive)
    }

    // MARK: - 1.3 The artist's page

    @Test("Play and Shuffle lead an artist's albums, never a shelf of books")
    func artistPagePlays() {
        let albums = [entry(.album), entry(.album)]
        #expect(CollectionLayout.offersPlay(albums))
        #expect(CollectionLayout.offersShuffle(albums, hasMore: false))
        #expect(CollectionLayout.offersPlay([entry(.album)]))
        let books = [MediaEntry(id: MediaID(serverID: UUID(), kind: .audiobook, remoteID: "b"), role: .book, title: "B")]
        #expect(!CollectionLayout.offersPlay(books))
        #expect(!CollectionLayout.offersPlay([]))
        #expect(CollectionLayout(children: albums) == .covers)
    }

    @Test("Top songs come from getTopSongs by the artist's name, and none is none")
    func topSongs() async throws {
        let server = server(["/rest/getTopSongs.view": Self.topSongs])
        let songs = try await server.topSongs(byArtistNamed: "Luke Combs")
        #expect(songs.map(\.title) == ["Hurricane", "Beautiful Crazy"])
        #expect(songs.allSatisfy { $0.role == .track && $0.isPlayable })
        #expect(value("artist", in: StubProtocol.queries(for: "/rest/getTopSongs.view")[0]) == ["Luke Combs"])

        let bare = self.server(["/rest/getTopSongs.view": Self.noTopSongs])
        #expect(try await bare.topSongs(byArtistNamed: "Luke Combs").isEmpty)
    }

    // MARK: - 1.4 Finding an artist

    @Test("An artist with no albums of their own still has a page: their songs, by id, not by name")
    func artistWithoutAlbums() async throws {
        let server = server([
            "/rest/getArtist.view": Self.artistWithoutAlbums,
            "/rest/search3.view": Self.searchSongs
        ])
        let page = try await server.browse(BrowseRequest(target: .artist(id: "a1"), offset: 0, limit: 60))
        #expect(page.entries.map(\.title) == ["Hurricane"])
        #expect(page.entries.allSatisfy { $0.role == .track })
        #expect(value("query", in: StubProtocol.queries(for: "/rest/search3.view")[0]) == ["Luke Combs"])
    }

    @Test("An artist with albums is not searched for")
    func artistWithAlbums() async throws {
        let server = server(["/rest/getArtist.view": Self.artistWithAlbum])
        let page = try await server.browse(BrowseRequest(target: .artist(id: "a1"), offset: 0, limit: 60))
        #expect(page.entries.map(\.role) == [.album])
        #expect(StubProtocol.queries(for: "/rest/search3.view").isEmpty)
    }

    @Test("Add songs offers songs first, then albums, never artists or playlists")
    func addSongsResults() {
        let results = PlaylistSongSearch.results(from: [entry(.artist), entry(.album, title: "Al"), entry(.playlist), entry(.track, title: "T")])
        #expect(results.map(\.role) == [.track, .album])
        #expect(!PlaylistSongSearch.hint(for: entry(.playlist, title: "Road trip")).isEmpty)
    }

    @Test("The A to Z rail: first letters, accents folded, the rest under #, and nothing for a short list")
    func alphabetIndex() {
        var titles = ["Adele", "Édith Piaf", "ABBA", "2Pac", "Björk", "...And You Will Know Us", "Zed", "The Lantern Works"]
        titles += (0..<20).map { "Mid \($0)" }
        let index = AlphabetIndex(titles: titles, locale: Locale(identifier: "en_GB"))
        #expect(index.marks.map(\.letter) == ["A", "E", "B", "Z", "L", "M", "#"])
        #expect(AlphabetIndex.letter(of: "The") == "T")
        #expect(index.marks.first { $0.letter == "E" }?.position == 1)
        #expect(index.marks.last?.position == 3)
        #expect(index.position(atFraction: 0) == 0)
        #expect(index.position(atFraction: 1) == 3)
        #expect(AlphabetIndex(titles: ["A", "B"]).marks.isEmpty)
        #expect(AlphabetIndex.offers(filter: .artists))
        #expect(!AlphabetIndex.offers(filter: .albums))
    }

    @Test("The Artists index is asked for whole, so every letter is on the page")
    func artistsAreNotPaged() {
        #expect(MusicLibraryStore.pageLimit(for: .artists, pageSize: 60) >= 5000)
        #expect(MusicLibraryStore.pageLimit(for: .playlists, pageSize: 60) == 60)
    }
}
