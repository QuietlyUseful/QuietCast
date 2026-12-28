import AVFoundation
import Foundation
import Testing
@testable import QuietCastCore

/// A server at an address of the test's choosing, that signs in or does not.
private actor GatedStub: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private let refuses: Bool
    init(descriptor: ServerDescriptor, refuses: Bool = false) {
        self.descriptor = descriptor
        self.refuses = refuses
    }

    var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
    var persistableCredential: ServerCredential { get async throws { .bearerToken("t") } }
    func authenticate() async throws {
        if refuses { throw ServerError.gatewayRefused(.signInPage) }
    }
    func libraries() async throws -> [RemoteLibrary] { [] }
    func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
    func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
    func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
    func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL)
    }
    func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
        URLRequest(url: descriptor.baseURL.appending(path: "api/items/\(id.remoteID)/file/\(part)"))
    }
    func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
    func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
    func pushProgress(_ progress: [LocalProgress]) async throws {}
    func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
}

/// 1.4, F12 (§3.115): headers for a server behind an access gateway.
///
/// Serialised, and every address its own: the registry is the process's.
@Suite("Request headers", .serialized)
struct RequestHeadersTests {

    private static let token = [
        RequestHeader(name: "CF-Access-Client-Id", value: "id.access"),
        RequestHeader(name: "CF-Access-Client-Secret", value: "s3cret"),
    ]

    private func address(_ path: String = "") -> URL {
        URL(string: "https://gate-\(UUID().uuidString.lowercased()).example.invalid\(path)")!
    }

    // MARK: - Which requests carry them

    @Test("A request inside the address carries them, and no other does")
    func onlyInsideTheAddress() throws {
        let headers = RequestHeaders()
        let base = URL(string: "https://books.example.invalid/abs")!
        headers.set(Self.token, for: base)

        func sent(_ url: String) -> String? {
            headers.applied(to: URLRequest(url: URL(string: url)!)).value(forHTTPHeaderField: "CF-Access-Client-Secret")
        }
        #expect(sent("https://books.example.invalid/abs/api/me") == "s3cret")
        #expect(sent("https://BOOKS.example.invalid/abs") == "s3cret")
        #expect(sent("https://books.example.invalid/other") == nil, "another server on the same host")
        #expect(sent("https://books.example.invalid/abs/../rest/x") == nil, "a path that climbs out")
        #expect(sent("http://books.example.invalid/abs/api/me") == nil, "in the clear")
        #expect(sent("https://books.example.invalid:8443/abs/api/me") == nil, "another port")
        #expect(sent("https://elsewhere.example.invalid/abs/api/me") == nil)
        #expect(sent("http://192.168.1.10:13378/api/me") == nil, "the address at home")
    }

    @Test("They never replace a header the request already has")
    func neverOverTheAppsOwn() {
        let headers = RequestHeaders()
        let base = URL(string: "https://music.example.invalid")!
        headers.set([RequestHeader(name: "authorization", value: "Basic cHJveHk=")], for: base)

        var signed = URLRequest(url: base.appending(path: "api/me"))
        signed.setValue("Bearer mine", forHTTPHeaderField: "Authorization")
        #expect(headers.applied(to: signed).value(forHTTPHeaderField: "Authorization") == "Bearer mine")
        #expect(headers.applied(to: URLRequest(url: base)).value(forHTTPHeaderField: "Authorization") == "Basic cHJveHk=")
    }

    @Test("Taking them away takes them off the next request")
    func removing() {
        let headers = RequestHeaders()
        let base = URL(string: "https://music.example.invalid")!
        headers.set(Self.token, for: base)
        headers.set([], for: base)
        #expect(headers.applied(to: URLRequest(url: base)).allHTTPHeaderFields?.isEmpty != false)
        #expect(!headers.hasHeaders(for: base))
    }

    // MARK: - Every way a request leaves

