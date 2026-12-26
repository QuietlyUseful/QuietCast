import Foundation
import Testing
@testable import QuietCastCore

/// A sign-in that stops working while the app is open, which nothing on
/// screen could see (§3.99).
@Suite("A sign-in that expires in use", .serialized)
@MainActor
struct SignInExpiryTests {

    /// A server that can be told to refuse, as the real adapters do.
    private actor FickleServer: MediaServer {
        nonisolated let descriptor: ServerDescriptor
        private let failure: ServerError?
        private var handler: (@Sendable (ServerError) -> Void)?
        private(set) var browses = 0
        private(set) var searches = 0
        init(descriptor: ServerDescriptor, failure: ServerError? = nil) {
            self.descriptor = descriptor
            self.failure = failure
        }
        func onSignInRefused(_ handler: @escaping @Sendable (ServerError) -> Void) { self.handler = handler }
        func refuse() { handler?(.credentialsRejected) }

        var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
        var persistableCredential: ServerCredential { get async throws { .bearerToken("t") } }
        func authenticate() async throws { if let failure { throw failure } }
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage {
            browses += 1
            return .empty
        }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults {
            searches += 1
            return .empty
        }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem { throw ServerError.notFound(id) }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { URLRequest(url: descriptor.baseURL) }
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest { URLRequest(url: descriptor.baseURL) }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    /// The server before a sign-in and the one after it: two objects, one
    /// identity, because the descriptor's id is the library's and a sign-in
    /// keeps it (§3.53).
    private func beforeAndAfterSigningInAgain() -> (old: FickleServer, new: FickleServer) {
        let descriptor = ServerDescriptor(
            kind: .audiobookshelf, displayName: "Books",
            baseURL: URL(string: "https://books.example.test")!, username: "jacob"
        )
        return (FickleServer(descriptor: descriptor), FickleServer(descriptor: descriptor))
    }

    private func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<200 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    /// Audit of 1.3, F2. "Sign in again" was said, and done, and Search went
    /// on asking the object that held the dead sign-in: it compared servers
    /// by `id`, which a sign-in is careful to keep.
    @Test("After signing in again, Search asks the new server, and asks it what is on screen")
    func searchAsksTheServerSignedInToAgain() async {
        let (old, new) = beforeAndAfterSigningInAgain()
        let store = SearchStore(defaults: TestDefaults.named("signin.\(UUID().uuidString)"))
        store.attach(servers: [.audiobook: old])
        store.search("corridor")
        #expect(await eventually { await old.searches == 1 }, "setup: the first server was not asked")

        store.attach(servers: [.audiobook: new])
        // Nothing typed since: the query in the field is still the question.
        #expect(await eventually { await new.searches == 1 }, "the new server was not asked what is on screen")

        store.search("corridors")
        #expect(await eventually { await new.searches == 2 }, "a new query did not go to the new server")
        #expect(await old.searches == 1, "the replaced server was asked again")
    }

    @Test("After signing in again, Library asks the new server")
    func libraryAsksTheServerSignedInToAgain() async {
        let (old, new) = beforeAndAfterSigningInAgain()
        let store = MusicLibraryStore(
            cache: LibraryCache(directory: URL.temporaryDirectory.appending(path: "qc-signin-\(UUID().uuidString)")),
            defaults: TestDefaults.named("signin.\(UUID().uuidString)")
        )
        store.attach(servers: [.audiobook: old])
        await store.load(force: true)
        let before = await old.browses
        #expect(before > 0, "setup: the first server was not asked")

        store.attach(servers: [.audiobook: new])
        await store.load(force: true)
        #expect(await new.browses > 0, "the new server was not asked")
        #expect(await old.browses == before, "the replaced server was asked again")
    }

    @MainActor
    private final class Made {
        var servers: [FickleServer] = []
        /// What each connection in turn is refused with; `nil` to connect.
        var failures: [ServerError?] = []
        var asked: [ServerKind] = []
    }

    /// A store as the next launch finds it: one server saved, none live yet.
    ///
    /// Signed in to by another store over the same Keychain and defaults,
    /// because a store that has just signed in holds the live server, and
    /// connecting it again checks that one and makes no other (audit of 1.3,
    /// F3).
    private func store(_ made: Made) async throws -> ServerStore {
        let credentials = InMemoryCredentialStore()
        let defaults = TestDefaults.named("signin.\(UUID().uuidString)")
        let descriptor = ServerDescriptor(
            kind: .audiobookshelf, displayName: "Books",
            baseURL: URL(string: "https://books.example.test")!, username: "jacob"
        )
        let earlier = ServerStore(credentials: credentials, defaults: defaults)
        try await earlier.commit(.init(descriptor: descriptor, libraries: [], server: FickleServer(descriptor: descriptor)))

        let store = ServerStore(credentials: credentials, defaults: defaults)
        store.serverFactory = { descriptor, _, _ in
            let failure = made.servers.count < made.failures.count ? made.failures[made.servers.count] : nil
            let server = FickleServer(descriptor: descriptor, failure: failure)
            made.servers.append(server)
            return server
        }
        store.onSignInNeeded = { made.asked.append($0.descriptor.kind) }
        return store
    }

    private func waitFor(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test("A refusal in use puts up the Sign in strip, once")
    func refusalShows() async throws {
        let made = Made()
        let store = try await store(made)
        await store.connectAll()
        #expect(store.failureNotices.isEmpty)

        await made.servers[0].refuse()
        await made.servers[0].refuse()

        #expect(await waitFor { store.failureNotices.first?.needsSignIn == true })
        #expect(store.connectedKinds.isEmpty)
        #expect(made.asked == [.audiobookshelf])
        // And what is played next says why at once, without asking again.
        await #expect(throws: ServerError.credentialsRejected) {
            _ = try await store.serverForPlayback(of: .audiobook)
        }
        #expect(made.servers.count == 1)
    }

    @Test("A server just signed in to again is not spoken for by the old one")
    func replacedServerIsIgnored() async throws {
        let made = Made()
        let store = try await store(made)
        await store.connectAll()
        try #require(made.servers.count == 1)
        // Signed in again: a new object for the same saved server.
        let descriptor = try #require(store.connections.first?.descriptor)
        try await store.commit(.init(descriptor: descriptor, libraries: [], server: FickleServer(descriptor: descriptor)))
        await made.servers[0].refuse()
        try await Task.sleep(for: .milliseconds(100))
        #expect(store.failureNotices.isEmpty)
    }

    // MARK: - One live object for each server (audit of 1.3, F3)

    /// "Check now" on a connected server, a retry button, a refresh: each
    /// built a second server from the Keychain beside the live one. The two
    /// then shared one Audiobookshelf refresh token, which the server replaces
    /// at every renewal, and the later of the two to renew was refused.
    @Test("Checking a connected server asks the one in use, and makes no other")
    func checkingDoesNotMakeASecondServer() async throws {
        let made = Made()
        let store = try await store(made)
        await store.connectAll()
        try #require(made.servers.count == 1)
        let live = try #require(store.server(providing: .audiobook))
        let revision = store.serversRevision

        let id = try #require(store.connections.first?.id)
        await store.reconnect(id: id)
        await store.connectAll()
        await store.retryUnreachableServersNow()

        #expect(made.servers.count == 1, "a second server was made beside the live one")
        #expect(store.server(providing: .audiobook) === live)
        #expect(store.serversRevision == revision)
        #expect(store.connectedKinds.contains(.audiobook))
    }

    @Test("A server signed in to is the one checked, not rebuilt from the Keychain")
    func checkingAfterSigningInKeepsTheServer() async throws {
        let made = Made()
        let store = ServerStore(credentials: InMemoryCredentialStore(), defaults: TestDefaults.named("signin.\(UUID().uuidString)"))
        store.serverFactory = { descriptor, _, _ in
            let server = FickleServer(descriptor: descriptor)
            made.servers.append(server)
            return server
        }
        let descriptor = ServerDescriptor(
            kind: .audiobookshelf, displayName: "Books",
            baseURL: URL(string: "https://books.example.test")!, username: "jacob"
        )
        let signedIn = FickleServer(descriptor: descriptor)
        try await store.commit(.init(descriptor: descriptor, libraries: [], server: signedIn))

        await store.reconnect(id: descriptor.id)

        #expect(made.servers.isEmpty, "a second server was made beside the one just signed in to")
        #expect(store.server(providing: .audiobook) === signedIn)
    }

    @Test("Two asks to connect one server make one server")
    func connectingIsNotDoneTwiceAtOnce() async throws {
        let made = Made()
        let store = try await store(made)
        let id = try #require(store.connections.first?.id)

        async let first: Void = store.reconnect(id: id)
        async let second: Void = store.connectAll()
        _ = await (first, second)

        #expect(made.servers.count == 1)
        #expect(store.connectedKinds.contains(.audiobook))
    }

    @Test("Signing in again moves the attachment; checking a server does not")
    func attachmentFollowsTheObject() async throws {
        let made = Made()
        let store = try await store(made)
        await store.connectAll()
        let before = store.attachment

        let descriptor = try #require(store.connections.first?.descriptor)
        try await store.commit(.init(descriptor: descriptor, libraries: [], server: FickleServer(descriptor: descriptor)))

        #expect(store.attachment.kinds == before.kinds)
        #expect(store.attachment != before, "nothing told the screens the server object had changed")
    }

    @Test("Playing connects a server that could not be reached at launch")
    func playingReconnects() async throws {
        let defaults = TestDefaults.named("signin.\(UUID().uuidString)")
        let credentials = InMemoryCredentialStore()
        let descriptor = ServerDescriptor(
            kind: .audiobookshelf, displayName: "Books",
            baseURL: URL(string: "https://books.example.test")!, username: "jacob"
        )
        let first = ServerStore(credentials: credentials, defaults: defaults)
        try await first.commit(.init(descriptor: descriptor, libraries: [], server: FickleServer(descriptor: descriptor)))

        let made = Made()
        made.failures = [.network(detail: "garage")]
        let store = ServerStore(credentials: credentials, defaults: defaults)
        store.serverFactory = { descriptor, _, _ in
            let failure = made.servers.count < made.failures.count ? made.failures[made.servers.count] : nil
            let server = FickleServer(descriptor: descriptor, failure: failure)
            made.servers.append(server)
            return server
        }
        await store.connectAll()
        #expect(store.server(providing: .audiobook) == nil)

        let server = try await store.serverForPlayback(of: .audiobook)
        #expect(server.descriptor.id == descriptor.id)
        #expect(store.connectedKinds.contains(.audiobook))
    }

    // MARK: - The Audiobookshelf adapter

    /// Refuses renewal, and the access token too when told to.
    final class RefusingProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var acceptsToken = false
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let path = request.url?.path() ?? ""
            let status = path == "/api/me" && Self.acceptsToken ? 200 : 401
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "text/plain"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data((status == 200 ? "{}" : "Unauthorized").utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    @Test("Audiobookshelf reports a sign-in only once the token itself is refused", arguments: [false, true])
    func adapterReports(acceptsToken: Bool) async throws {
        RefusingProtocol.acceptsToken = acceptsToken
        let server = AudiobookshelfServer(
            descriptor: ServerDescriptor(kind: .audiobookshelf, displayName: "Books",
                                         baseURL: URL(string: "https://books.example.invalid")!, username: "jacob"),
            credential: .audiobookshelfTokens(access: "a", refresh: "r"),
            protocolClasses: [RefusingProtocol.self]
        )
        await confirmation(expectedCount: acceptsToken ? 0 : 1) { reported in
            await server.onSignInRefused { _ in reported() }
            _ = try? await server.libraries()
        }
    }

    // MARK: - The reminder

    @Test("A reminder is posted off screen only, and once a day for each server")
    func remindsOnceADay() {
        let reminder = SignInReminder(defaults: TestDefaults.named("signin.\(UUID().uuidString)"))
        let (books, music, now) = (UUID(), UUID(), Date())
        #expect(!reminder.shouldRemind(server: books, isOnScreen: true, now: now))
        #expect(reminder.shouldRemind(server: books, isOnScreen: false, now: now))
        #expect(!reminder.shouldRemind(server: books, isOnScreen: false, now: now.addingTimeInterval(3600)))
        #expect(reminder.shouldRemind(server: music, isOnScreen: false, now: now))
        #expect(reminder.shouldRemind(server: books, isOnScreen: false, now: now.addingTimeInterval(25 * 3600)))
    }
}
