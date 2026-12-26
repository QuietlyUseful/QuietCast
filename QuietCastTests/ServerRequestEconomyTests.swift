import Foundation
import Testing
@testable import QuietCastCore

/// How many times an adapter asks the server for the same thing.
///
/// Both faults here are invisible to any test below the HTTP layer, and both
/// are invisible in the Simulator on the same LAN as the server — which is why
/// they survived. They only show up as a request count.
@Suite("Server request economy", .serialized)
struct ServerRequestEconomyTests {

    // MARK: - Stub

    /// Answers canned bodies by path and counts what was asked for.
    ///
    /// Anything unanticipated is a 404, so a request a test did not expect
    /// fails loudly rather than hanging.
    final class StubProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) private static var bodies: [String: String] = [:]
        nonisolated(unsafe) private static var requested: [String] = []
        private static let lock = NSLock()

        static func install(_ bodies: [String: String]) {
            lock.withLock {
                self.bodies = bodies
                requested = []
            }
        }

        static func requests(for path: String) -> Int {
            lock.withLock { requested.filter { $0 == path }.count }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let path = request.url?.path() ?? ""
            let body = Self.lock.withLock { () -> String? in
                Self.requested.append(path)
                return Self.bodies[path]
            }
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

    private func descriptor(_ kind: ServerKind) -> ServerDescriptor {
        ServerDescriptor(
            kind: kind,
            displayName: "Test",
            baseURL: URL(string: "https://example.invalid")!,
            username: "demo"
        )
    }

    // MARK: - Navidrome: unpaged endpoints

    /// Five of Navidrome's eight browse targets have no `offset` in the
    /// protocol, so the adapter fetches everything and slices client-side.
    /// `MusicLibraryStore` pages at 60 — so scrolling an artist index issued a
    /// fresh `getArtists.view` per page and discarded most of each. The payload
    /// is 190–248 KB against a real library.
    @Test("Paging an artist index does not re-fetch it")
    func artistIndexIsFetchedOncePerWindow() async throws {
        let artists = (0..<100).map {
            #"{"id":"ar\#($0)","name":"Artist \#($0)","albumCount":2}"#
        }.joined(separator: ",")
        StubProtocol.install([
            "/rest/getArtists.view": #"""
            {"subsonic-response":{"status":"ok","version":"1.16.1",
             "artists":{"index":[{"name":"A","artist":[\#(artists)]}]}}}
            """#
        ])

        let server = NavidromeServer(
            descriptor: descriptor(.navidrome),
            credential: .password("demo"),
            protocolClasses: [StubProtocol.self]
        )

        let first = try await server.browse(BrowseRequest(target: .artists, offset: 0, limit: 60))
        let second = try await server.browse(BrowseRequest(target: .artists, offset: 60, limit: 60))

        #expect(first.entries.count == 60)
        #expect(second.entries.count == 40)
        #expect(
            StubProtocol.requests(for: "/rest/getArtists.view") == 1,
            "the second page re-fetched the whole index"
        )
    }

    /// Worse again, because the playlist list evaluates smart playlists: up to
    /// one extra round trip *per unevaluated playlist*, and it ran for every
    /// page rather than every visit.
    @Test("Paging the playlist list does not re-evaluate every smart playlist")
    func playlistEvaluationHappensOncePerWindow() async throws {
        // `readonly: true` with `songCount: 0` is what makes one unevaluated —
        // see `SubsonicPlaylist.hasUnevaluatedCount`.
        let playlists = (0..<3).map {
            #"{"id":"pl\#($0)","name":"Smart \#($0)","songCount":0,"readonly":true}"#
        }.joined(separator: ",")
        StubProtocol.install([
            "/rest/getPlaylists.view": #"""
            {"subsonic-response":{"status":"ok","version":"1.16.1",
             "playlists":{"playlist":[\#(playlists)]}}}
            """#,
            "/rest/getPlaylist.view": #"""
            {"subsonic-response":{"status":"ok","version":"1.16.1",
             "playlist":{"id":"pl0","name":"Smart 0","entry":[]}}}
            """#
        ])

        let server = NavidromeServer(
            descriptor: descriptor(.navidrome),
            credential: .password("demo"),
            protocolClasses: [StubProtocol.self]
        )

        _ = try await server.browse(BrowseRequest(target: .playlists, offset: 0, limit: 2))
        _ = try await server.browse(BrowseRequest(target: .playlists, offset: 2, limit: 2))

        #expect(StubProtocol.requests(for: "/rest/getPlaylists.view") == 1)
        #expect(
            StubProtocol.requests(for: "/rest/getPlaylist.view") == 3,
            "three unevaluated playlists, evaluated once each — not once per page"
        )
    }

    /// The cache must not outlive a change the listener made.
    @Test("Starring something drops the cached browse")
    func favouritingInvalidatesTheCache() async throws {
        StubProtocol.install([
            "/rest/getArtists.view": #"""
            {"subsonic-response":{"status":"ok","version":"1.16.1",
             "artists":{"index":[{"name":"A","artist":[{"id":"ar0","name":"A","albumCount":1}]}]}}}
            """#,
            "/rest/star.view": #"{"subsonic-response":{"status":"ok","version":"1.16.1"}}"#
        ])

        let server = NavidromeServer(
            descriptor: descriptor(.navidrome),
            credential: .password("demo"),
            protocolClasses: [StubProtocol.self]
        )

        _ = try await server.browse(BrowseRequest(target: .artists))
        try await server.setFavourite(
            MediaID(serverID: UUID(), kind: .music, remoteID: "ar0"),
            favourite: true
        )
        _ = try await server.browse(BrowseRequest(target: .artists))

        #expect(
            StubProtocol.requests(for: "/rest/getArtists.view") == 2,
            "a star changes what the list says, so the cached copy is wrong"
        )
    }

    // MARK: - Navidrome: lyrics

    /// Lyrics are asked for per track while the player is open, so a server
    /// without the extension must not be asked at all.
    @Test("Lyrics are only asked of a server that offers them")
    func lyricsOnlyWhenAdvertised() async throws {
        let ping = #"{"subsonic-response":{"status":"ok","version":"1.16.1","type":"navidrome","serverVersion":"0.64.0","openSubsonic":true}}"#
        let lyrics = #"{"subsonic-response":{"status":"ok","version":"1.16.1","lyricsList":{"structuredLyrics":[{"synced":false,"line":[{"value":"Hello"}]}]}}}"#
        let id = MediaID(serverID: UUID(), kind: .music, remoteID: "tr-1")

        StubProtocol.install([
            "/rest/ping.view": ping,
            "/rest/getOpenSubsonicExtensions.view": #"{"subsonic-response":{"status":"ok","version":"1.16.1","openSubsonicExtensions":[{"name":"formPost","versions":[1]}]}}"#,
            "/rest/getLyricsBySongId.view": lyrics
        ])
        let without = NavidromeServer(descriptor: descriptor(.navidrome), credential: .password("demo"), protocolClasses: [StubProtocol.self])
        try await without.authenticate()
        #expect(try await without.lyrics(for: id) == nil)
        #expect(StubProtocol.requests(for: "/rest/getLyricsBySongId.view") == 0)

        StubProtocol.install([
            "/rest/ping.view": ping,
            "/rest/getOpenSubsonicExtensions.view": #"{"subsonic-response":{"status":"ok","version":"1.16.1","openSubsonicExtensions":[{"name":"songLyrics","versions":[1,2]}]}}"#,
            "/rest/getLyricsBySongId.view": lyrics
        ])
        let with = NavidromeServer(descriptor: descriptor(.navidrome), credential: .password("demo"), protocolClasses: [StubProtocol.self])
        try await with.authenticate()
        #expect(try await with.lyrics(for: id)?.lines.map(\.text) == ["Hello"])
        #expect(StubProtocol.requests(for: "/rest/getLyricsBySongId.view") == 1)
    }

    // MARK: - Audiobookshelf: play sessions

    /// **A download opens no play session at all** (pre-submission hardening
    /// C2). It used to open one, and before forensic audit G3 one per part:
    /// `POST api/items/{id}/play` is a listening session on the server, kept
    /// one per device, so a download started while a book played closed the
    /// session that book was being listened in. The expanded item carries the
    /// same track list, so a download reads that, once for the whole item.
    @Test("Downloading every part of a book opens no play session, and reads the item once")
    func downloadingABookOpensNoPlaySession() async throws {
        let tracks = (0..<15).map {
            #"{"index":\#($0),"startOffset":\#($0 * 600),"duration":600,"contentUrl":"/api/items/book-1/file/\#(100 + $0)"}"#
        }.joined(separator: ",")
        StubProtocol.install([
            "/api/items/book-1": #"{"id":"book-1","mediaType":"book","media":{"tracks":[\#(tracks)]}}"#
        ])

        let server = AudiobookshelfServer(
            descriptor: descriptor(.audiobookshelf),
            credential: .bearerToken("token"),
            protocolClasses: [StubProtocol.self]
        )
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book-1")

        var urls: [URL] = []
        for part in 0..<15 {
            let request = try await server.downloadRequest(for: id, part: part, quality: .original)
            if let url = request.url { urls.append(url) }
        }

        #expect(urls.count == 15, "every part still resolves to its own file")
        #expect(Set(urls).count == 15, "and they are fifteen different files")
        #expect(urls.allSatisfy { $0.path().hasSuffix("/download") }, "the per-file route that honours the server's download permission")
        #expect(StubProtocol.requests(for: "/api/items/book-1/play") == 0, "a download is not a listening session")
        #expect(StubProtocol.requests(for: "/api/items/book-1") == 1, "the item is read once for all fifteen parts")
    }

    // MARK: - Audiobookshelf: one item, asked for once (1.3 F9)

    private func bookBody(_ id: String) -> String {
        let chapters = #"[{"id":0,"start":0,"end":600,"title":"One"},{"id":1,"start":600,"end":1200,"title":"Two"}]"#
        let tracks = #"[{"index":0,"startOffset":0,"duration":1200,"contentUrl":"/api/items/\#(id)/file/1"}]"#
        return #"{"id":"\#(id)","mediaType":"book","media":{"metadata":{"title":"Redshirts"},"tracks":\#(tracks),"chapters":\#(chapters)}}"#
    }

    /// What a cold launch does: Home describes the book, its page lists the
    /// chapters, and a download reads the track list, all inside seconds.
    @Test("A book described, then its chapters, then its files, is one request")
    func oneItemServesEveryCaller() async throws {
        StubProtocol.install(["/api/items/book-9": bookBody("book-9")])
        let server = AudiobookshelfServer(
            descriptor: descriptor(.audiobookshelf),
            credential: .bearerToken("token"),
            protocolClasses: [StubProtocol.self]
        )
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book-9")

        let entry = try await server.entry(for: id)
        let chapters = try await server.chapters(for: id)
        let item = try await server.downloadItem(for: entry)

        #expect(chapters.count == 2)
        #expect(item.chapters.count == 2)
        #expect(StubProtocol.requests(for: "/api/items/book-9") == 1, "the same item was fetched again inside seconds")
    }

    @Test("Callers asking at the same moment share one request")
    func simultaneousCallersShareARequest() async throws {
        StubProtocol.install(["/api/items/book-9": bookBody("book-9")])
        let server = AudiobookshelfServer(
            descriptor: descriptor(.audiobookshelf),
            credential: .bearerToken("token"),
            protocolClasses: [StubProtocol.self]
        )
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book-9")

        async let first = server.chapters(for: id)
        async let second = server.chapters(for: id)
        async let third = server.entry(for: id)
        _ = try await (first, second, third)

        #expect(StubProtocol.requests(for: "/api/items/book-9") == 1)
    }

    @Test("A different item is its own request, and a forgotten one is asked for again")
    func otherItemsAndForgetting() async throws {
        StubProtocol.install([
            "/api/items/book-9": bookBody("book-9"),
            "/api/items/book-8": bookBody("book-8")
        ])
        let server = AudiobookshelfServer(
            descriptor: descriptor(.audiobookshelf),
            credential: .bearerToken("token"),
            protocolClasses: [StubProtocol.self]
        )
        let nine = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book-9")
        let eight = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book-8")

        _ = try await server.chapters(for: nine)
        _ = try await server.chapters(for: eight)
        #expect(StubProtocol.requests(for: "/api/items/book-8") == 1)

        await server.forgetRecentItems()
        _ = try await server.chapters(for: nine)
        #expect(StubProtocol.requests(for: "/api/items/book-9") == 2)
    }

    @Test("A failure is not kept: the next caller asks the server again")
    func failuresAreNotKept() async throws {
        StubProtocol.install([:])
        let server = AudiobookshelfServer(
            descriptor: descriptor(.audiobookshelf),
            credential: .bearerToken("token"),
            protocolClasses: [StubProtocol.self]
        )
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book-9")

        await #expect(throws: (any Error).self) { _ = try await server.chapters(for: id) }
        await #expect(throws: (any Error).self) { _ = try await server.chapters(for: id) }
        #expect(StubProtocol.requests(for: "/api/items/book-9") == 2)
    }

    /// **C2 left the session one step earlier** (developer's log,
    /// 2026-10-10: `POST /api/items/…/play`, then the item read, then the
    /// parts). A Download tap resolved the book through `playbackItem`, which
    /// opens a listening session, so downloading one book still closed the
    /// session another was playing in. Through `any MediaServer`, as every
    /// caller reaches it.
    @Test("Queuing a book for download opens no play session, and the parts read nothing more")
    func queuingABookOpensNoPlaySession() async throws {
        let tracks = (0..<4).map {
            #"{"index":\#($0),"startOffset":\#($0 * 600),"duration":600,"contentUrl":"/api/items/book-3/file/\#(300 + $0)"}"#
        }.joined(separator: ",")
        let chapters = #"[{"id":0,"start":0,"end":1200,"title":"One"},{"id":1,"start":1200,"end":2400,"title":"Two"}]"#
        StubProtocol.install([
            "/api/items/book-3": #"{"id":"book-3","mediaType":"book","media":{"tracks":[\#(tracks)],"chapters":\#(chapters)}}"#
        ])
        let server: any MediaServer = AudiobookshelfServer(
            descriptor: descriptor(.audiobookshelf),
            credential: .bearerToken("token"),
            protocolClasses: [StubProtocol.self]
        )
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book-3")
        let entry = MediaEntry(id: id, role: .book, title: "Redshirts", subtitle: "John Scalzi")

        let item = try await server.downloadItem(for: entry)
        for part in 0..<4 {
            _ = try await server.downloadRequest(for: id, part: part, quality: .original)
        }

        #expect(StubProtocol.requests(for: "/api/items/book-3/play") == 0, "queuing a download is not listening")
        #expect(StubProtocol.requests(for: "/api/items/book-3") == 1, "the parts read the item again")
        #expect(item.title == "Redshirts")
        #expect(item.subtitle == "John Scalzi")
        #expect(item.timeline.parts.map(\.startOffset) == [0, 600, 1200, 1800])
        #expect(item.chapters.map(\.title) == ["One", "Two"], "the manifest keeps the chapters for offline play")
    }

    /// **1.1 B2: Retry opened a play session.** DL3 took `POST …/play` out of
    /// Download and the podcast sweep; Retry still refreshed the title
    /// through `playbackItem`, so retrying a failed download closed the
    /// session of whatever was playing. It reads the entry now.
    @MainActor
    @Test("Retrying a failed download opens no play session, and still corrects the title")
    func retryingOpensNoPlaySession() async throws {
        let tracks = (0..<2).map {
            #"{"index":\#($0),"startOffset":\#($0 * 600),"duration":600,"contentUrl":"/api/items/book-5/file/\#(500 + $0)"}"#
        }.joined(separator: ",")
        StubProtocol.install([
            "/api/items/book-5": #"{"id":"book-5","mediaType":"book","media":{"metadata":{"title":"Redshirts","authorName":"John Scalzi"},"tracks":[\#(tracks)]}}"#
        ])
        let server = AudiobookshelfServer(
            descriptor: descriptor(.audiobookshelf),
            credential: .bearerToken("token"),
            protocolClasses: [StubProtocol.self]
        )
        let root = URL.temporaryDirectory.appending(path: "qc-retry-session-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let downloads = DownloadManager(store: store, sessionIdentifier: "quietcast.tests.retry-session.\(UUID().uuidString)")
        downloads.isStreaming = { false }
        downloads.attach(servers: [.audiobook: server])

        let id = MediaID(serverID: server.descriptor.id, kind: .audiobook, remoteID: "book-5")
        var manifest = DownloadManifest(
            id: id, title: "An old title",
            parts: (0..<2).map {
                DownloadPart(index: $0, startOffset: Double($0) * 600, duration: 600, fileName: "part-\($0).mp3")
            }
        )
        for index in manifest.parts.indices { manifest.parts[index].state = .failed(reason: "Server returned 503.") }
        await store.save(manifest)

        await downloads.retry(id)

        #expect(StubProtocol.requests(for: "/api/items/book-5/play") == 0, "a Retry is not listening")
        #expect(await store.manifest(for: id)?.title == "Redshirts")
        #expect(await store.manifest(for: id)?.subtitle == "John Scalzi")
        await downloads.removeAll()
    }

    /// The developer's log, 2026-09-27: every search keystroke fetched
    /// `GET /api/libraries` twice (once per kind the Search tab asks
    /// Audiobookshelf for) before it searched anything. `search` listed the
    /// libraries itself rather than using the lookup every browse caches.
    @Test("Searching as someone types does not re-fetch the library list")
    func searchUsesTheCachedLibraries() async throws {
        StubProtocol.install([
            "/api/libraries": #"{"libraries":[{"id":"lib-1","name":"Audiobooks","mediaType":"book"},{"id":"lib-2","name":"Podcasts","mediaType":"podcast"}]}"#,
            "/api/libraries/lib-1/search": #"{"book":[]}"#,
            "/api/libraries/lib-2/search": #"{"podcast":[]}"#
        ])
        let server = AudiobookshelfServer(
            descriptor: descriptor(.audiobookshelf),
            credential: .bearerToken("token"),
            protocolClasses: [StubProtocol.self]
        )

        for query in ["Ha", "Har", "Harr", "Harry"] {
            _ = try await server.search(query, scope: .kind(.audiobook))
            _ = try await server.search(query, scope: .kind(.podcast))
        }

        #expect(StubProtocol.requests(for: "/api/libraries/lib-1/search") == 4)
        #expect(StubProtocol.requests(for: "/api/libraries") == 1, "the library list was fetched per keystroke")
    }

    /// Found by the tour on the public demo server, 2026-12-25 (§3.100): the
    /// book was in a library the Library tab does not show.
    @Test("Search covers every library, and a search that fails says so")
    func searchCoversEveryLibrary() async throws {
        let libraries = #"{"libraries":[{"id":"lib-1","name":"Audiobooks","mediaType":"book"},{"id":"lib-2","name":"More","mediaType":"book"}]}"#
        let found = #"{"book":[{"libraryItem":{"id":"bk","mediaType":"book","media":{"metadata":{"title":"Fables"},"numTracks":1,"numAudioFiles":1,"duration":60}}}]}"#
        func server() -> AudiobookshelfServer {
            AudiobookshelfServer(descriptor: descriptor(.audiobookshelf), credential: .bearerToken("token"), protocolClasses: [StubProtocol.self])
        }
        StubProtocol.install(["/api/libraries": libraries, "/api/libraries/lib-1/search": #"{"book":[]}"#, "/api/libraries/lib-2/search": found])
        #expect(try await server().search("fables", scope: .kind(.audiobook)).entries.map(\.title) == ["Fables"])
        // One library not answering does not lose the other's.
        StubProtocol.install(["/api/libraries": libraries, "/api/libraries/lib-2/search": found])
        #expect(try await server().search("fables", scope: .kind(.audiobook)).entries.count == 1)
        StubProtocol.install(["/api/libraries": libraries])
        await #expect(throws: (any Error).self) { try await server().search("fables", scope: .kind(.audiobook)) }
    }

    /// **The developer's log, 2026-09-27: three `POST …/play` at once for one
    /// book.** The watchdog restarts parts back to back and `start` does not
    /// wait for one part's request before asking for the next, so callers
    /// inside the first answer's round trip each missed the cache. Downloads
    /// now read the item instead of opening sessions (C2); the sharing rule
    /// is the same.
    @Test("Parts asked for at the same moment share one read of the item")
    func concurrentPartRequestsShareOneRead() async throws {
        let tracks = (0..<6).map {
            #"{"index":\#($0),"startOffset":\#($0 * 600),"duration":600,"contentUrl":"/api/items/book-2/file/\#(200 + $0)"}"#
        }.joined(separator: ",")
        StubProtocol.install([
            "/api/items/book-2": #"{"id":"book-2","mediaType":"book","media":{"tracks":[\#(tracks)]}}"#
        ])
        let server = AudiobookshelfServer(
            descriptor: descriptor(.audiobookshelf),
            credential: .bearerToken("token"),
            protocolClasses: [StubProtocol.self]
        )
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book-2")

        let urls = try await withThrowingTaskGroup(of: URL?.self) { group in
            for part in 0..<6 {
                group.addTask { try await server.downloadRequest(for: id, part: part, quality: .original).url }
            }
            var collected: [URL] = []
            for try await url in group { if let url { collected.append(url) } }
            return collected
        }

        #expect(Set(urls).count == 6)
        #expect(StubProtocol.requests(for: "/api/items/book-2") == 1, "parts asked for together each read the item")
        #expect(StubProtocol.requests(for: "/api/items/book-2/play") == 0)
    }

    @Test("An episode's download is its own file, through the download route, with no session")
    func episodeDownloadReadsTheEpisode() async throws {
        StubProtocol.install([
            "/api/items/show-3": #"""
            {"id":"show-3","mediaType":"podcast","media":{"episodes":[
              {"id":"ep-9","title":"Nine","audioTrack":{"index":1,"startOffset":0,"duration":1200,"contentUrl":"/api/items/show-3/file/909","mimeType":"audio/mpeg"}}]}}
            """#
        ])
        let server = AudiobookshelfServer(
            descriptor: descriptor(.audiobookshelf),
            credential: .bearerToken("token"),
            protocolClasses: [StubProtocol.self]
        )
        let id = MediaID(serverID: UUID(), kind: .podcast, remoteID: "show-3", subID: "ep-9")

        let url = try #require(try await server.downloadRequest(for: id, part: 0, quality: .original).url)

        #expect(url.path() == "/api/items/show-3/file/909/download")
        #expect(StubProtocol.requests(for: "/api/items/show-3/play/ep-9") == 0)
    }

    /// Seen in a device log, 2026-09-26: three `GET /api/libraries` back to
    /// back straight after connecting. Home's audiobook and podcast shelves
    /// and the finish-rule lookup each found the library cache empty and each
    /// fetched it, because nothing was cached until the first one answered.
    @Test("Callers who need the library list at the same moment share one request")
    func concurrentLibraryLookupsShareOneRequest() async throws {
        StubProtocol.install([
            "/api/libraries": #"{"libraries":[{"id":"lib-1","name":"Audiobooks","mediaType":"book"},{"id":"lib-2","name":"Podcasts","mediaType":"podcast"}]}"#
        ])
        let server = AudiobookshelfServer(
            descriptor: descriptor(.audiobookshelf),
            credential: .bearerToken("token"),
            protocolClasses: [StubProtocol.self]
        )
        async let first = server.finishRules()
        async let second = server.finishRules()
        async let third = server.finishRules()
        let rules = try await [first, second, third]

        #expect(rules.allSatisfy { $0.count == 2 })
        #expect(StubProtocol.requests(for: "/api/libraries") == 1)
    }

    /// **The developer's log, 2026-09-26: two `POST …/play` for one episode**:
    /// a Download tap resolved the item through a play session and then asked
    /// for each part through another. Since C2 only playing opens one.
    @Test("Playing an episode opens one session, and downloading it opens none")
    func playThenDownloadOpensOneSession() async throws {
        StubProtocol.install([
            "/api/items/show-1/play/ep-1": #"""
            {"id":"session-1","duration":600,"audioTracks":[{"index":0,"startOffset":0,"duration":600,"contentUrl":"/api/items/show-1/file/1"}],"chapters":[]}
            """#,
            "/api/items/show-1": #"""
            {"id":"show-1","mediaType":"podcast","media":{"episodes":[{"id":"ep-1","audioTrack":{"index":0,"startOffset":0,"duration":600,"contentUrl":"/api/items/show-1/file/1"}}]}}
            """#
        ])
        let server = AudiobookshelfServer(
            descriptor: descriptor(.audiobookshelf),
            credential: .bearerToken("token"),
            protocolClasses: [StubProtocol.self]
        )
        let id = MediaID(serverID: UUID(), kind: .podcast, remoteID: "show-1", subID: "ep-1")
        let entry = MediaEntry(id: id, role: .episode, title: "Episode")

        _ = try await server.playbackItem(for: entry)
        _ = try await server.downloadRequest(for: id, part: 0, quality: .original)

        #expect(StubProtocol.requests(for: "/api/items/show-1/play/ep-1") == 1)
    }

    /// `PlaybackController.enrichChapters` runs for a book or episode that was
    /// downloaded before chapters were captured — which is the case that
    /// touches the server for nothing else at all. It used to fetch them with
    /// `resolveItem`, and on Audiobookshelf resolving an item is
    /// `POST /api/items/{id}/play`: a play session, recorded in the listener's
    /// own history, for audio playing off their phone's disk.
    @Test("Fetching an episode's chapters opens no play session")
    func episodeChaptersComeFromTheItem() async throws {
        StubProtocol.install([
            "/api/items/show-1": """
            {"id":"show-1","mediaType":"podcast","media":{"episodes":[
              {"id":"ep-1","title":"Part one","chapters":[
                {"id":0,"start":0,"end":60,"title":"Cold open"},
                {"id":1,"start":60,"end":900,"title":"The interview"}]}]}}
            """
        ])

        let server = AudiobookshelfServer(
            descriptor: descriptor(.audiobookshelf),
            credential: .bearerToken("token"),
            protocolClasses: [StubProtocol.self]
        )
        let id = MediaID(
            serverID: UUID(), kind: .podcast, remoteID: "show-1", subID: "ep-1"
        )

        let chapters = try await server.chapters(for: id)

        #expect(chapters.map(\.title) == ["Cold open", "The interview"])
        #expect(
            StubProtocol.requests(for: "/api/items/show-1/play/ep-1") == 0,
            "listing chapters opened a play session"
        )
        #expect(StubProtocol.requests(for: "/api/items/show-1") == 1)
    }

    /// The other half of the same method, unchanged and asserted so the episode
    /// branch cannot be added at the book branch's expense.
    @Test("A book's chapters still come from the expanded item")
    func bookChaptersComeFromTheItem() async throws {
        StubProtocol.install([
            "/api/items/book-1": """
            {"id":"book-1","mediaType":"book","media":{"chapters":[
              {"id":0,"start":0,"end":600,"title":"Chapter one"}]}}
            """
        ])

        let server = AudiobookshelfServer(
            descriptor: descriptor(.audiobookshelf),
            credential: .bearerToken("token"),
            protocolClasses: [StubProtocol.self]
        )
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book-1")

        #expect(try await server.chapters(for: id).map(\.title) == ["Chapter one"])
        #expect(StubProtocol.requests(for: "/api/items/book-1/play") == 0)
    }

    /// Audiobookshelf's recent-episodes response carries `page` and `limit`
    /// but no `total`, and the adapter took a missing total to mean "there may
    /// be more" for as long as a page was not empty. The server pages by page
    /// number, so the sweep's next offset of 3 asked for page 3 / 25 = 0: the
    /// same three episodes four times over. The developer's own log showed it
    /// as four identical `recent-episodes` requests, each episode queued for
    /// download three times, and a notification for 9 new episodes when there
    /// were 3.
    @Test("A short page of recent episodes is the last one, and each counts once")
    @MainActor
    func recentEpisodesStopAtAShortPage() async throws {
        StubProtocol.install([
            "/api/libraries": #"{"libraries":[{"id":"lib-2","name":"Podcasts","mediaType":"podcast"}]}"#,
            "/api/libraries/lib-2/recent-episodes": #"""
            {"episodes":[
              {"id":"ep-a1","libraryItemId":"show-a","title":"A1","publishedAt":1790000300000},
              {"id":"ep-a2","libraryItemId":"show-a","title":"A2","publishedAt":1790000200000},
              {"id":"ep-b1","libraryItemId":"show-b","title":"B1","publishedAt":1790000100000}],
             "limit":25,"page":0}
            """#
        ])
        let server = AudiobookshelfServer(
            descriptor: descriptor(.audiobookshelf),
            credential: .bearerToken("token"),
            protocolClasses: [StubProtocol.self]
        )
        let root = URL.temporaryDirectory.appending(path: "qc-recent-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = DownloadManager(
            store: DownloadStore(rootDirectory: root),
            sessionIdentifier: "quietcast.tests.recent.\(UUID().uuidString)"
        )
        let sweeper = PodcastAutoDownloader(
            downloads: downloads,
            defaults: TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        )

        let found = await sweeper.sweep(server: server, progress: [:], autoDownload: false)

        #expect(found.map(\.episode.id.subID) == ["ep-a1", "ep-a2", "ep-b1"])
        #expect(
            StubProtocol.requests(for: "/api/libraries/lib-2/recent-episodes") == 1,
            "a short page with no total was taken to mean there were more"
        )
    }
}
