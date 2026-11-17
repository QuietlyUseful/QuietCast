import Foundation
import Testing
@testable import QuietCastCore

/// A stand-in server, so the store's logic can be exercised without a network.
private actor StubServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private let libraryList: [RemoteLibrary]
    private let authenticateError: ServerError?

    private(set) var authenticateCallCount = 0
    private(set) var didAuthenticate = false

    /// Mirrors Audiobookshelf: the password is exchanged during login and only
    /// the token is persistable afterwards.
    private var token: String?
    private let exchangesPasswordForToken: Bool

    init(
        descriptor: ServerDescriptor,
        libraries: [RemoteLibrary] = [],
        authenticateError: ServerError? = nil,
        exchangesPasswordForToken: Bool = false
    ) {
        self.descriptor = descriptor
        libraryList = libraries
        self.authenticateError = authenticateError
        self.exchangesPasswordForToken = exchangesPasswordForToken
    }

    var capabilities: ServerCapabilities {
        get async { descriptor.kind == .navidrome ? .navidrome() : .audiobookshelf() }
    }

    var persistableCredential: ServerCredential {
        get async throws {
            if exchangesPasswordForToken {
                guard let token else { throw ServerError.notAuthenticated }
                return .bearerToken(token)
            }
            return .password("secret")
        }
    }

    func authenticate() async throws {
        authenticateCallCount += 1
        if let authenticateError { throw authenticateError }
        if exchangesPasswordForToken { token = "issued-token" }
        didAuthenticate = true
    }

    func libraries() async throws -> [RemoteLibrary] {
        guard didAuthenticate else { throw ServerError.notAuthenticated }
        return libraryList
    }

    func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
    func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
    func playbackItem(for id: MediaID) async throws -> PlaybackItem {
        throw ServerError.notFound(id)
    }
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

private func descriptor(_ kind: ServerKind) -> ServerDescriptor {
    ServerDescriptor(
        kind: kind,
        displayName: "Test",
        baseURL: URL(string: "https://media.example.test")!,
        username: "jacob"
    )
}

@Suite("Server store")
@MainActor
struct ServerStoreTests {

    private func makeStore(
        credentials: CredentialStoring = InMemoryCredentialStore()
    ) -> (ServerStore, any KeyValueStore, CredentialStoring) {
        let suiteName = "quietcast.tests.\(UUID().uuidString)"
        let defaults = TestDefaults.named(suiteName)
        return (ServerStore(credentials: credentials, defaults: defaults), defaults, credentials)
    }

    // MARK: - The bug this suite exists for

    @Test("Commit keeps the authenticated instance rather than an unauthenticated rebuild")
    func commitKeepsAuthenticatedServer() async throws {
        let (store, _, _) = makeStore()
        let descriptor = descriptor(.audiobookshelf)
        let server = StubServer(
            descriptor: descriptor,
            libraries: [RemoteLibrary(id: "1", name: "Books", kind: .audiobook)],
            exchangesPasswordForToken: true
        )
        try await server.authenticate()

        try await store.commit(
            .init(descriptor: descriptor, libraries: [], server: server)
        )

        // The stored server must be usable straight away. An earlier version
        // rebuilt it here and never authenticated the replacement, so this call
        // threw .notAuthenticated.
        let stored = try #require(store.server(id: descriptor.id))
        let libraries = try await stored.libraries()
        #expect(libraries.count == 1)
        #expect(await (stored as? StubServer)?.authenticateCallCount == 1)
    }

    @Test("Commit stores the credential the adapter asks for, not the password")
    func commitStoresAdapterCredential() async throws {
        let credentials = InMemoryCredentialStore()
        let (store, _, _) = makeStore(credentials: credentials)
        let descriptor = descriptor(.audiobookshelf)
        let server = StubServer(descriptor: descriptor, exchangesPasswordForToken: true)
        try await server.authenticate()

        try await store.commit(.init(descriptor: descriptor, libraries: [], server: server))

        // The setup screen promises the password is exchanged and not kept.
        // If this ever regresses, that promise becomes a lie.
        #expect(try credentials.credential(for: descriptor.id) == .bearerToken("issued-token"))
    }

