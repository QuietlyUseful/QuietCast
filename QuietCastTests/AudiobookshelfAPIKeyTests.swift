import Foundation
import Testing
@testable import QuietCastCore

/// A server whose key belongs to someone, as Audiobookshelf's do.
private actor KeyedServer: MediaServer {
    nonisolated let descriptor: ServerDescriptor
    private let owner: String?
    init(descriptor: ServerDescriptor, owner: String?) {
        self.descriptor = descriptor
        self.owner = owner
    }

    var capabilities: ServerCapabilities { get async { .audiobookshelf() } }
    var signedInUsername: String? { owner }
    var persistableCredential: ServerCredential { get async throws { .bearerToken("key-1") } }
    func authenticate() async throws {}
    func libraries() async throws -> [RemoteLibrary] { [] }
    func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
    func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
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

/// 1.4, F13 (§3.114): signing in to Audiobookshelf with a key an admin made.
@Suite("Audiobookshelf API key", .serialized)
struct AudiobookshelfAPIKeyTests {

    /// Answers as Audiobookshelf 2.37 does: the key is a bearer token, read
    /// from the header, looked up on every use.
    final class KeyProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) private static var log: [String] = []
        private static let lock = NSLock()

        static func reset() { lock.withLock { log = [] } }
        static var requests: [String] { lock.withLock { log } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let path = request.url?.path() ?? ""
            let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
            Self.lock.withLock { Self.log.append("\(request.httpMethod ?? "GET") \(path) \(auth)") }

            let (status, body): (Int, String)
            if auth != "Bearer key-1" {
                (status, body) = (401, "Unauthorized")
            } else if path == "/api/me" {
                (status, body) = (200, #"{"id":"u1","username":"helen","type":"user","permissions":{"delete":false}}"#)
            } else if path == "/api/libraries" {
                (status, body) = (200, #"{"libraries":[{"id":"lib-1","name":"Audiobooks","mediaType":"book"}]}"#)
            } else if path.hasSuffix("/play") {
                (status, body) = (200, #"""
                {"id":"s1","duration":600,"audioTracks":[{"index":0,"startOffset":0,"duration":600,"contentUrl":"/file/0.m4b"}],"chapters":[]}
                """#)
            } else {
                (status, body) = (200, "{}")
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private let address = URL(string: "https://books.example.invalid")!

    private func server(key: String) -> AudiobookshelfServer {
        KeyProtocol.reset()
        return AudiobookshelfServer(
            descriptor: ServerDescriptor(kind: .audiobookshelf, displayName: "Books", baseURL: address, username: ""),
            credential: .apiKey(key),
            protocolClasses: [KeyProtocol.self]
        )
    }

    @Test("A key signs in, and is kept as the token it is")
    func aKeySignsIn() async throws {
        let server = server(key: "key-1")
        try await server.authenticate()

        #expect(try await server.persistableCredential == .bearerToken("key-1"))
        #expect(await server.signedInUsername == "helen")
        #expect(KeyProtocol.requests == ["GET /api/me Bearer key-1"], "asked for more than who the key belongs to: \(KeyProtocol.requests)")
    }

    @Test("What it plays carries the key")
    func streamsCarryTheKey() async throws {
        let server = server(key: "key-1")
        try await server.authenticate()
        let item = try await server.playbackItem(for: MediaID(serverID: server.descriptor.id, kind: .audiobook, remoteID: "book-1"))

        let url = try #require(item.timeline.part(at: 0)?.source.url)
        #expect(url.query()?.contains("token=key-1") == true)
    }

    @Test("A key the server refuses is refused, with no password sign-in and no renewal tried")
    func aRefusedKeyIsRefused() async throws {
        let server = server(key: "switched-off")
        await #expect(throws: ServerError.self) { try await server.authenticate() }

        let asked = KeyProtocol.requests
        #expect(asked.count == 1, "\(asked)")
        #expect(!asked.contains { $0.contains("/login") || $0.contains("/auth/refresh") })
        await #expect(throws: ServerError.self) { _ = try await server.persistableCredential }
    }

    /// The username is half of what a library's identity is matched on, and a
    /// key is typed without one (§3.53).
    @Test("A key signs in under the name the server gives, so the library keeps its id")
    @MainActor
    func aKeyKeepsTheLibrarysIdentity() async throws {
        let store = ServerStore(
            credentials: InMemoryCredentialStore(),
            defaults: TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        )
        store.serverFactory = { descriptor, _, _ in KeyedServer(descriptor: descriptor, owner: "helen") }

        let withPassword = try await store.test(kind: .audiobookshelf, baseURL: address, username: "helen", password: "secret")
        try await store.commit(withPassword)

        let withKey = try await store.test(kind: .audiobookshelf, baseURL: address, username: "", credential: .apiKey("key-1"))
        #expect(withKey.descriptor.username == "helen")
        #expect(withKey.descriptor.id == withPassword.descriptor.id)
        try await store.commit(withKey)
        #expect(store.connections.count == 1)
    }

    @Test("A server that does not say whose key it is still signs in")
    @MainActor
    func aServerThatDoesNotSay() async throws {
        let store = ServerStore(
            credentials: InMemoryCredentialStore(),
            defaults: TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        )
        store.serverFactory = { descriptor, _, _ in KeyedServer(descriptor: descriptor, owner: nil) }

        let pending = try await store.test(kind: .audiobookshelf, baseURL: address, username: "", credential: .apiKey("key-1"))
        #expect(pending.descriptor.username == "")
    }

    /// A token as Audiobookshelf makes one: three parts, the middle one JSON.
    private func token(_ payload: String) -> String {
        let middle = Data(payload.utf8).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        return "eyJhbGciOiJIUzI1NiJ9.\(middle).c2ln"
    }

    @Test("A saved server knows it was signed in to with a key, so its page and a refusal speak of one")
    @MainActor
    func aSavedServerRemembersItsKey() throws {
        // What the developer's server made on 2026-12-27: keyId, name, type, iat.
        let key = token(#"{"keyId":"k1","name":"QuietCast test","type":"api","iat":1798390000}"#)
        let fromAPassword = token(#"{"userId":"u1","username":"helen","iat":1798390000}"#)

        #expect(ServerCredential.bearerToken(key).isAPIKey)
        #expect(!ServerCredential.bearerToken(fromAPassword).isAPIKey, "a token made from a password")
        #expect(!ServerCredential.bearerToken("not-a-token").isAPIKey)
        #expect(ServerCredential.apiKey("navidrome-key").isAPIKey)
        #expect(!ServerCredential.password("secret").isAPIKey)
        #expect(!ServerCredential.audiobookshelfTokens(access: fromAPassword, refresh: "r").isAPIKey)

        let credentials = InMemoryCredentialStore()
        let saved = ServerDescriptor(kind: .audiobookshelf, displayName: "Books", baseURL: address, username: "helen")
        let store = ServerStore(
            credentials: credentials,
            defaults: TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        )
        // After the store is made: at launch it clears what no saved server owns.
        try credentials.save(.bearerToken(key), for: saved.id)
        #expect(store.signsInByAPIKey(saved.id))
        #expect(!store.signsInByAPIKey(UUID()), "a server with nothing kept")

        let page = ServerSetupForm(kind: .audiobookshelf, existing: saved, signedInByKey: store.signsInByAPIKey(saved.id))
        #expect(page.usesAPIKey)
        #expect(!page.needsUsername)
        #expect(!ServerSetupForm(kind: .audiobookshelf, existing: saved).usesAPIKey)
        #expect(!ServerSetupForm(kind: .audiobookshelf, signedInByKey: true).usesAPIKey, "a new server starts on a password")

        #expect(ServerErrorText.message(for: .credentialsRejected, signedInByKey: true) == ServerErrorText.rejectedKey)
        #expect(ServerErrorText.message(for: .credentialsRejected, signedInByKey: false)
            == ServerErrorText.message(for: .credentialsRejected))
        #expect(ServerErrorText.message(for: .network(detail: "timed out"), signedInByKey: true)
            == ServerErrorText.message(for: .network(detail: "timed out")))
    }

    @Test("The form asks for no username with an Audiobookshelf key, and for one with Navidrome's")
    func theFormAsksForWhatIsNeeded() {
        var books = ServerSetupForm(kind: .audiobookshelf)
        #expect(books.offersAuthChoice)
        #expect(books.needsUsername)
        books.address = "books.example.test"
        books.secret = "x"
        #expect(!books.canSubmit, "a password with no username")

        books.setUsesAPIKey(true)
        #expect(books.secret.isEmpty, "the password was kept as a key")
        #expect(!books.needsUsername)
        books.secret = "key-1"
        #expect(books.canSubmit)
        #expect(books.credential == .apiKey("key-1"))

        var music = ServerSetupForm(kind: .navidrome)
        music.address = "music.example.test"
        music.setUsesAPIKey(true)
        music.secret = "key-1"
        #expect(music.needsUsername)
        #expect(!music.canSubmit)
    }
}
