import Foundation
import Testing
@testable import QuietCastCore

/// What an address may be, and where a path built from server data may go
/// (pre-submission hardening TR2, TR3).
@Suite("Addresses and paths")
struct AddressAndPathTests {

    @Test("An address is a scheme, host, port and path, and nothing else")
    @MainActor
    func addressesHaveNoExtras() {
        for typed in ["ftp://music.example.test/x", "file://localhost/etc", "javascript://h/%0aalert(1)",
                      "https://music.example.test?api_key=SECRET", "https://music.example.test#x",
                      "https://music.example.test/abs/../rest"] {
            #expect(ServerStore.parseBaseURL(typed) == nil, "\(typed)")
        }
        for typed in ["music.example.test", "https://music.example.test:4533", "http://192.168.1.10:13378/abs/"] {
            #expect(ServerStore.parseBaseURL(typed) != nil, "\(typed)")
        }
    }

    @Test("An address with a space in it is refused for that, before anything is sent")
    @MainActor
    func spaceInAddress() async {
        // Android's keyboard suggestion typed "music " (2026-10-21); the
        // listener read "not a valid address" and was sure it was.
        let store = ServerStore(credentials: InMemoryCredentialStore(),
                                defaults: TestDefaults.named("qc.address.\(UUID().uuidString)"))
        var sent = false
        store.serverFactory = { descriptor, _, _ in sent = true; return RenewingStubServer(descriptor: descriptor) }
        for typed in ["https://music example.test", "music example.test", "music.example.test /rest", "music\t.example.test"] {
            var form = ServerSetupForm(kind: .navidrome)
            form.address = typed
            form.username = "jacob"
            form.secret = "hunter2"
            #expect(await form.connect(to: store) == .failed(ServerSetupForm.spaceInAddress), "\(typed)")
        }
        #expect(!sent)
        // Android's field keeps no space at all: the word a keyboard
        // suggested, then the "." typed after it.
        #expect(ServerSetupForm.addressAsTyped("https://music ") + "." == "https://music.")
        #expect(ServerSetupForm.addressAsTyped(" music.example.test:4533/rest\n") == "music.example.test:4533/rest")
        // Around it is only what was pasted, and is trimmed as it always was.
        #expect(!ServerSetupForm.hasSpaceInside("  https://music.example.test \n"))
    }

    @Test("A path that climbs is not inside the server it starts under")
    func dotSegmentsAreNotInside() {
        let base = URL(string: "https://home.example/abs")!
        for climbing in ["https://home.example/abs/../navidrome/rest/x",
                         "https://home.example/abs/%2e%2e/navidrome/rest/x",
                         "https://home.example/abs/..%2fnavidrome/rest/x",
                         "https://home.example/abs/./api/me"] {
            #expect(!ServerOrigin.contains(URL(string: climbing)!, base: base), "\(climbing)")
        }
        #expect(ServerOrigin.contains(URL(string: "https://home.example/abs/api/items/1/cover")!, base: base))
    }

    @Test("A request path built from what the server sent may not climb")
    func requestPathsDoNotClimb() throws {
        let client = ServerHTTPClient(descriptor: ServerDescriptor(
            kind: .audiobookshelf, displayName: "Books",
            baseURL: URL(string: "https://home.example/abs")!, username: "jacob"
        ))
        #expect(throws: ServerError.self) { _ = try client.url(path: "/../../rest/ping.view") }
        #expect(throws: ServerError.self) { _ = try client.url(path: "api/items/../../navidrome/rest/ping/cover") }
        let fine = try client.url(path: "/api/items/li_1/file/7", query: [URLQueryItem(name: "token", value: "x")])
        #expect(fine.path() == "/abs/api/items/li_1/file/7")
    }

    @Test("An Audiobookshelf play session whose file climbs out gives no playable part")
    func climbingContentURLIsRefused() async throws {
        StreamTokenExpiryTests.RenewingProtocol.reset()
        let books = AudiobookshelfServer(
            descriptor: ServerDescriptor(kind: .audiobookshelf, displayName: "Books", baseURL: URL(string: "https://home.example/abs")!, username: "jacob"),
            credential: .bearerToken("legacy"),
            protocolClasses: [ClimbingSessionProtocol.self]
        )
        let book = MediaID(serverID: books.descriptor.id, kind: .audiobook, remoteID: "book-1")
        await #expect(throws: ServerError.self) { _ = try await books.playbackItem(for: book) }
    }

    /// Opens a play session whose only track points outside the server's path.
    final class ClimbingSessionProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let body = #"{"id":"s1","duration":60,"audioTracks":[{"index":0,"startOffset":0,"duration":60,"contentUrl":"/../../navidrome/rest/ping.view"}],"chapters":[]}"#
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
}

/// A `+` in a credential or a search reaches the server as a `+`
/// (pre-submission hardening CR4).
@Suite("Plus signs in queries")
struct QueryEncodingTests {

    private func navidrome(username: String, credential: ServerCredential) -> NavidromeServer {
        NavidromeServer(
            descriptor: ServerDescriptor(kind: .navidrome, displayName: "Music", baseURL: URL(string: "https://music.example.test")!, username: username),
            credential: credential
        )
    }

    @Test("A username with a + in it is sent with the +, not a space")
    func plusInUsername() async throws {
        let item = try await navidrome(username: "me+music@example.com", credential: .password("pw"))
            .playbackItem(for: MediaEntry(id: MediaID(serverID: UUID(), kind: .music, remoteID: "1"), role: .track, title: "T"))
        let query = try #require(item.timeline.part(at: 0)?.source.url.query(percentEncoded: true))
        #expect(query.contains("u=me%2Bmusic"), "\(query)")
        #expect(!query.contains("+"))
    }

    @Test("An API key with a + in it signs a cover with the +")
    func plusInAPIKey() async throws {
        let server = navidrome(username: "jacob", credential: .apiKey("ab+cd/ef="))
        let request = try #require(await server.signedRequest(for: URL(string: "https://music.example.test/rest/getCoverArt.view?id=1&size=600")!))
        let query = try #require(request.url?.query(percentEncoded: true))
        #expect(query.contains("apiKey=ab%2Bcd"), "\(query)")
    }

    @Test("A search term with a + in it is searched for as typed")
    func plusInQuery() throws {
        let client = ServerHTTPClient(descriptor: ServerDescriptor(kind: .navidrome, displayName: "Music", baseURL: URL(string: "https://music.example.test")!, username: "jacob"))
        let url = try client.url(path: "rest/search3.view", query: [URLQueryItem(name: "query", value: "rock+roll")])
        #expect(url.query(percentEncoded: true) == "query=rock%2Broll")
    }
}