    @Test("Subsonic keeps its password, because it re-salts a token per request")
    func commitStoresPasswordForSubsonic() async throws {
        let credentials = InMemoryCredentialStore()
        let (store, _, _) = makeStore(credentials: credentials)
        let descriptor = descriptor(.navidrome)
        let server = StubServer(descriptor: descriptor)
        try await server.authenticate()

        try await store.commit(.init(descriptor: descriptor, libraries: [], server: server))

        #expect(try credentials.credential(for: descriptor.id) == .password("secret"))
    }

    // MARK: - Identity across sign-ins

    /// A `ServerDescriptor.id` is not this connection's identity, it is the
    /// **library's**: `MediaID` embeds it, so it is the first field of the key
    /// every download manifest, every locally-recorded position and every saved
    /// queue is filed under. `test` used to mint a fresh `UUID()` on every call
    /// and `commit` replaces the descriptor of that kind wholesale, so signing
    /// in again renamed every track on the server — and a phone holding 4.6GB
    /// of downloaded music streamed all of it, because nothing Library handed
    /// the player matched a manifest any more. See
    /// `ServerIdentityMigrationTests`.
    @Test("Signing in to the same server again keeps its identity")
    func signingInAgainKeepsIdentity() async throws {
        let (store, _, _) = makeStore()
        store.serverFactory = { descriptor, _, _ in StubServer(descriptor: descriptor) }

        let first = try await store.test(
            kind: .navidrome,
            baseURL: URL(string: "https://music.example.test")!,
            username: "jacob",
            password: "secret"
        )
        try await store.commit(first)

        // A rotated password, an expired token, a keychain lost to a CLI
        // install — every one of them ends back on this screen.
        let again = try await store.test(
            kind: .navidrome,
            baseURL: URL(string: "https://music.example.test")!,
            username: "jacob",
            password: "a-new-password"
        )

        #expect(again.descriptor.id == first.descriptor.id)
        try await store.commit(again)
        #expect(store.connections.count == 1)
        #expect(store.connections[0].descriptor.id == first.descriptor.id)
    }

    @Test("A trailing slash is not a different server")
    func normalisedURLKeepsIdentity() async throws {
        let (store, _, _) = makeStore()
        store.serverFactory = { descriptor, _, _ in StubServer(descriptor: descriptor) }

        let first = try await store.test(
            kind: .navidrome,
            baseURL: URL(string: "https://music.example.test")!,
            username: "jacob",
            password: "secret"
        )
        try await store.commit(first)

        // People paste `https://music.example.com/` about as often as they paste
        // it clean, and the match is made after `normalise` for that reason.
        let again = try await store.test(
            kind: .navidrome,
            baseURL: URL(string: "https://music.example.test/")!,
            username: "jacob",
            password: "secret"
        )

        #expect(again.descriptor.id == first.descriptor.id)
    }

    @Test("A different library takes a new identity")
    func differentServerTakesNewIdentity() async throws {
        let (store, _, _) = makeStore()
        store.serverFactory = { descriptor, _, _ in StubServer(descriptor: descriptor) }

        let first = try await store.test(
            kind: .navidrome,
            baseURL: URL(string: "https://music.example.test")!,
            username: "jacob",
            password: "secret"
        )
        try await store.commit(first)

        // Another host, and another account on the same host, are both other
        // people's libraries. Reusing the id would file their downloads and
        // positions under one identity.
        let elsewhere = try await store.test(
            kind: .navidrome,
            baseURL: URL(string: "https://other.example.test")!,
            username: "jacob",
            password: "secret"
        )
        #expect(elsewhere.descriptor.id != first.descriptor.id)

        let someoneElse = try await store.test(
            kind: .navidrome,
            baseURL: URL(string: "https://music.example.test")!,
            username: "sam",
            password: "secret"
        )
        #expect(someoneElse.descriptor.id != first.descriptor.id)
    }