    /// Records what each request carried.
    final class GateProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) private static var log: [(path: String, id: String?, secret: String?)] = []
        private static let lock = NSLock()
        static func reset() { lock.withLock { log = [] } }
        static var requests: [(path: String, id: String?, secret: String?)] { lock.withLock { log } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let path = request.url?.path() ?? ""
            let secret = request.value(forHTTPHeaderField: "CF-Access-Client-Secret")
            Self.lock.withLock {
                Self.log.append((path, request.value(forHTTPHeaderField: "CF-Access-Client-Id"), secret))
            }
            let (status, type, body): (Int, String, String)
            if secret != "s3cret" {
                // As Cloudflare Access answers a stranger: its own page.
                (status, type, body) = (200, "text/html", "<html><title>Sign in</title></html>")
            } else if path == "/api/me" {
                (status, type, body) = (200, "application/json", #"{"id":"u1","username":"helen","type":"user"}"#)
            } else if path == "/api/libraries" {
                (status, type, body) = (200, "application/json", #"{"libraries":[{"id":"lib-1","name":"Audiobooks","mediaType":"book"}]}"#)
            } else if path == "/status" {
                (status, type, body) = (200, "application/json", #"{"app":"audiobookshelf","isInit":true}"#)
            } else {
                (status, type, body) = (200, "application/json", "{}")
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    @MainActor
    private func store(_ credentials: CredentialStoring = InMemoryCredentialStore()) -> ServerStore {
        let store = ServerStore(
            credentials: credentials,
            defaults: TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        )
        store.serverFactory = { descriptor, credential, updated in
            AudiobookshelfServer(
                descriptor: descriptor, credential: credential, credentialUpdated: updated,
                protocolClasses: [GateProtocol.self]
            )
        }
        return store
    }

    @Test("A sign-in behind a gateway carries them from its first request, and they are kept with it")
    @MainActor
    func signInCarriesThem() async throws {
        GateProtocol.reset()
        let base = address()
        defer { RequestHeaders.shared.set([], for: base) }
        let credentials = InMemoryCredentialStore()
        let store = store(credentials)

        let pending = try await store.testAndCommit(
            kind: .audiobookshelf, baseURL: base, username: "", credential: .apiKey("key-1"),
            requestHeaders: Self.token
        )

        let asked = GateProtocol.requests
        #expect(!asked.isEmpty)
        #expect(asked.allSatisfy { $0.secret == "s3cret" && $0.id == "id.access" }, "a request went without them: \(asked)")
        #expect(try credentials.requestHeaders(for: pending.descriptor.id) == Self.token)
        #expect(store.requestHeaders(for: pending.descriptor.id) == Self.token)
        #expect(RequestHeaders.shared.headers(for: base.appending(path: "api/items/1/cover")) == Self.token)
    }

    @Test("Without them the gateway's page is what answers, and nothing is left behind")
    @MainActor
    func aFailedSignInLeavesNothing() async throws {
        GateProtocol.reset()
        let base = address()
        let store = store()

        await #expect(throws: ServerError.self) {
            _ = try await store.testAndCommit(
                kind: .audiobookshelf, baseURL: base, username: "", credential: .apiKey("key-1"),
                requestHeaders: [RequestHeader(name: "CF-Access-Client-Secret", value: "wrong")]
            )
        }
        #expect(GateProtocol.requests.contains { $0.secret == "wrong" }, "the headers typed were not tried")
        #expect(RequestHeaders.shared.headers(givenFor: base).isEmpty)
        #expect(store.connections.isEmpty)
    }

    @Test("Signing in again without saying keeps them; removing the server removes them")
    @MainActor
    func keptAndRemoved() async throws {
        let base = address()
        defer { RequestHeaders.shared.set([], for: base) }
        let credentials = InMemoryCredentialStore()
        let store = ServerStore(
            credentials: credentials,
            defaults: TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        )
        store.serverFactory = { descriptor, _, _ in GatedStub(descriptor: descriptor) }

        let first = try await store.testAndCommit(
            kind: .audiobookshelf, baseURL: base, username: "helen", credential: .password("x"),
            requestHeaders: Self.token
        )
        let again = try await store.testAndCommit(
            kind: .audiobookshelf, baseURL: base, username: "helen", credential: .password("y")
        )
        #expect(again.descriptor.id == first.descriptor.id)
        #expect(try credentials.requestHeaders(for: first.descriptor.id) == Self.token)
        #expect(RequestHeaders.shared.headers(givenFor: base) == Self.token)

        store.remove(id: first.descriptor.id)
        #expect(try credentials.requestHeaders(for: first.descriptor.id).isEmpty)
        #expect(RequestHeaders.shared.headers(givenFor: base).isEmpty, "a removed server's token was still being sent")
    }

    @Test("A saved server's headers change with no sign-in, and what the address said is reported")
    @MainActor
    func changedForASavedServer() async throws {
        let base = address()
        defer { RequestHeaders.shared.set([], for: base) }
        let credentials = InMemoryCredentialStore()
        let store = ServerStore(
            credentials: credentials,
            defaults: TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        )
        store.serverFactory = { descriptor, _, _ in GatedStub(descriptor: descriptor) }
        let id = try await store.testAndCommit(
            kind: .audiobookshelf, baseURL: base, username: "helen", credential: .password("x")
        ).descriptor.id

        store.askMain = { _, _, _ in .server }
        #expect(await store.setRequestHeaders(Self.token, for: id) == .answered)
        #expect(RequestHeaders.shared.headers(givenFor: base) == Self.token)

        // The main address often cannot be reached from home: kept anyway.
        store.askMain = { _, _, _ in .nothing }
        let one = [Self.token[0]]
        #expect(await store.setRequestHeaders(one, for: id) == .notTried)
        #expect(try credentials.requestHeaders(for: id) == one)

        store.askMain = { _, _, _ in .somethingElse }
        #expect(await store.setRequestHeaders(Self.token, for: id) == .notTheServer)

        #expect(await store.setRequestHeaders([], for: id) == .removed)
        #expect(RequestHeaders.shared.headers(givenFor: base).isEmpty)
        #expect(await store.setRequestHeaders(Self.token, for: UUID()) == .failed)
    }

    @Test("A store with a saved server sends its headers from launch")
    @MainActor
    func publishedAtLaunch() async throws {
        let base = address()
        defer { RequestHeaders.shared.set([], for: base) }
        let credentials = InMemoryCredentialStore()
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        let first = ServerStore(credentials: credentials, defaults: defaults)
        first.serverFactory = { descriptor, _, _ in GatedStub(descriptor: descriptor) }
        _ = try await first.testAndCommit(
            kind: .audiobookshelf, baseURL: base, username: "helen", credential: .password("x"),
            requestHeaders: Self.token
        )
        RequestHeaders.shared.set([], for: base)

        // The next launch: nothing has connected, and a download may start.
        _ = ServerStore(credentials: credentials, defaults: defaults)
        #expect(RequestHeaders.shared.headers(givenFor: base) == Self.token)
    }

    @Test("A stream goes through the loader that can send them")
    func streamsUseTheLoader() {
        let base = address()
        defer { RequestHeaders.shared.set([], for: base) }
        let file = base.appending(path: "api/items/1/file/2.m4b")
        let pins = PinnedHosts(savedIn: TestDefaults.named("quietcast.tests.\(UUID().uuidString)"))

        #expect(!PinnedStream.needsLoader(file, pins: pins))
        #expect(!(PinnedStream.playerItem(for: file, pins: pins).asset is PinnedStreamAsset))

        RequestHeaders.shared.set(Self.token, for: base)
        #expect(PinnedStream.needsLoader(file, pins: pins))
        #expect(PinnedStream.playerItem(for: file, pins: pins).asset is PinnedStreamAsset)
        #expect(!PinnedStream.needsLoader(URL(string: "https://elsewhere.example.invalid/a.mp3")!, pins: pins))
    }

    @Test("A download's request carries them")
    @MainActor
    func downloadsCarryThem() async throws {
        let base = address()
        defer { RequestHeaders.shared.set([], for: base) }
        RequestHeaders.shared.set(Self.token, for: base)
        let server = GatedStub(descriptor: ServerDescriptor(
            kind: .audiobookshelf, displayName: "Books", baseURL: base, username: "helen"
        ))
        let root = URL.temporaryDirectory.appending(path: "qc-headers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = TransferEnginePortTests.FakeEngine()
        let downloads = DownloadManager(store: DownloadStore(rootDirectory: root), makeEngine: { _, _, delegate in
            engine.delegate = delegate
            return engine
        })
        downloads.attach(servers: [.audiobook: server])
        let item = PlaybackItem(
            id: MediaID(serverID: server.descriptor.id, kind: .audiobook, remoteID: "book-1"),
            title: "A long book",
            timeline: Timeline(sequentialDurations: [(60, .remote(base.appending(path: "p0.mp3")))])
        )

        await downloads.download(item)
        for _ in 0..<300 where engine.tasks.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }

        let request = try #require(engine.tasks.first?.request)
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Secret") == "s3cret")
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "id.access")
    }

    @Test("A redirect to another host does not take them with it")
    func redirectsLeaveThemBehind() {
        let base = address()
        defer { RequestHeaders.shared.set([], for: base) }
        RequestHeaders.shared.set(Self.token, for: base)
        let original = RequestHeaders.shared.applied(to: URLRequest(url: base.appending(path: "api/items/1/cover")))

        // Foundation hands the delegate the new request with the old headers.
        var away = original
        away.url = URL(string: "https://cdn.example.invalid/cover.jpg")!
        let stripped = RedirectPolicy.stripped(away, leaving: original)
        #expect(stripped.value(forHTTPHeaderField: "CF-Access-Client-Secret") == nil)
        #expect(stripped.value(forHTTPHeaderField: "CF-Access-Client-Id") == nil)

        var within = original
        within.url = base.appending(path: "api/items/1/cover.jpg")
        #expect(RedirectPolicy.stripped(within, leaving: original).value(forHTTPHeaderField: "CF-Access-Client-Secret") == "s3cret")
    }

    // MARK: - Kept as the sign-in is

    @Test("The sealed store keeps them beside the sign-in, and loses them with it")
    func sealedStore() throws {
        let directory = URL.temporaryDirectory.appending(path: "qc-headers-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = EncryptedFileCredentialStore(
            directory: directory, sealing: EncryptedFileCredentialStoreTests.StandInSealing()
        )
        let id = UUID()
        #expect(try store.requestHeaders(for: id).isEmpty)

        try store.saveRequestHeaders(Self.token, for: id)
        #expect(try store.requestHeaders(for: id) == Self.token)
        #expect(try store.storedServerIDs() == [id], "headers with no sign-in were not found to be swept")
        let onDisk = try Data(contentsOf: directory.appending(path: "\(id.uuidString).headers.sealed"))
        #expect(String(decoding: onDisk, as: UTF8.self).contains("s3cret") == false, "written in the clear")

        try store.save(.bearerToken("t"), for: id)
        try store.saveRequestHeaders([], for: id)
        #expect(try store.requestHeaders(for: id).isEmpty)
        #expect(try store.credential(for: id) == .bearerToken("t"), "removing the headers removed the sign-in")

        try store.saveRequestHeaders(Self.token, for: id)
        try store.delete(for: id)
        #expect(try store.requestHeaders(for: id).isEmpty)
        #expect(try store.storedServerIDs().isEmpty)
    }

    // MARK: - What the form takes

    @Test("The Cloudflare Access button adds its two names once")
    func cloudflarePreset() {
        var form = RequestHeaderForm(kind: .audiobookshelf)
        #expect(form.offersCloudflareAccess)
        form.add()
        form.addCloudflareAccess()
        #expect(form.rows.map(\.name) == RequestHeaderForm.cloudflareAccess, "the empty row was left above them")
        #expect(!form.offersCloudflareAccess)
        #expect(form.headers.isEmpty == false)
        #expect(form.problem != nil, "names with no values were accepted")
        #expect(form.isIncomplete)

        form.rows[0].value = " id.access "
        form.rows[1].value = "s3cret"
        #expect(form.problem == nil)
        #expect(!form.isIncomplete)
        #expect(form.headers == Self.token, "the value was not trimmed")
        #expect(form.hasChanged)
        #expect(!RequestHeaderForm(kind: .audiobookshelf, headers: Self.token).hasChanged)

        // Saved: nothing to save, and the rows are the ones that were typed in.
        let rows = form.rows.map(\.id)
        form.settle(as: form.headers)
        #expect(!form.hasChanged)
        #expect(form.rows.map(\.id) == rows, "the fields were made again")
    }

    @Test(
        "What cannot be sent is refused",
        arguments: [
            ("", "value"), ("X-Token", ""), ("X Token", "v"), ("X-Token:", "v"), ("Host", "v"),
            ("user-agent", "v"), ("Cookie", "a=b"), ("X-Token", "a\r\nX-Other: b"),
        ]
    )
    func refused(name: String, value: String) {
        var form = RequestHeaderForm(kind: .navidrome)
        form.rows = [.init(name: name, value: value)]
        #expect(form.problem != nil, "\(name): \(value.debugDescription) was accepted")
    }

    @Test("Authorization is Audiobookshelf's own, and free for a proxy in front of Navidrome")
    func authorization() {
        var books = RequestHeaderForm(kind: .audiobookshelf)
        books.rows = [.init(name: "Authorization", value: "Basic cHJveHk=")]
        #expect(books.problem != nil)

        var music = RequestHeaderForm(kind: .navidrome)
        music.rows = [.init(name: "Authorization", value: "Basic cHJveHk=")]
        #expect(music.problem == nil)

        music.rows.append(.init(name: "authorization", value: "again"))
        #expect(music.problem != nil, "the same name twice")
    }

    @Test("There is room for six, and an empty row is not a header")
    func rows() {
        var form = RequestHeaderForm(kind: .navidrome)
        for _ in 0..<10 { form.add() }
        #expect(form.rows.count == RequestHeaderForm.most)
        #expect(form.headers.isEmpty)
        #expect(form.problem == nil)
        #expect(!form.hasChanged)
        let first = form.rows[0].id
        form.remove(first)
        #expect(form.rows.count == RequestHeaderForm.most - 1)
    }
}
