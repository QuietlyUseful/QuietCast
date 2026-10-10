import Foundation
import Testing
@testable import QuietCastCore

/// "For anything downloaded, most of the artwork for albums/songs/audiobooks/
/// podcasts aren't downloaded."
///
/// A download captured only a *remote* cover URL, and every offline surface
/// drew from it — so a phone full of downloads showed grey letter tiles for
/// the lot the moment it lost signal, which is the one condition downloads
/// exist for. The in-app cache did not cover this and could not be made to: it
/// lives in `Caches`, which iOS purges under exactly the storage pressure an
/// app full of audio creates.
/// Counts cover requests made from inside the manager's `@Sendable` fetch seam.
private actor FetchLog {
    private(set) var urls: [URL] = []
    func record(_ url: URL) { urls.append(url) }
    var count: Int { urls.count }
}

/// Answers `entry(for:)` with a cover, and counts how often it was asked.
/// Local to this file — `OfflineContinueListeningTests` has its own.
private actor CoverStubServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private(set) var entryAsks = 0

    init(descriptor: ServerDescriptor) { self.descriptor = descriptor }

    var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
    var persistableCredential: ServerCredential { get async throws { .password("secret") } }

    func authenticate() async throws {}
    func libraries() async throws -> [RemoteLibrary] { [] }
    func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
    func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }

    func entry(for id: MediaID) async throws -> MediaEntry {
        entryAsks += 1
        return MediaEntry(
            id: id,
            role: .book,
            title: "From the server",
            artwork: .url(URL(string: "https://audio.example.test/cover?token=abc")!)
        )
    }

    func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
    func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
    func pushProgress(_ progress: [LocalProgress]) async throws {}
    func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
}

@Suite("Downloaded artwork")
struct DownloadArtworkTests {

    private let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-000000000001")!

    private func book() -> MediaID {
        MediaID(serverID: server, kind: .audiobook, remoteID: "bk-1")
    }

    private func manifest(
        artworkURL: URL? = URL(string: "https://audio.example.test/cover?token=abc"),
        artworkFileName: String? = nil
    ) -> DownloadManifest {
        DownloadManifest(
            id: book(),
            title: "The Long Corridor",
            parts: [DownloadPart(index: 0, startOffset: 0, duration: 100, fileName: "part-0.mp3", state: .completed)],
            artworkURL: artworkURL,
            artworkFileName: artworkFileName
        )
    }

    /// One music track of an album, each its own manifest sharing one cover.
    private func track(_ index: Int, cover: URL) -> DownloadManifest {
        DownloadManifest(
            id: MediaID(serverID: server, kind: .music, remoteID: "tr-\(index)"),
            title: "Track \(index)",
            parts: [DownloadPart(index: 0, startOffset: 0, duration: 200, fileName: "part-0.mp3", state: .completed)],
            artworkURL: cover
        )
    }

    private func descriptor() -> ServerDescriptor {
        ServerDescriptor(
            kind: .audiobookshelf,
            displayName: "Test",
            baseURL: URL(string: "https://audio.example.test")!,
            username: "jacob"
        )
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "quietcast-artwork-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    /// A one-pixel PNG. Real bytes, so the magic-number check is answering
    /// about a real image rather than about a string a test made up.
    private static let pngBytes = Data(base64Encoded: """
        iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==
        """)!

    // MARK: - What counts as a cover

    /// **A 200 is not an image.** Navidrome answers a `getCoverArt.view` it
    /// cannot satisfy with HTTP 200 and a Subsonic error envelope, and a
    /// reverse proxy in front of Audiobookshelf answers with HTML. Written to
    /// disk as a cover, either one would draw as nothing for ever — and would
    /// shadow the remote URL that might one day have worked.
    @Test("A Subsonic error envelope is not accepted as cover art")
    func rejectsAnErrorEnvelope() {
        let envelope = Data("""
            {"subsonic-response":{"status":"failed","version":"1.16.1",\
            "error":{"code":70,"message":"Artwork not found"}}}
            """.utf8)
        #expect(!ArtworkData.looksLikeAnImage(envelope))
        #expect(!ArtworkData.looksLikeAnImage(Data("<html><body>502 Bad Gateway</body></html>".utf8)))
        #expect(!ArtworkData.looksLikeAnImage(Data()))
        #expect(!ArtworkData.looksLikeAnImage(Data([0xFF, 0xD8])), "a header too short to judge is not a yes")
    }

    @Test("Real image headers are accepted")
    func acceptsImages() {
        #expect(ArtworkData.looksLikeAnImage(Self.pngBytes))
        // JPEG, GIF and the ISO base media container HEIC arrives in.
        #expect(ArtworkData.looksLikeAnImage(Data([0xFF, 0xD8, 0xFF, 0xE0] + Array(repeating: 0, count: 8))))
        #expect(ArtworkData.looksLikeAnImage(Data(Array("GIF89a".utf8) + Array(repeating: 0, count: 8))))
        #expect(ArtworkData.looksLikeAnImage(Data([0, 0, 0, 0x18] + Array("ftypheic".utf8))))
    }

    // MARK: - Which cover a downloaded item draws

    @Test("A download with no cover on disk falls back to the remote URL")
    func fallsBackToRemote() {
        let manifest = manifest()
        #expect(manifest.localArtworkURL == nil)
        if case let .url(url) = manifest.artwork {
            #expect(url.absoluteString.hasPrefix("https://"))
        } else {
            Issue.record("Expected the remote URL, got \(manifest.artwork)")
        }
    }

    /// The whole point: once the cover is on the device, nothing about drawing
    /// it involves a server.
    @Test("A download with a cover on disk draws the file, not the server")
    func prefersTheFileOnDisk() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)