    @Test("The sole server for each kind is reported only when it is unambiguous")
    func reportsSoleServerPerKind() async throws {
        let (store, _, _) = makeStore()

        #expect(store.soleServerIDByKind.isEmpty)
        #expect(store.savedServerIDs.isEmpty)

        for kind in ServerKind.allCases {
            let descriptor = descriptor(kind)
            let server = StubServer(descriptor: descriptor)
            try await server.authenticate()
            try await store.commit(.init(descriptor: descriptor, libraries: [], server: server))
        }

        // Audiobookshelf serves two kinds; both point at the one descriptor.
        let byKind = store.soleServerIDByKind
        #expect(byKind.count == MediaKind.allCases.count)
        #expect(byKind[.audiobook] == byKind[.podcast])
        #expect(byKind[.music] != byKind[.audiobook])
        #expect(store.savedServerIDs.count == 2)
    }

    // MARK: - Connection bookkeeping

    @Test("Reconnecting the same kind replaces rather than duplicates")
    func replacesSameKind() async throws {
        let (store, _, _) = makeStore()

        for host in ["https://first.example.test", "https://second.example.test"] {
            let descriptor = ServerDescriptor(
                kind: .navidrome,
                displayName: host,
                baseURL: URL(string: host)!,
                username: "jacob"
            )
            let server = StubServer(descriptor: descriptor)
            try await server.authenticate()
            try await store.commit(.init(descriptor: descriptor, libraries: [], server: server))
        }

        #expect(store.connections.count == 1)
        #expect(store.connections[0].descriptor.baseURL.absoluteString == "https://second.example.test")
    }

    @Test("Both kinds can be connected at once")
    func holdsBothKinds() async throws {
        let (store, _, _) = makeStore()

        for kind in ServerKind.allCases {
            let descriptor = descriptor(kind)
            let server = StubServer(descriptor: descriptor)
            try await server.authenticate()
            try await store.commit(.init(descriptor: descriptor, libraries: [], server: server))
        }

        #expect(store.connections.count == 2)
        #expect(store.connection(kind: .navidrome) != nil)
        #expect(store.connection(kind: .audiobookshelf) != nil)
    }

    @Test("Routes each media kind to the server that owns it")
    func routesByMediaKind() async throws {
        let (store, _, _) = makeStore()

        for kind in ServerKind.allCases {
            let descriptor = descriptor(kind)
            let server = StubServer(descriptor: descriptor)
            try await server.authenticate()
            try await store.commit(.init(descriptor: descriptor, libraries: [], server: server))
        }

        #expect(store.server(providing: .music)?.kind == .navidrome)
        #expect(store.server(providing: .audiobook)?.kind == .audiobookshelf)
        #expect(store.server(providing: .podcast)?.kind == .audiobookshelf)
    }

    @Test("Removing a server clears its credential and its live connection")
    func removeClearsEverything() async throws {
        let credentials = InMemoryCredentialStore()
        let (store, _, _) = makeStore(credentials: credentials)
        let descriptor = descriptor(.navidrome)
        let server = StubServer(descriptor: descriptor)
        try await server.authenticate()
        try await store.commit(.init(descriptor: descriptor, libraries: [], server: server))

        store.remove(id: descriptor.id)

        #expect(store.connections.isEmpty)
        #expect(store.server(id: descriptor.id) == nil)
        #expect(try credentials.credential(for: descriptor.id) == nil)
        #expect(!store.hasAnyServer)
    }

    @Test("Saved servers are restored on the next launch")
    func descriptorsPersist() async throws {
        let credentials = InMemoryCredentialStore()
        let suiteName = "quietcast.tests.\(UUID().uuidString)"
        let defaults = TestDefaults.named(suiteName)
        let descriptor = descriptor(.navidrome)

        let first = ServerStore(credentials: credentials, defaults: defaults)
        let server = StubServer(descriptor: descriptor)
        try await server.authenticate()
        try await first.commit(.init(descriptor: descriptor, libraries: [], server: server))

        let second = ServerStore(credentials: credentials, defaults: defaults)
        #expect(second.connections.count == 1)
        #expect(second.connections[0].descriptor.id == descriptor.id)
        // Restored but not yet online — connectAll has not run.
        #expect(second.connections[0].status == .idle)
    }

    // MARK: - Partial availability

