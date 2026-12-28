import Foundation
import Testing
@testable import QuietCastCore
@testable import QuietCast

/// **Credentials live in the Keychain, in the memory of the server they belong
/// to, and on the request on its way to that server. Nowhere else.**
///
/// That is what `docs/quietcast-privacy.md` promised, and on 2026-10-03 it was
/// untrue in five places at once, all the same shape: a URL an adapter had
/// signed, kept after the request it was signed for. Read off the developer's
/// own signed-in simulators (values never printed):
///
/// - `manifests.json`: 77 of 77 cover URLs carried Navidrome's `u`/`t`/`s`.
/// - `Library/Caches/QuietCastArtwork`: every file *name* was the base64 of a
///   signed URL. Base64 is an encoding, not a hash.
/// - `Cache.db`: 313 of 332 cached responses were keyed by a URL carrying
///   Audiobookshelf's `token=`, because both sessions used `.default`.
/// - The cookie jar held Audiobookshelf's 30-day `refresh_token`, set by
///   `/login` even when the tokens are asked for in the body.
/// - `last-played.json` (backed up) takes the cover of anything played from
///   the Downloads tab, which was the manifest's signed URL.
///
/// And one line in the system log: a lock-screen cover that failed to load
/// logged its `URLError` as `.public`, and a `URLError`'s description is its
/// whole failing URL.
@Suite("Credentials stay in the Keychain", .serialized)
struct CredentialHygieneTests {

    /// A Navidrome cover URL as every build before this one signed it.
    static let signedNavidromeCover = URL(string:
        "https://music.example.test/rest/getCoverArt.view?v=1.16.1&c=QuietCast&f=json&u=jacob&t=26719a1196d2a940705a59634eb18eab&s=c19b2d&id=al-1&size=600"
    )!
    /// An Audiobookshelf cover URL as every build before this one signed it.
    static let signedAudiobookshelfCover = URL(string:
        "https://books.example.test/api/items/li-1/cover?width=600&token=eyJSECRETTOKEN"
    )!

    /// Whether any credential, of any server kind, is in `text`.
    static func carriesSecret(_ text: String) -> Bool {
        ["26719a1196d2a940705a59634eb18eab", "c19b2d", "eyJSECRETTOKEN", "hunter2", "u=jacob", "apiKey="]
            .contains { text.contains($0) }
    }