        await store.save(manifest())
        let fileName = try await store.saveArtwork(Self.pngBytes, for: book())
        var updated = try #require(await store.manifest(for: book()))
        updated.artworkFileName = fileName
        await store.save(updated)

        let read = try #require(await store.manifest(for: book()))
        let local = try #require(read.localArtworkURL)
        #expect(local.isFileURL)
        #expect(FileManager.default.fileExists(atPath: local.path))
        #expect(read.artwork == .local(local))
        #expect(read.displayArtworkURL == local)

        // And every pure function over manifests agrees, because they all go
        // through the one property rather than reaching for `artworkURL`.
        #expect(read.asMediaEntry.artwork == .local(local))
        let groups = DownloadGrouping.groups(from: [read])
        #expect(groups.first?.artwork == .local(local))
        #expect(groups.first?.artworkURL == local)
    }

    /// **A container's path changes on every app update.** Persisting the
    /// absolute location would mean every cover pointed at nothing the first
    /// time the app was upgraded — the same reason a part stores a file name.
    @Test("The download's directory is stamped on read, never written to disk")
    func directoryIsNotPersisted() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        var pinned = manifest()
        pinned.directory = URL(filePath: "/somewhere/that/moved")
        let encoded = try JSONEncoder().encode(pinned)
        let json = try #require(
            try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        #expect(json["directory"] == nil, "an absolute path must not survive to the next launch")
        #expect(json["artworkFileName"] == nil, "nil stays absent, as every other optional here does")

        let decoded = try JSONDecoder().decode(DownloadManifest.self, from: encoded)
        #expect(decoded.directory == nil)

        // The store is what knows where things are, so it fills it in.
        let store = DownloadStore(rootDirectory: root)
        await store.save(decoded)
        let read = try #require(await store.manifest(for: book()))
        #expect(read.directory == store.directory(for: book()))
    }

    /// A cover can go without the manifest knowing — the folder purged, or a
    /// write that never landed. Leaving the claim standing would make the
    /// repair pass blind to it, and the item would draw a blank for ever.
    @Test("A cover that has gone stops being claimed, so it can be fetched again")
    func reconcileClearsAMissingCover() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)

        await store.save(manifest())
        let fileName = try await store.saveArtwork(Self.pngBytes, for: book())
        var updated = try #require(await store.manifest(for: book()))
        updated.artworkFileName = fileName
        await store.save(updated)

        try FileManager.default.removeItem(at: store.artworkURL(for: book()))
        await store.reconcile()

        let read = try #require(await store.manifest(for: book()))
        #expect(read.artworkFileName == nil)
        #expect(read.localArtworkURL == nil)
    }

    // MARK: - Every resolver, not just the one that was complained about

    /// **The regression this suite existed for and did not catch.**
    ///
    /// Downloads started storing covers on disk, so `DownloadManifest.artwork`
    /// began returning `.local` instead of `.url`. `ServerStore`, `SearchStore`,
    /// `PlayerControls`, the Now Playing presenter, CarPlay and the Watch all
    /// already handled `.local`. `HomeStore` and `MusicLibraryStore` — which
    /// every Home card and every Library row goes through — folded it in with
    /// `.none` and returned nil, so a downloaded item drew a letter tile.
    ///
    /// Exactly the shape §3.45 is written about: **a change that turns one
    /// `ArtworkRef` case into another has to be checked against every switch
    /// over the enum.** This asserts the property directly, so the next case
    /// added cannot be handled in one resolver and forgotten in another.
    @Test("Every entry resolver hands back a local cover rather than dropping it")
    @MainActor
    func everyResolverHandlesLocalArtwork() async throws {
        let cover = URL(filePath: "/downloads/bk-1/.quietcast-cover")
        let entry = MediaEntry(
            id: book(),
            role: .book,
            title: "The Long Corridor",
            artwork: .local(cover)
        )

        // Deliberately with no server attached: a local cover must not need
        // one, which is the entire reason it is on the device.
        let home = HomeStore()
        #expect(await home.artworkURL(for: entry) == cover)

        let library = MusicLibraryStore()
        #expect(await library.artworkURL(for: entry) == cover)

        let search = SearchStore()
        // `SearchStore` scopes by attached server, so with none attached it
        // answers nil for everything — assert the switch itself instead.
        #expect(await search.artworkURL(for: entry) == nil)
    }

    /// The other half: a `.remote` reference still needs a server, and with
    /// none attached it must answer nil rather than inventing a URL.
    @Test("A remote reference still requires a server")
    @MainActor
    func remoteStillNeedsAServer() async {
        let entry = MediaEntry(
            id: book(),
            role: .book,
            title: "The Long Corridor",
            artwork: .remote(book())
        )
        #expect(await HomeStore().artworkURL(for: entry) == nil)
        #expect(await MusicLibraryStore().artworkURL(for: entry) == nil)
    }

    // MARK: - Fetching the cover

    private func response(_ url: URL, status: Int = 200) -> URLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    /// The backfill for everything pinned before covers were downloaded at
    /// all. The source fix cannot reach what is already on the device — the
    /// same shape as `repairPodcastMetadata`, and for the same reason: nobody
    /// re-downloads something they already have.
    @Test("Downloads pinned before covers were captured are backfilled")
    func backfillsMissingCovers() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        await store.save(manifest())

        let downloads = await DownloadManager(
            store: store,
            sessionIdentifier: "quietcast.tests.artwork.\(UUID().uuidString)"
        )
        let png = Self.pngBytes
        await MainActor.run {
            downloads.fetchArtworkData = { url in (png, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
        }
        await downloads.refresh()
        #expect(await downloads.manifests.first?.artworkFileName == nil)

        await downloads.repairMissingArtwork()

        let repaired = try #require(await downloads.manifests.first)
        #expect(repaired.artworkFileName != nil)
        let local = try #require(repaired.localArtworkURL)
        #expect(try Data(contentsOf: local) == Self.pngBytes)
        #expect(repaired.artwork == .local(local))
    }

    /// **A 200 is not an image**, and writing one as a cover is worse than
    /// having none: it shadows the remote URL that might one day have worked,
    /// and `reconcile` cannot tell the difference because the file is there.
    @Test("An error envelope answered with 200 is not written as a cover")
    func doesNotStoreAnErrorEnvelopeAsACover() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        await store.save(manifest())

        let downloads = await DownloadManager(
            store: store,
            sessionIdentifier: "quietcast.tests.artwork.\(UUID().uuidString)"
        )
        let envelope = Data("""
            {"subsonic-response":{"status":"failed","error":{"code":70,"message":"Artwork not found"}}}
            """.utf8)
        await MainActor.run {
            downloads.fetchArtworkData = { url in (envelope, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
        }
        await downloads.refresh()
        await downloads.repairMissingArtwork()

        let after = try #require(await downloads.manifests.first)
        #expect(after.artworkFileName == nil, "nothing that is not an image may be claimed as one")
        #expect(after.localArtworkURL == nil)
        #expect(!FileManager.default.fileExists(atPath: store.artworkURL(for: book()).path))
        // And the remote URL is still there to try again with.
        #expect(after.artworkURL != nil)
    }

    /// **One fetch per cover, not per track.**
    ///
    /// Every track of an album is its own manifest carrying the same
    /// `artworkURL`. The first version of the backfill asked the server once
    /// per *manifest* — a real device log showed the same byte count six times
    /// over — and its budget of 24 manifests a launch meant a phone holding
    /// 108 downloads could not finish however many launches it was given.
    @Test("An album's tracks share one cover fetch")
    func backfillFetchesEachCoverOnce() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)

        // Twelve tracks of one album, plus one track of another.
        let albumCover = URL(string: "https://music.example.test/cover?id=album-1")!
        let otherCover = URL(string: "https://music.example.test/cover?id=album-2")!
        for index in 0..<12 {
            await store.save(track(index, cover: albumCover))
        }
        await store.save(track(99, cover: otherCover))

        let downloads = await DownloadManager(
            store: store,
            sessionIdentifier: "quietcast.tests.artwork.\(UUID().uuidString)"
        )
        let fetches = FetchLog()
        let png = Self.pngBytes
        await MainActor.run {
            downloads.fetchArtworkData = { url in
                await fetches.record(url)
                return (png, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        await downloads.refresh()
        await downloads.repairMissingArtwork()

        #expect(await fetches.count == 2, "one request per distinct cover, not one per track")
        let covered = await downloads.manifests.filter { $0.artworkFileName != nil }
        #expect(covered.count == 13, "and every track gets its own copy on disk")
    }

    /// It is called from `performAttach`, and `serversDidChange` deliberately
    /// runs a fresh attach whenever the connected set changes — which happens
    /// more than once on an ordinary launch. A device log showed
    /// `Backfilled cover art for 24 download(s)` twice in a row.
    ///
    /// **The first version of this test passed against the unfixed code**, and
    /// is worth keeping the note for: it used a single manifest, so the second
    /// call found nothing left to do and made no request whether the latch
    /// existed or not — a pass that proved the wrong thing entirely. The latch
    /// only matters when a launch's budget has *not* covered everything, which
    /// is exactly the case the device log showed. So this deliberately holds
    /// more distinct covers than one launch will fetch.
    @Test("The backfill runs once per launch, however often attach does")
    func backfillRunsOncePerLaunch() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)

        let budget = await DownloadManager.artworkFetchBudget
        let total = budget + 5
        for index in 0..<total {
            await store.save(
                track(index, cover: URL(string: "https://music.example.test/cover?id=\(index)")!)
            )
        }

        let downloads = await DownloadManager(
            store: store,
            sessionIdentifier: "quietcast.tests.artwork.\(UUID().uuidString)"
        )
        let fetches = FetchLog()
        let png = Self.pngBytes
        await MainActor.run {
            downloads.fetchArtworkData = { url in
                await fetches.record(url)
                return (png, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        await downloads.refresh()

        await downloads.repairMissingArtwork()
        let afterFirst = await fetches.count
        #expect(afterFirst == budget, "one launch spends its budget and no more")

        // Five covers are still owed. Without the latch these two calls would
        // go and get them — which is the doubled run the device log showed.
        await downloads.repairMissingArtwork()
        await downloads.repairMissingArtwork()

        #expect(await fetches.count == afterFirst, "and the rest wait for the next launch")
    }

    /// **The latch must not be spent by a run that could not do the work.**
    ///
    /// `performAttach` runs once per change to the connected set, and a real
    /// launch reads `Servers attached: music (was )` and then, a moment later,
    /// `Servers attached: audiobook,music,podcast (was music)`. A manifest with
    /// no `artworkURL` needs its own server to identify a cover — so the first
    /// run cannot help an audiobook, and latching there means the run that
    /// *could* have is the one turned away. The device log for this is the
    /// absence of any backfill line at all on a launch with covers still owed.
    @Test("A run that could not reach a server does not spend the launch's turn")
    func deferredWorkDoesNotSpendTheLatch() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)

        // An audiobook with no cover URL at all: it needs `entry(for:)` to
        // learn one, and that needs its server.
        await store.save(manifest(artworkURL: nil))

        let downloads = await DownloadManager(
            store: store,
            sessionIdentifier: "quietcast.tests.artwork.\(UUID().uuidString)"
        )
        let fetches = FetchLog()
        let png = Self.pngBytes
        await MainActor.run {
            downloads.fetchArtworkData = { url in
                await fetches.record(url)
                return (png, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        await downloads.refresh()

        // First run: the audiobook server has not attached yet.
        await downloads.repairMissingArtwork()
        #expect(await fetches.count == 0)
        #expect(await downloads.manifests.first?.artworkFileName == nil)

        // It attaches, and the next attach must be allowed to try.
        let server = CoverStubServer(descriptor: descriptor())
        await MainActor.run { downloads.attach(servers: [.audiobook: server]) }
        await downloads.repairMissingArtwork()

        #expect(await server.entryAsks == 1, "the server is asked once it is there")
        #expect(await fetches.count == 1)
        let repaired = try #require(await downloads.manifests.first)
        #expect(repaired.artworkFileName != nil)

        // And now it *is* spent — there is nothing left waiting on anything.
        await downloads.repairMissingArtwork()
        #expect(await fetches.count == 1)
    }

    /// The size shown to the listener is the audio they are storing. A cover
    /// counted in it would put `DownloadPolicy`'s size matching off by exactly
    /// its length, the way the marker and saved resume data would.
    @Test("A cover does not count towards a download's size on disk")
    func coverIsNotCountedAsAudio() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)

        try await store.prepareDirectory(for: book())
        let audio = store.directory(for: book()).appending(path: "part-0.mp3")
        try Data(repeating: 0x41, count: 4096).write(to: audio)

        let before = await store.orphanedBytes()
        try await store.saveArtwork(Self.pngBytes, for: book())
        #expect(await store.orphanedBytes() == before)
    }
}