    @Test("Connected kinds reflect status, not merely being configured")
    func connectedKindsFollowStatus() async throws {
        // A saved-but-offline server counts for nothing. Keying a view on
        // `connections.count` instead is what left the Library attached to an
        // empty set of servers and stuck on "nothing connected".
        let (store, _, _) = makeStore()
        let descriptor = descriptor(.navidrome)
        let server = StubServer(descriptor: descriptor)
        try await server.authenticate()

        #expect(store.connectedKinds.isEmpty)

        try await store.commit(.init(descriptor: descriptor, libraries: [], server: server))

        #expect(store.connectedKinds == [.music])
    }

    @Test("One server being down leaves the other's kinds available")
    func oneServerDownDoesNotBlockTheOther() async throws {
        let (store, _, _) = makeStore()

        let music = descriptor(.navidrome)
        let musicServer = StubServer(descriptor: music)
        try await musicServer.authenticate()
        try await store.commit(.init(descriptor: music, libraries: [], server: musicServer))

        // Audiobookshelf is configured but never connected.
        let books = descriptor(.audiobookshelf)
        let booksServer = StubServer(descriptor: books, authenticateError: .credentialsRejected)
        try? await booksServer.authenticate()

        #expect(store.connectedKinds == [.music])
        #expect(store.serversByKind[.music] != nil)
        #expect(store.serversByKind[.audiobook] == nil)
        #expect(store.serversByKind[.podcast] == nil)
    }

    @Test("serversByKind maps every kind its owner serves")
    func serversByKindCoversOwnedKinds() async throws {
        let (store, _, _) = makeStore()
        let books = descriptor(.audiobookshelf)
        let server = StubServer(descriptor: books)
        try await server.authenticate()
        try await store.commit(.init(descriptor: books, libraries: [], server: server))

        // One Audiobookshelf connection answers for both of its kinds.
        #expect(store.connectedKinds == [.audiobook, .podcast])
        #expect(store.serversByKind[.audiobook] != nil)
        #expect(store.serversByKind[.podcast] != nil)
        #expect(store.serversByKind[.music] == nil)
    }

    // MARK: - URL parsing

    @Test("A bare host is treated as https, never http")
    func bareHostDefaultsToHTTPS() {
        // Defaulting to plaintext would silently downgrade anyone with TLS set up.
        #expect(ServerStore.parseBaseURL("music.example.com")?.scheme == "https")
        #expect(ServerStore.parseBaseURL("192.168.1.10:4533")?.scheme == "https")
    }

    @Test("An explicit scheme is respected")
    func keepsExplicitScheme() {
        #expect(ServerStore.parseBaseURL("http://192.168.1.10:4533")?.scheme == "http")
        #expect(ServerStore.parseBaseURL("https://music.example.com")?.scheme == "https")
    }

    @Test("Trailing slashes and padding are stripped")
    func normalisesInput() {
        #expect(
            ServerStore.parseBaseURL("  https://music.example.com///  ")?.absoluteString
                == "https://music.example.com"
        )
    }

    @Test("Rubbish input is rejected rather than half-parsed")
    func rejectsInvalidInput() {
        #expect(ServerStore.parseBaseURL("") == nil)
        #expect(ServerStore.parseBaseURL("    ") == nil)
        #expect(ServerStore.parseBaseURL("https://") == nil)
    }
}

/// Secrets left behind for servers that no longer exist.
///
/// **Keychain items outlive the app.** Deleting QuietCast from a phone does not
/// remove them, so a reinstall begins with an empty server list and a keychain
/// still holding every password the previous install saved — including for
/// servers the user removed on purpose. `remove(id:)` deletes the one it is
/// told about and cannot know about the rest.
@Suite("Orphaned credentials")
@MainActor
struct OrphanedCredentialTests {

    private static let descriptorsKey = "quietcast.servers.descriptors"

    private func defaults(holding descriptors: [ServerDescriptor] = []) -> any KeyValueStore {
        let store = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        if !descriptors.isEmpty, let data = try? JSONEncoder().encode(descriptors) {
            store.set(data, forKey: Self.descriptorsKey)
        }
        return store
    }

    private func descriptor(id: UUID) -> ServerDescriptor {
        ServerDescriptor(
            id: id,
            kind: .navidrome,
            displayName: "Home",
            baseURL: URL(string: "https://music.example.com")!,
            username: "jake"
        )
    }