    private static func temporaryDirectory() -> URL {
        let url = URL.temporaryDirectory.appending(path: "qc-credentials-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - What is written to disk

    @Test("A download's record never holds a signed cover URL")
    func manifestOnDisk() async throws {
        let root = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let id = MediaID(serverID: UUID(), kind: .music, remoteID: "tr-1")
        var manifest = DownloadManifest(
            id: id, title: "Track",
            parts: [DownloadPart(index: 0, startOffset: 0, duration: 100, fileName: "part-0.flac")]
        )
        manifest.artworkURL = Self.signedNavidromeCover
        await store.save(manifest)

        let written = try String(
            contentsOf: root.appending(path: "QuietCastDownloads/manifests.json"), encoding: .utf8
        )
        #expect(!Self.carriesSecret(written), "manifests.json held a credential")
        // The cover is still known, so it can still be fetched and signed then.
        #expect(written.contains("getCoverArt.view"))
        #expect(written.contains("al-1"))
    }

    @Test("Download records written by an earlier build are cleaned when they are read")
    func manifestWrittenBefore() async throws {
        let root = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = MediaID(serverID: UUID(), kind: .music, remoteID: "tr-1")
        var manifest = DownloadManifest(
            id: id, title: "Track",
            parts: [DownloadPart(index: 0, startOffset: 0, duration: 100, fileName: "part-0.flac")]
        )
        // Built unsigned and signed by hand in the JSON, so this is the old
        // shape of the file whatever the encoder in this build does.
        manifest.artworkURL = URL(string: "https://music.example.test/rest/getCoverArt.view?id=al-1&size=600")!
        let entry = try JSONEncoder().encode(manifest)
        let legacy = String(decoding: entry, as: UTF8.self)
            .replacingOccurrences(of: "id=al-1", with: "u=jacob&t=26719a1196d2a940705a59634eb18eab&s=c19b2d&id=al-1")
        #expect(Self.carriesSecret(legacy), "the fixture must start out holding the credential")
        let file = "{\"version\":1,\"manifests\":{\"\(id.description)\":\(legacy)}}"
        let folder = root.appending(path: "QuietCastDownloads", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(file.utf8).write(to: folder.appending(path: "manifests.json"))

        let store = DownloadStore(rootDirectory: root)
        #expect(await store.manifest(for: id) != nil, "the manifest itself must survive the clean")
        let after = try String(contentsOf: folder.appending(path: "manifests.json"), encoding: .utf8)
        #expect(!Self.carriesSecret(after), "an earlier build's credential stayed on disk")
    }

    @Test("A saved queue never holds a signed cover URL")
    @MainActor
    func snapshotOnDisk() throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PlaybackSnapshotStore(directory: directory)
        let entry = MediaEntry(
            id: MediaID(serverID: UUID(), kind: .audiobook, remoteID: "li-1"),
            role: .book, title: "Book",
            artwork: .url(Self.signedAudiobookshelfCover)
        )
        store.save(PlaybackSnapshot(entries: [entry], index: 0, itemTime: 30, updatedAt: Date()))

        let written = try String(contentsOf: directory.appending(path: "last-played.json"), encoding: .utf8)
        #expect(!Self.carriesSecret(written), "last-played.json held a credential, and it is backed up")
        #expect(written.contains("li-1"))
    }

    @Test("A saved queue written by an earlier build is cleaned when it is read")
    @MainActor
    func snapshotWrittenBefore() throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let entry = MediaEntry(
            id: MediaID(serverID: UUID(), kind: .audiobook, remoteID: "li-1"),
            role: .book, title: "Book",
            artwork: .url(URL(string: "https://books.example.test/api/items/li-1/cover?width=600")!)
        )
        let snapshot = PlaybackSnapshot(entries: [entry], index: 0, itemTime: 30, updatedAt: Date())
        let legacy = String(decoding: try JSONEncoder().encode([MediaKind.audiobook: snapshot]), as: UTF8.self)
            .replacingOccurrences(of: "width=600", with: "width=600&token=eyJSECRETTOKEN")
        #expect(Self.carriesSecret(legacy), "the fixture must start out holding the credential")
        try Data(legacy.utf8).write(to: directory.appending(path: "last-played.json"))

        let store = PlaybackSnapshotStore(directory: directory)
        #expect(store.snapshot(for: .audiobook) != nil, "the queue itself must survive the clean")
        let after = try String(contentsOf: directory.appending(path: "last-played.json"), encoding: .utf8)
        #expect(!Self.carriesSecret(after), "an earlier build's credential stayed on disk")
    }

    @Test("A cached cover's file name is not its URL, and does not change with the salt")
    func artworkCacheKey() {
        let first = ArtworkCache.cacheKey(for: Self.signedNavidromeCover)
        let resalted = ArtworkCache.cacheKey(for: URL(string:
            "https://music.example.test/rest/getCoverArt.view?v=1.16.1&c=QuietCast&f=json&u=jacob&t=0f1e2d3c4b5a69788796a5b4c3d2e1f0&s=zz99aa&id=al-1&size=600"
        )!)
        #expect(first == resalted, "the same cover must be the same file, or the cache never hits for Navidrome")
        #expect(first.count == 64 && first.allSatisfy(\.isHexDigit), "a name must be a digest, not an encoding")
        #expect(first != ArtworkCache.cacheKey(for: URL(string:
            "https://music.example.test/rest/getCoverArt.view?id=al-2&size=600"
        )!), "different covers must stay different")
    }

    // MARK: - What the networking keeps

    @Test("The server sessions keep no cache, no cookie jar of the system's, and no TLS below 1.2")
    func sessionConfiguration() throws {
        let client = ServerHTTPClient(descriptor: ServerDescriptor(
            kind: .audiobookshelf, displayName: "Books",
            baseURL: URL(string: "https://books.example.test")!, username: "jacob"
        ))
        for configuration in [try #require(client.configuration), try #require(PinnedURLSession.shared.platform as? URLSessionTransport).configuration] {
            #expect(configuration.urlCache == nil, "a URL cache writes signed URLs and Authorization headers to Cache.db")
            #expect(configuration.httpCookieStorage !== HTTPCookieStorage.shared, "the shared jar persists Audiobookshelf's refresh_token")
            #if canImport(Darwin)
            #expect(configuration.tlsMinimumSupportedProtocolVersion == .TLSv12)
            #endif
        }
    }

    @Test("What an earlier build left in the shared cache and cookie jar is cleared")
    func legacyHTTPState() throws {
        let caches = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: caches) }
        let defaults = TestDefaults.named("qc.credentials.\(UUID().uuidString)")
        for name in ["Cache.db", "Cache.db-wal", "Cache.db-shm"] {
            try Data("u=jacob".utf8).write(to: caches.appending(path: name))
        }
        let url = URL(string: "https://purge.example.test/api/me")!
        let cookie = try #require(HTTPCookie(properties: [
            .domain: "purge.example.test", .path: "/", .name: "refresh_token", .value: "eyJSECRETTOKEN",
            .expires: Date().addingTimeInterval(3600)
        ]))
        HTTPCookieStorage.shared.setCookie(cookie)
        // **A cache of the test's own, written to disk before the purge.** On
        // `URLCache.shared` this failed one run in three: a store's write to
        // disk is asynchronous, and when it landed after the purge it stayed
        // for good, which no deadline cures. In the app nothing writes to the
        // shared cache any more, so there is no write to race; the test is
        // what wrote one, so the test waits for it.
        let cache = URLCache(memoryCapacity: 1 << 20, diskCapacity: 4 << 20, directory: caches.appending(path: "own-cache"))
        cache.storeCachedResponse(
            CachedURLResponse(response: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, data: Data("{}".utf8)),
            for: URLRequest(url: url)
        )
        let written = Date().addingTimeInterval(3)
        while cache.currentDiskUsage == 0, Date() < written { Thread.sleep(forTimeInterval: 0.02) }

        LegacyHTTPState.purge(defaults: defaults, cachesDirectory: caches, urlCache: cache)

        #expect(HTTPCookieStorage.shared.cookies(for: url)?.isEmpty ?? true)
        // Removal is asynchronous too, so it is waited for, with a deadline.
        let removed = Date().addingTimeInterval(3)
        while cache.cachedResponse(for: URLRequest(url: url)) != nil, Date() < removed {
            Thread.sleep(forTimeInterval: 0.02)
        }
        #expect(cache.cachedResponse(for: URLRequest(url: url)) == nil)
        #expect(!FileManager.default.fileExists(atPath: caches.appending(path: "Cache.db").path()))
    }

    @Test("A shared cache something has open is left for the next launch, not deleted from under it")
    func openCacheIsNotDeleted() throws {
        // The first version emptied the cache through its API, which opens the
        // database, then deleted the files: SQLite logged "BUG IN CLIENT OF
        // libsqlite3.dylib … vnode unlinked while in use" on the developer's
        // phone (2026-10-04).
        let caches = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: caches) }
        let defaults = TestDefaults.named("qc.credentials.\(UUID().uuidString)")
        let database = caches.appending(path: "Cache.db")
        try Data("u=jacob".utf8).write(to: database)

        let handle = try FileHandle(forReadingFrom: database)
        LegacyHTTPState.purge(defaults: defaults, cachesDirectory: caches)
        #expect(FileManager.default.fileExists(atPath: database.path(percentEncoded: false)), "deleted while open")
        #expect(!defaults.bool(forKey: LegacyHTTPState.filesDeletedKey), "must be tried again next launch")

        try handle.close()
        LegacyHTTPState.purge(defaults: defaults, cachesDirectory: caches)
        #expect(!FileManager.default.fileExists(atPath: database.path(percentEncoded: false)))
        #expect(defaults.bool(forKey: LegacyHTTPState.filesDeletedKey))
    }

    /// What Navidrome answers an unsigned cover request with: HTTP 200 and an
    /// error envelope.
    static let refusal = Data(#"{"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":10,"message":"Required parameter is missing"}}}"#.utf8)
    static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01])

    @Test("A cover the server refused is not kept, so it cannot shadow the real one")
    func refusedCoverIsNotCached() async throws {
        // Since covers are named by a digest that no longer changes with the
        // salt, a refusal written to disk would be drawn as nothing for good:
        // a cover asked for before its server has connected gets exactly that.
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let answers = Answers([Self.refusal, Self.jpeg])
        let cache = ArtworkCache(directory: directory) { url in
            (await answers.next(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let cover = URL(string: "https://music.example.test/rest/getCoverArt.view?id=al-1&size=600")!

        await #expect(throws: (any Error).self, "a refusal is not a cover") {
            _ = try await cache.data(for: cover)
        }
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []).isEmpty)
        #expect(try await cache.data(for: cover) == Self.jpeg, "the next attempt must reach the server")
    }

    @Test("A refusal an earlier build cached is thrown away and the cover fetched properly")
    func cachedRefusalHeals() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cover = URL(string: "https://music.example.test/rest/getCoverArt.view?id=al-1&size=600")!
        try Self.refusal.write(to: directory.appending(path: "\(ArtworkCache.cacheKey(for: cover)).image"))
        let cache = ArtworkCache(directory: directory) { url in
            (Self.jpeg, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(try await cache.data(for: cover) == Self.jpeg)
    }

    @Test("A failed fetch does not carry its signed URL out in the error")
    func fetchErrorsAreRedacted() async {
        // Port 9, the discard port: refused at once, nothing to wait for.
        let url = URL(string: "https://127.0.0.1:9/rest/getCoverArt.view?id=al-1&u=jacob&t=26719a1196d2a940705a59634eb18eab&s=c19b2d")!
        do {
            _ = try await PinnedURLSession.data(from: url)
            Issue.record("a refused connection must throw")
        } catch {
            #expect(!Self.carriesSecret(String(describing: error)), "this is what AudioSessionManager logged as .public")
            #expect((error as? URLError) != nil, "the code must survive, callers read it")
        }
    }

    // MARK: - Where a credential may go

    @Test("A Navidrome cover URL carries no credential until it is fetched")
    func navidromeCoverUnsigned() async throws {
        let server = NavidromeServer(
            descriptor: ServerDescriptor(kind: .navidrome, displayName: "Music",
                baseURL: URL(string: "https://music.example.test")!, username: "jacob"),
            credential: .password("sesame")
        )
        let cover = try await server.artworkURL(for: MediaID(serverID: UUID(), kind: .music, remoteID: "al-1"), size: 600)
        #expect(!CredentialRedaction.carriesCredentials(cover), "\(cover.path())")

        let signed = try #require(await server.signedRequest(for: cover))
        let names = URLComponents(url: try #require(signed.url), resolvingAgainstBaseURL: false)?
            .queryItems?.map(\.name) ?? []
        for required in ["u", "t", "s", "v", "c", "f", "id", "size"] {
            #expect(names.filter { $0 == required }.count == 1, "\(required) must appear exactly once")
        }
        // Signing what an earlier build stored must not double the parameters.
        let resigned = try #require(await server.signedRequest(for: Self.signedNavidromeCover))
        let again = URLComponents(url: try #require(resigned.url), resolvingAgainstBaseURL: false)?
            .queryItems?.map(\.name) ?? []
        #expect(again.filter { $0 == "t" }.count == 1)
    }

    @Test("An Audiobookshelf cover goes with a header, never with the token in its URL")
    func audiobookshelfCoverUnsigned() async throws {
        let server = AudiobookshelfServer(
            descriptor: ServerDescriptor(kind: .audiobookshelf, displayName: "Books",
                baseURL: URL(string: "https://books.example.test")!, username: "jacob"),
            credential: .bearerToken("eyJSECRETTOKEN")
        )
        let cover = try await server.artworkURL(for: MediaID(serverID: UUID(), kind: .audiobook, remoteID: "li-1"), size: 600)
        #expect(!Self.carriesSecret(cover.absoluteString), "a token in a cover URL is in every proxy's access log")

        let signed = try #require(await server.signedRequest(for: Self.signedAudiobookshelfCover))
        #expect(signed.value(forHTTPHeaderField: "Authorization") == "Bearer eyJSECRETTOKEN")
        #expect(signed.url?.query()?.contains("token") != true)
    }

    @Test("A server signs only what is on its own address")
    func signsOnlyItsOwnOrigin() async throws {
        let server = NavidromeServer(
            descriptor: ServerDescriptor(kind: .navidrome, displayName: "Music",
                baseURL: URL(string: "https://music.example.test")!, username: "jacob"),
            credential: .apiKey("APIKEY-SECRET")
        )
        for elsewhere in [
            "https://music.example.test.attacker.example/rest/getCoverArt.view?id=1",
            "https://attacker.example/rest/getCoverArt.view?id=1",
            "http://music.example.test/rest/getCoverArt.view?id=1",
            "https://music.example.test:8443/rest/getCoverArt.view?id=1"
        ] {
            #expect(await server.signedRequest(for: URL(string: elsewhere)!) == nil, "\(elsewhere)")
        }
        #expect(await server.signedRequest(for: URL(string: "https://MUSIC.example.test/rest/getCoverArt.view?id=1")!) != nil)
    }

    @Test("Two servers on one host: each URL goes to the server whose path it is under")
    func longestBaseWins() async throws {
        let music = NavidromeServer(
            descriptor: ServerDescriptor(kind: .navidrome, displayName: "Music",
                baseURL: URL(string: "https://home.example.test")!, username: "jacob"),
            credential: .password("sesame")
        )
        let books = AudiobookshelfServer(
            descriptor: ServerDescriptor(kind: .audiobookshelf, displayName: "Books",
                baseURL: URL(string: "https://home.example.test/abs")!, username: "jacob"),
            credential: .bearerToken("eyJSECRETTOKEN")
        )
        let signers = SigningServers()
        signers.update([music, books])

        let cover = await signers.request(for: URL(string: "https://home.example.test/abs/api/items/1/cover")!)
        #expect(cover.value(forHTTPHeaderField: "Authorization") == "Bearer eyJSECRETTOKEN")
        #expect(cover.url?.query()?.contains("u=jacob") != true, "Navidrome's credential must not go to the books")

        let art = await signers.request(for: URL(string: "https://home.example.test/rest/getCoverArt.view?id=1")!)
        #expect(art.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(art.url?.query()?.contains("u=jacob") == true)

        // A path that merely starts with the same letters is not inside it.
        let neighbour = await signers.request(for: URL(string: "https://home.example.test/absent/cover")!)
        #expect(neighbour.value(forHTTPHeaderField: "Authorization") == nil)

        let stranger = await signers.request(for: URL(string: "https://elsewhere.example/cover")!)
        #expect(stranger.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(stranger.url?.query() == nil)
    }

    @Test("A redirect that leaves the server takes none of its credentials along")
    func crossOriginRedirectIsStripped() async throws {
        let covers = URLSessionTransport(PinnedURLSession.policy)
        var original = URLRequest(url: URL(string: "https://books.example.test/api/items/1/cover")!)
        original.setValue("Bearer eyJSECRETTOKEN", forHTTPHeaderField: "Authorization")
        let task = URLSession(configuration: .ephemeral).dataTask(with: original)
        // Foundation copies the original's headers onto the redirected request
        // (measured in HostileServerTests), so that is what the delegate is given.
        var next = URLRequest(url: URL(string: "https://cdn.example.test/cover.jpg")!)
        next.allHTTPHeaderFields = original.allHTTPHeaderFields
        let response = HTTPURLResponse(url: original.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: nil)!

        let followed: URLRequest? = await withCheckedContinuation { continuation in
            covers.delegate.urlSession(URLSession.shared, task: task, willPerformHTTPRedirection: response, newRequest: next) {
                continuation.resume(returning: $0)
            }
        }
        let request = try #require(followed, "cover art may still follow a redirect to another host")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    // MARK: - Logs

    @Test("An error's description in a log names no host, no address and none of the server's words")
    func serverErrorsLogSafely() {
        let cases: [ServerError] = [
            .untrustedCertificate(host: "music.myhome.example"),
            .network(detail: "Couldn't find music.myhome.example. Check the address for typos."),
            .httpStatus(code: 404, detail: "<p>music.myhome.example has no such page</p>"),
            .invalidURL("https://jacob:hunter2@music.myhome.example/rest"),
            .remote(code: 40, message: "Wrong username or password for jacob")
        ]
        for error in cases {
            let logged = String(describing: error)
            #expect(!logged.contains("myhome") && !logged.contains("jacob") && !logged.contains("hunter2"), "\(logged)")
        }
        #expect(String(describing: ServerError.httpStatus(code: 404, detail: "x")).contains("404"), "the shape stays")
        #expect(String(describing: ServerError.remote(code: 40, message: "x")).contains("40"))
    }

    // MARK: - Signing in

    @Test("An address with a password in it is refused rather than saved in plain text")
    @MainActor
    func addressWithCredentials() {
        #expect(ServerStore.parseBaseURL("https://jacob:hunter2@music.example.test") == nil)
        #expect(ServerStore.parseBaseURL("jacob:hunter2@music.example.test") == nil)
        #expect(ServerStore.addressCarriesCredentials("jacob:hunter2@music.example.test"))
        #expect(!ServerStore.addressCarriesCredentials("music.example.test:4533"))
        #expect(ServerStore.parseBaseURL("music.example.test:4533") != nil)
    }

    @Test("A password saved inside an address by an earlier build is taken out of the preferences")
    @MainActor
    func savedAddressWithCredentials() throws {
        let defaults = TestDefaults.named("qc.credentials.\(UUID().uuidString)")
        let saved = ServerDescriptor(
            kind: .navidrome, displayName: "music.example.test",
            baseURL: URL(string: "https://jacob:hunter2@music.example.test")!, username: "jacob"
        )
        defaults.set(try JSONEncoder().encode([saved]), forKey: ServerStore.descriptorsKey)

        let store = ServerStore(credentials: InMemoryCredentialStore(), defaults: defaults)

        let stored = String(decoding: try #require(defaults.data(forKey: ServerStore.descriptorsKey)), as: UTF8.self)
        #expect(!stored.contains("hunter2"), "UserDefaults is a plain-text plist, and it is backed up")
        #expect(store.connections.first?.descriptor.baseURL.user == nil)
        #expect(store.connections.first?.descriptor.id == saved.id, "the server's identity must survive")
    }

    @Test("An Audiobookshelf sign-in keeps its refresh token")
    func audiobookshelfKeepsRefreshToken() async throws {
        let server = AudiobookshelfServer(
            descriptor: ServerDescriptor(kind: .audiobookshelf, displayName: "Books",
                baseURL: URL(string: "https://books.example.test")!, username: "jacob"),
            credential: .password("hunter2"),
            protocolClasses: [ShortLivedLoginProtocol.self]
        )
        try await server.authenticate()
        let stored = try await server.persistableCredential
        #expect(stored == .audiobookshelfTokens(access: "access-1", refresh: "refresh-1"),
                "storing only the access token signs the listener out an hour later")
        if case .password = stored { Issue.record("the password must never be what is stored") }
    }

    @Test("A token renewed after signing in is saved, and one renewed before it is not")
    @MainActor
    func renewalAfterCommitIsSaved() async throws {
        let credentials = InMemoryCredentialStore()
        let defaults = TestDefaults.named("qc.credentials.\(UUID().uuidString)")
        let store = ServerStore(credentials: credentials, defaults: defaults)
        let captured = CapturedRenewal()
        store.serverFactory = { descriptor, credential, updated in
            captured.renew = updated
            return RenewingStubServer(descriptor: descriptor)
        }

        let pending = try await store.test(
            kind: .audiobookshelf, baseURL: URL(string: "https://books.example.test")!,
            username: "jacob", password: "hunter2"
        )
        let renew = try #require(captured.renew)
        renew(.audiobookshelfTokens(access: "too-early", refresh: "r0"))
        #expect(try credentials.credential(for: pending.descriptor.id) == nil,
                "nothing may reach the Keychain for a server that was never added")

        try await store.commit(pending)
        renew(.audiobookshelfTokens(access: "access-2", refresh: "refresh-2"))
        #expect(try credentials.credential(for: pending.descriptor.id) == .audiobookshelfTokens(access: "access-2", refresh: "refresh-2"),
                "a rotated refresh token that is not saved is a sign-out at the next launch")
    }

    @Test("Removing a server takes its signed resume data with it")
    func resumeDataGoesWithTheServer() async throws {
        let root = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let gone = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "li-1")
        let kept = MediaID(serverID: UUID(), kind: .music, remoteID: "tr-1")
        for id in [gone, kept] {
            await store.save(DownloadManifest(
                id: id, title: "x",
                parts: [DownloadPart(index: 0, startOffset: 0, duration: 1, fileName: "part-0.pending")]
            ))
            await store.saveResumeData(Data("token=eyJSECRETTOKEN".utf8), forPart: 0, of: id)
        }

        await store.discardResumeData(forServer: gone.serverID)

        #expect(await store.resumeData(forPart: 0, of: gone) == nil)
        #expect(await store.resumeData(forPart: 0, of: kept) != nil)
        #expect(await store.manifest(for: gone) != nil, "the download itself is the listener's, and stays")
    }

    // MARK: - Pins

    @Test("A pinned certificate is found whatever case the address was typed in")
    func pinsIgnoreCase() {
        let hosts = PinnedHosts()
        hosts.update([PinScope(host: "Music.Example.TEST", port: 443): "AB:CD"])
        #expect(hosts.fingerprint(for: PinScope(host: "music.example.test", port: 443)) == "AB:CD")
        #expect(hosts.fingerprint(for: URL(string: "https://MUSIC.example.test/rest/getCoverArt.view")!) == "AB:CD")

        let policy = HTTPTransportPolicy.server(ServerDescriptor(
            kind: .navidrome, displayName: "Music",
            baseURL: URL(string: "https://Music.Example.TEST")!, username: "jacob",
            pinnedCertificateSHA256: "AB:CD"
        ))
        #expect(policy.pin(PinScope(host: "music.example.test", port: 443)) == "AB:CD")
        #expect(policy.pin(PinScope(host: "other.example.test", port: 443)) == nil)
        #expect(policy.pin(PinScope(host: "music.example.test", port: 8443)) == nil)
    }
}

