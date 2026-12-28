import Foundation
import Testing
@testable import QuietCastCore

/// A playlist's page draws the cover the server has now.
///
/// **The bug this pins.** Navidrome makes a playlist's cover from its songs
/// and names each version of it differently (`pl-<id>_<stamp>`). A page was
/// opened from the entry in the list of playlists, which carries the name the
/// cover had when the list was fetched: a playlist made a minute ago and
/// filled since went on drawing the server's blank disc, the picture for the
/// old name, correctly cached (the tour's "QC tour" playlist, 2026-12-27).
/// `getPlaylist` says the new name with the songs, and nothing read it.
///
/// Through a stubbed `URLProtocol`, not the model layer: the model decoded
/// `coverArt` all along. What was missing was the adapter passing it on.
@Suite("A playlist's cover", .serialized)
struct PlaylistCoverTests {

    final class StubProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) private static var bodies: [String: String] = [:]
        private static let lock = NSLock()

        static func install(_ bodies: [String: String]) {
            lock.withLock { self.bodies = bodies }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let path = request.url?.path() ?? ""
            let body = Self.lock.withLock { Self.bodies[path] }
            let response = HTTPURLResponse(
                url: request.url!,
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

    /// The list as it was when the playlist was new, and the playlist as it
    /// is now: two songs in, and a cover of another name.
    private static let listJSON = """
    {"subsonic-response":{"status":"ok","version":"1.16.1","playlists":{"playlist":[
      {"id":"pl-1","name":"QC tour","songCount":0,"duration":0,"readonly":false,"coverArt":"pl-pl-1_0"}
    ]}}}
    """

    private static func playlistJSON(cover: String?) -> String {
        let coverField = cover.map { #","coverArt":"\#($0)""# } ?? ""
        return """
        {"subsonic-response":{"status":"ok","version":"1.16.1","playlist":{
          "id":"pl-1","name":"QC tour","songCount":2,"duration":400\(coverField),
          "entry":[
            {"id":"tr-1","title":"One","album":"A","artist":"X","duration":200},
            {"id":"tr-2","title":"Two","album":"A","artist":"X","duration":200}
          ]}}}
        """
    }

    private func server(cover: String?) -> NavidromeServer {
        StubProtocol.install([
            "/rest/getPlaylists.view": Self.listJSON,
            "/rest/getPlaylist.view": Self.playlistJSON(cover: cover)
        ])
        return NavidromeServer(
            descriptor: ServerDescriptor(
                kind: .navidrome,
                displayName: "Music",
                baseURL: URL(string: "https://music.example.test")!,
                username: "jacob"
            ),
            credential: .password("secret"),
            protocolClasses: [StubProtocol.self]
        )
    }

    private func remoteID(_ ref: ArtworkRef?) -> String? {
        guard case let .remote(id)? = ref else { return nil }
        return id.remoteID
    }

    @Test("A playlist's contents come with the cover the server has now")
    func contentsNameTheCover() async throws {
        let server = server(cover: "pl-pl-1_67a1")

        let list = try await server.browse(BrowseRequest(target: .playlists, offset: 0, limit: 50))
        let entry = try #require(list.entries.first)
        #expect(remoteID(entry.artwork) == "pl-pl-1_0")

        let page = try await server.browse(BrowseRequest(target: .playlist(id: "pl-1"), offset: 0, limit: 50))
        #expect(page.entries.count == 2)
        #expect(remoteID(page.parentArtwork) == "pl-pl-1_67a1")
        // What the page acts on: a cover newer than the one it was opened with.
        #expect(remoteID(page.newerArtwork(than: entry)) == "pl-pl-1_67a1")
    }

    @Test("A second page of the same playlist names it too")
    func laterPagesNameIt() async throws {
        let server = server(cover: "pl-pl-1_67a1")
        _ = try await server.browse(BrowseRequest(target: .playlist(id: "pl-1"), offset: 0, limit: 1))
        let second = try await server.browse(BrowseRequest(target: .playlist(id: "pl-1"), offset: 1, limit: 1))
        #expect(remoteID(second.parentArtwork) == "pl-pl-1_67a1")
    }

    @Test("A cover that has not changed is not a newer one")
    func sameCoverIsNotNewer() async throws {
        let server = server(cover: "pl-pl-1_0")
        let list = try await server.browse(BrowseRequest(target: .playlists, offset: 0, limit: 50))
        let entry = try #require(list.entries.first)
        let page = try await server.browse(BrowseRequest(target: .playlist(id: "pl-1"), offset: 0, limit: 50))
        #expect(page.newerArtwork(than: entry) == nil)
    }

    @Test("A server that names no cover leaves the page's own alone")
    func noCoverNamed() async throws {
        let server = server(cover: nil)
        let list = try await server.browse(BrowseRequest(target: .playlists, offset: 0, limit: 50))
        let entry = try #require(list.entries.first)
        let page = try await server.browse(BrowseRequest(target: .playlist(id: "pl-1"), offset: 0, limit: 50))
        #expect(page.newerArtwork(than: entry) == nil)
    }

    @Test("A page cached before 1.4 still reads, with no cover of its parent's")
    func olderCacheDecodes() throws {
        let old = #"{"entries":[],"offset":0,"hasMore":false,"consumedCount":0}"#
        let page = try JSONDecoder().decode(BrowsePage.self, from: Data(old.utf8))
        #expect(page.parentArtwork == nil)
    }
}

/// A cover whose picture changed under the name it already had.
///
/// **The bug this pins**, and the reason the suite above was not enough.
/// Measured on the public demo server (Navidrome 0.66) on 2026-12-27: a new
/// playlist's cover is `pl-<id>`, the blank disc; after two songs are added
/// it is still `pl-<id>`, and the picture behind the name is the album's.
/// The cache is keyed by URL, so the page drew the blank disc for good, and
/// the tour's picture of a playlist with two songs in it showed exactly that
/// with the fix above in place.
@Suite("A cover that changed under its name")
struct ForgottenCoverTests {

    /// Hands out whatever picture it holds now, and counts the asking.
    final class Shelf: @unchecked Sendable {
        private let lock = NSLock()
        private var picture = ForgottenCoverTests.png(tint: 0x11)
        private var asked = 0

        func change() { lock.withLock { picture = ForgottenCoverTests.png(tint: 0x77) } }
        var requests: Int { lock.withLock { asked } }

        func fetch(_ url: URL) -> (Data, URLResponse) {
            let data = lock.withLock { asked += 1; return picture }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (data, response)
        }
    }

    /// The smallest thing `ArtworkData.looksLikeAnImage` takes for a PNG,
    /// with a byte after the signature to tell two of them apart.
    static func png(tint: UInt8) -> Data {
        Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, tint, tint, tint, tint])
    }

    private static func store(_ shelf: Shelf) -> ArtworkStore {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "forgotten-covers-\(UUID().uuidString)", directoryHint: .isDirectory)
        return ArtworkStore(directory: directory) { url in shelf.fetch(url) }
    }

    private static func cover(_ id: String, size: Int) -> URL {
        URL(string: "https://music.example.test/rest/getCoverArt.view?id=\(id)&size=\(size)")!
    }

    @Test("Forgotten, a cover is fetched again at every size it was drawn at, and no other cover is")
    func forgetsEverySize() async throws {
        let shelf = Shelf()
        let store = Self.store(shelf)
        let header = Self.cover("pl-1", size: 420)
        let tile = Self.cover("pl-1", size: 300)
        let other = Self.cover("al-9", size: 420)

        let before = try await store.data(for: header)
        _ = try await store.data(for: tile)
        _ = try await store.data(for: other)
        #expect(shelf.requests == 3)

        // The songs changed; the name did not. Unasked, the cache is right
        // to answer from disk: this is the fault as it was.
        shelf.change()
        #expect(try await store.data(for: header) == before)
        #expect(shelf.requests == 3)

        let forgotten = await store.forget(like: header)
        #expect(forgotten == [ArtworkStore.cacheKey(for: header), ArtworkStore.cacheKey(for: tile)])

        #expect(try await store.data(for: header) != before)
        #expect(try await store.data(for: tile) != before)
        #expect(shelf.requests == 5)
        // Another cover was not asked for again.
        _ = try await store.data(for: other)
        #expect(shelf.requests == 5)
    }

    @Test("One picture is one identity whatever size or credential its URL carries")
    func identityIgnoresSizeAndCredentials() {
        let plain = Self.cover("pl-1", size: 420)
        let small = Self.cover("pl-1", size: 300)
        let signed = URL(string: "https://music.example.test/rest/getCoverArt.view?id=pl-1&size=420&u=me&t=abc&s=def")!
        let book = URL(string: "https://books.example.test/api/items/b1/cover?width=300")!
        let bookLarge = URL(string: "https://books.example.test/api/items/b1/cover?width=600")!

        #expect(ArtworkStore.coverIdentity(of: plain) == ArtworkStore.coverIdentity(of: small))
        #expect(ArtworkStore.coverIdentity(of: plain) == ArtworkStore.coverIdentity(of: signed))
        #expect(ArtworkStore.coverIdentity(of: book) == ArtworkStore.coverIdentity(of: bookLarge))
        #expect(ArtworkStore.coverIdentity(of: plain) != ArtworkStore.coverIdentity(of: Self.cover("pl-2", size: 420)))
        #expect(ArtworkStore.coverIdentity(of: plain) != ArtworkStore.coverIdentity(of: book))
    }

    @Test("Whoever holds a decoded copy is told which covers went")
    func saysWhatWasForgotten() async throws {
        let shelf = Shelf()
        let store = Self.store(shelf)
        let header = Self.cover("pl-1", size: 420)
        _ = try await store.data(for: header)

        let heard = NotificationCenter.default.notifications(named: ArtworkStore.didForgetCovers, object: store)
        async let first = heard.first { _ in true }?.userInfo?[ArtworkStore.forgottenKeys] as? Set<String>
        // Posted synchronously inside `forget`; give the sequence its turn to subscribe.
        try await Task.sleep(for: .milliseconds(50))
        await store.forget(like: header)
        #expect(await first == [ArtworkStore.cacheKey(for: header)])
    }
}