    @Test("A secret with no server behind it is discarded at launch")
    func discardsOrphans() throws {
        let gone = UUID()
        let credentials = InMemoryCredentialStore(seed: [gone: .password("hunter2")])
        #expect(try credentials.storedServerIDs() == [gone])

        // No descriptors saved, so nothing claims that id.
        _ = ServerStore(credentials: credentials, defaults: defaults())

        #expect(
            try credentials.storedServerIDs().isEmpty,
            "a password for a server that no longer exists must not survive a launch"
        )
    }

    /// The half that matters more: this must never take a live one.
    @Test("A secret for a server that still exists is kept")
    func keepsLiveCredentials() throws {
        let live = UUID()
        let credentials = InMemoryCredentialStore(seed: [live: .password("hunter2")])

        _ = ServerStore(
            credentials: credentials,
            defaults: defaults(holding: [descriptor(id: live)])
        )

        #expect(
            try credentials.storedServerIDs() == [live],
            "the sweep must not take a credential the descriptor list still claims"
        )
    }

    /// Both at once, which is the realistic shape after removing one of two.
    @Test("Only the orphan is taken")
    func takesOnlyTheOrphan() throws {
        let live = UUID()
        let gone = UUID()
        let credentials = InMemoryCredentialStore(
            seed: [live: .password("keep"), gone: .password("drop")]
        )

        _ = ServerStore(
            credentials: credentials,
            defaults: defaults(holding: [descriptor(id: live)])
        )

        #expect(try credentials.storedServerIDs() == [live])
    }

    @Test("Removing a server takes its secret with it")
    func removalDeletesTheSecret() throws {
        let id = UUID()
        let credentials = InMemoryCredentialStore(seed: [id: .password("hunter2")])
        let servers = ServerStore(
            credentials: credentials,
            defaults: defaults(holding: [descriptor(id: id)])
        )
        #expect(try credentials.storedServerIDs() == [id])

        servers.remove(id: id)

        #expect(try credentials.storedServerIDs().isEmpty)
    }
}

/// Cover art must trust the same certificates the connections do.
///
/// Three places fetch an image directly from a URL — the lock screen/CarPlay,
/// the Watch payload and the in-app cache — and none goes through
/// `ServerHTTPClient`. All three used `URLSession.shared`, which has no
/// delegate and so does default validation only, meaning **a user running a
/// self-signed home server they had pinned in this app saw no cover art
/// anywhere**. Not a security hole; a feature that quietly did not work for the
/// audience most likely to need it.
@Suite("Certificate pins for artwork")
@MainActor
struct PinnedHostsTests {

    private static let descriptorsKey = "quietcast.servers.descriptors"

    private func defaults(holding descriptors: [ServerDescriptor]) -> any KeyValueStore {
        let store = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        if let data = try? JSONEncoder().encode(descriptors) {
            store.set(data, forKey: Self.descriptorsKey)
        }
        return store
    }

    private func descriptor(host: String, pin: String?) -> ServerDescriptor {
        ServerDescriptor(
            kind: .navidrome,
            displayName: "Home",
            baseURL: URL(string: "https://\(host)")!,
            username: "jake",
            pinnedCertificateSHA256: pin
        )
    }

    @Test("A pinned server's fingerprint reaches the artwork session")
    func publishesPins() {
        let pins = PinnedHosts()
        let fingerprint = "AA:BB:CC:DD"

        _ = ServerStore(
            credentials: InMemoryCredentialStore(),
            defaults: defaults(holding: [descriptor(host: "music.example.com", pin: fingerprint)])
        )

        #expect(
            PinnedHosts.shared.fingerprint(for: PinScope(host: "music.example.com", port: 443)) == fingerprint,
            "artwork fetches would fall back to default validation and fail"
        )
        // The registry is a shared singleton; this local one exists only to
        // prove the type does not consult global state to answer.
        #expect(pins.fingerprint(for: PinScope(host: "music.example.com", port: 443)) == nil)
    }

    @Test("A server with no pin contributes nothing")
    func unpinnedServersAreNotRegistered() {
        _ = ServerStore(
            credentials: InMemoryCredentialStore(),
            defaults: defaults(holding: [descriptor(host: "unpinned.example.com", pin: nil)])
        )

        #expect(PinnedHosts.shared.fingerprint(for: PinScope(host: "unpinned.example.com", port: 443)) == nil)
    }

    /// A pin must never be honoured for a host it was not recorded for — the
    /// rule `ServerTrustEvaluator` already had, now that the lookup is by host.
    @Test("A pin does not leak onto another host")
    func pinsAreHostScoped() {
        _ = ServerStore(
            credentials: InMemoryCredentialStore(),
            defaults: defaults(holding: [descriptor(host: "mine.example.com", pin: "AA:BB")])
        )

        #expect(PinnedHosts.shared.fingerprint(for: PinScope(host: "someone-else.example.com", port: 443)) == nil)
    }
}