/// Audiobookshelf 2.26+ with the legacy token withheld: an access token that
/// expires, and a refresh token.
final class ShortLivedLoginProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = request.url?.path() == "/login"
            ? #"{"user":{"accessToken":"access-1","refreshToken":"refresh-1"}}"#
            : "{}"
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Hands out one answer per fetch, in order, then repeats the last.
private actor Answers {
    private var queue: [Data]
    init(_ answers: [Data]) { queue = answers }
    func next() -> Data { queue.count > 1 ? queue.removeFirst() : queue[0] }
}

/// The `credentialUpdated` closure `ServerStore` handed the server it built.
@MainActor
final class CapturedRenewal {
    var renew: (@Sendable (ServerCredential) -> Void)?
}

/// Signs in and hands back a token, like Audiobookshelf, without a network.
actor RenewingStubServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    init(descriptor: ServerDescriptor) { self.descriptor = descriptor }

    var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
    var persistableCredential: ServerCredential { get async throws { .audiobookshelfTokens(access: "access-1", refresh: "refresh-1") } }
    func authenticate() async throws {}
    func libraries() async throws -> [RemoteLibrary] { [] }
    func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
    func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
    func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { URLRequest(url: descriptor.baseURL) }
    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { URLRequest(url: descriptor.baseURL) }
    func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
    func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
    func pushProgress(_ progress: [LocalProgress]) async throws {}
    func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
}