/// Small rules the 1.4 screen audit moved into Core.
@Suite("What the audit's screens say")
@MainActor
struct AuditWordingTests {

    private func manifest(_ state: DownloadPart.State) -> DownloadManifest {
        var part = DownloadPart(index: 0, startOffset: 0, duration: 60, fileName: "part-0.mp3")
        part.state = state
        return DownloadManifest(
            id: MediaID(serverID: UUID(), kind: .music, remoteID: "tr-1"),
            title: "A track",
            parts: [part]
        )
    }

    @Test("The word under the download control says what is true")
    func downloadCaption() {
        let none = PlayerDownloadState(manifest: nil)
        let done = PlayerDownloadState(manifest: manifest(.completed))
        let arriving = PlayerDownloadState(manifest: manifest(.downloading(fractionCompleted: 0.4)))
        // The fault: "Download" under an item that was already downloaded.
        #expect(done.caption != none.caption)
        #expect(done.caption == done.title)
        #expect(arriving.caption == none.caption)
    }

    @Test("The eye beside a secret is named for the secret, in whole sentences")
    func revealLabels() {
        var form = ServerSetupForm(kind: .navidrome)
        var labels: Set<String> = []
        for usesKey in [false, true] {
            form.setUsesAPIKey(usesKey)
            for isRevealed in [false, true] {
                labels.insert(form.revealLabel(isRevealed: isRevealed))
            }
        }
        #expect(labels.count == 4)
        // It was the field's name in lower case: "Show api key".
        #expect(!labels.contains { $0.contains("api") })
    }
}