/// Holds `authenticate()` until the test lets it go, so the test can act
/// while a connection is in flight.
private final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var isOpen = false
    /// Whether something is held here now.
    var isHolding: Bool { lock.withLock { waiter != nil } }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }

    func open() {
        lock.lock()
        isOpen = true
        let waiting = waiter
        waiter = nil
        lock.unlock()
        waiting?.resume()
    }
}

private actor HeldServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private let latch: Latch

    init(descriptor: ServerDescriptor, latch: Latch) {
        self.descriptor = descriptor
        self.latch = latch
    }

    var capabilities: ServerCapabilities {
        get async { descriptor.kind == .navidrome ? .navidrome() : .audiobookshelf() }
    }
    var persistableCredential: ServerCredential { get async throws { .password("secret") } }
    func authenticate() async throws { await latch.wait() }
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

/// A server removed while it is still connecting (pre-submission hardening
/// CC1). `connect(at:)` held the array index across two `await`s, and wrote
/// through it when they returned: onto the next server's row, or past the end
/// of the array, and it put the removed server back among the live ones.
@Suite("Removing a server while it connects")
@MainActor
struct RemovalDuringConnectTests {

    @Test("The removed server stays removed, and the other server's row is left alone")
    func removalWhileConnecting() async throws {
        let credentials = InMemoryCredentialStore()
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        let music = ServerDescriptor(kind: .navidrome, displayName: "Music", baseURL: URL(string: "https://music.example.test")!, username: "jacob")
        let books = ServerDescriptor(kind: .audiobookshelf, displayName: "Books", baseURL: URL(string: "https://books.example.test")!, username: "jacob")
        let seeding = ServerStore(credentials: credentials, defaults: defaults)
        try await seeding.commit(.init(descriptor: music, libraries: [], server: StubServer(descriptor: music)))
        try await seeding.commit(.init(descriptor: books, libraries: [], server: StubServer(descriptor: books)))

        let latch = Latch()
        let store = ServerStore(credentials: credentials, defaults: defaults)
        store.serverFactory = { descriptor, _, _ in HeldServer(descriptor: descriptor, latch: latch) }
        #expect(store.connections.map(\.id) == [music.id, books.id])

        let connecting = Task { await store.reconnect(id: music.id) }
        while store.connections.first?.status != .connecting { await Task.yield() }

        store.remove(id: music.id)
        latch.open()
        await connecting.value

        #expect(store.connections.map(\.id) == [books.id])
        #expect(store.server(id: music.id) == nil, "a removed server came back")
        #expect(store.connections.first?.status == .idle, "the removed server's result landed on the books row")
    }

    @Test("Removing the only server while it connects does not crash")
    func removingTheOnlyServer() async throws {
        let credentials = InMemoryCredentialStore()
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        let music = ServerDescriptor(kind: .navidrome, displayName: "Music", baseURL: URL(string: "https://music.example.test")!, username: "jacob")
        try await ServerStore(credentials: credentials, defaults: defaults)
            .commit(.init(descriptor: music, libraries: [], server: StubServer(descriptor: music)))

        let latch = Latch()
        let store = ServerStore(credentials: credentials, defaults: defaults)
        store.serverFactory = { descriptor, _, _ in HeldServer(descriptor: descriptor, latch: latch) }

        let connecting = Task { await store.reconnect(id: music.id) }
        while store.connections.first?.status != .connecting { await Task.yield() }
        store.remove(id: music.id)
        latch.open()
        // Without the fix: `connections[0]` on an empty array, a trap.
        await connecting.value

        #expect(store.connections.isEmpty)
        #expect(store.server(id: music.id) == nil)
    }
}

/// Cancel on the setup screen cancels the sign-in (pre-submission hardening
/// AR5). It only closed the sheet, and a slow server answering afterwards was
/// added, with its credential in the Keychain.
@Suite("Cancelling a sign-in")
@MainActor
struct CancelledSignInTests {

    @Test("A sign-in cancelled while the server is slow to answer adds nothing")
    func cancelledSignInAddsNothing() async {
        let credentials = InMemoryCredentialStore()
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        let store = ServerStore(credentials: credentials, defaults: defaults)
        let latch = Latch()
        store.serverFactory = { descriptor, _, _ in HeldServer(descriptor: descriptor, latch: latch) }

        let signingIn = Task {
            (try? await store.testAndCommit(
                kind: .navidrome,
                baseURL: URL(string: "https://demo.example.test")!,
                username: "demo",
                credential: .password("demo")
            )) != nil
        }
        while !latch.isHolding { await Task.yield() }
        signingIn.cancel()
        latch.open()
        let succeeded = await signingIn.value

        #expect(!succeeded, "a cancelled sign-in reported success")
        #expect(store.connections.isEmpty, "the server was added after Cancel")
        #expect(ServerStore.savedDescriptors(in: defaults).isEmpty)
    }

    @Test("A sign-in nobody cancelled is kept")
    func uncancelledSignInIsKept() async throws {
        let store = ServerStore(credentials: InMemoryCredentialStore(), defaults: TestDefaults.named("quietcast.tests.\(UUID().uuidString)"))
        let latch = Latch()
        latch.open()
        store.serverFactory = { descriptor, _, _ in HeldServer(descriptor: descriptor, latch: latch) }
        _ = try await store.testAndCommit(
            kind: .navidrome,
            baseURL: URL(string: "https://demo.example.test")!,
            username: "demo",
            credential: .password("demo")
        )
        #expect(store.connections.count == 1)
    }
}

/// A server that could not be reached at launch (state-of-the-app §3.91).
/// `connectAll()` runs once, and nothing tried again: "connection error"
/// stayed until the listener tapped Retry or relaunched.
@Suite("A server that could not be reached is tried again")
@MainActor
struct UnreachableServerRetryTests {
    private func seeded() async throws -> (ServerStore, ServerDescriptor) {
        let credentials = InMemoryCredentialStore()
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        let music = ServerDescriptor(kind: .navidrome, displayName: "Music", baseURL: URL(string: "https://music.example.test")!, username: "jacob")
        try await ServerStore(credentials: credentials, defaults: defaults)
            .commit(.init(descriptor: music, libraries: [], server: StubServer(descriptor: music)))
        let store = ServerStore(credentials: credentials, defaults: defaults)
        store.retryDelay = (.milliseconds(20), .milliseconds(40))
        return (store, music)
    }

    private func waitFor(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<300 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test("It connects by itself once the network is back")
    func comesBackByItself() async throws {
        let (store, music) = try await seeded()
        var reachable = false
        store.serverFactory = { descriptor, _, _ in
            StubServer(descriptor: descriptor, authenticateError: reachable ? nil : .network(detail: "offline"))
        }

        await store.connectAll()
        #expect(store.connections.first?.status == .failed(.network(detail: "offline")))

        reachable = true
        #expect(await waitFor { store.connections.first?.status.isConnected == true },
                "nothing tried the server again")
        #expect(store.server(id: music.id) != nil)
    }

    @Test("A refused sign-in is not retried: only the listener can fix it")
    func refusalIsNotRetried() async throws {
        let (store, _) = try await seeded()
        var attempts = 0
        store.serverFactory = { descriptor, _, _ in
            attempts += 1
            return StubServer(descriptor: descriptor, authenticateError: .credentialsRejected)
        }

        await store.connectAll()
        try await Task.sleep(for: .milliseconds(200))
        #expect(attempts == 1)
        #expect(store.connections.first?.status == .failed(.credentialsRejected))
    }
}
