import Foundation
import Testing
@testable import QuietCastCore

/// Searching for a playlist by name.
///
/// **The bug this pins.** `search3.view` has no playlist result type — not a
/// count the app forgot to request, a gap in the Subsonic protocol — so no
/// playlist could be found by searching for it, on any server, for any query.
/// A listener whose Navidrome had genuinely lost a playlist searched for it,
/// got nothing, and had no way to tell that from the app being broken. The
/// device log that reported it:
///
/// ```
/// GET /rest/search3.view → 200, 150 bytes
/// Search 'Musicals': 0 result(s) across 0 kind(s)
/// ```
///
/// These run against a stubbed `URLProtocol` rather than the model layer,
/// because the fault was never in decoding: `SubsonicPlaylistsResponse` parsed
/// the playlists perfectly well, and `search` simply never asked for them. A
/// test below the HTTP layer would have passed against the broken code.
@Suite("Navidrome playlist search", .serialized)
struct NavidromePlaylistSearchTests {

    // MARK: - Stub

    /// Answers the two endpoints a search touches, and counts what was asked
    /// for. Canned bodies keyed by path; anything else is a 404, so a request
    /// this suite did not anticipate fails loudly rather than hanging.
    final class StubProtocol: URLProtocol, @unchecked Sendable {
        /// `URLProtocol` is instantiated by Foundation, so the fixtures have to
        /// reach it statically. Guarded because the session's delegate queue is
        /// not the test's thread.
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

    // MARK: - Fixtures

    /// Named as the real library names them: the `.m3u` imports report
    /// `readonly: false` with a real `songCount`, the `.nsp` smart playlists
    /// report `readonly: true`.
    private static let playlistsJSON = """
    {"subsonic-response":{"status":"ok","version":"1.16.1","playlists":{"playlist":[
      {"id":"pl-1","name":"Musicals","songCount":63,"duration":14000,"readonly":false,"coverArt":"pl-1"},
      {"id":"pl-2","name":"Café Sessions","songCount":20,"duration":4000,"readonly":false},
      {"id":"pl-3","name":"Sunday Morning","songCount":119,"duration":26000,"readonly":true},
      {"id":"pl-4","name":"Workout Fuel","songCount":0,"duration":0,"readonly":true,
       "comment":"Anything over 140bpm"}
    ]}}}
    """

    /// What Navidrome actually returned for 'Musicals' on the reported device:
    /// a valid, empty result set.
    private static let emptySearchJSON = """
    {"subsonic-response":{"status":"ok","version":"1.16.1","searchResult3":{}}}
    """

    private static let songSearchJSON = """
    {"subsonic-response":{"status":"ok","version":"1.16.1","searchResult3":{
      "song":[{"id":"tr-1","title":"Musicals Medley","album":"Stage","artist":"Cast","duration":210}]
    }}}
    """

    private func server(
        search: String = NavidromePlaylistSearchTests.emptySearchJSON,
        playlists: String = NavidromePlaylistSearchTests.playlistsJSON
    ) -> (NavidromeServer, ServerDescriptor) {
        StubProtocol.install([
            "/rest/search3.view": search,
            "/rest/getPlaylists.view": playlists
        ])
        let descriptor = ServerDescriptor(
            kind: .navidrome,
            displayName: "Music",
            baseURL: URL(string: "https://music.example.test")!,
            username: "jacob"
        )
        return (
            NavidromeServer(
                descriptor: descriptor,
                credential: .password("secret"),
                protocolClasses: [StubProtocol.self]
            ),
            descriptor
        )
    }

    // MARK: - Tests

    @Test("A playlist is found by name even though search3 returns nothing")
    func findsPlaylistByName() async throws {
        let (server, _) = server()

        let results = try await server.search("Musicals", scope: .all)

        #expect(results.entries.map(\.title) == ["Musicals"])
        #expect(results.entries.first?.role == .playlist)
        // The subtitle a real row draws, so a match is not a bare name.
        #expect(results.entries.first?.subtitle == "63 tracks")
    }

    @Test("Matching ignores case and diacritics, the way Finder does")
    func matchesLoosely() async throws {
        let (server, _) = server()

        #expect(try await server.search("musicals", scope: .all).entries.count == 1)
        #expect(try await server.search("cafe", scope: .all).entries.map(\.title) == ["Café Sessions"])
        #expect(try await server.search("SUNDAY", scope: .all).entries.map(\.title) == ["Sunday Morning"])
    }

    @Test("A partial word matches, since nobody types the whole name")
    func matchesPartially() async throws {
        let (server, _) = server()

        #expect(try await server.search("morning", scope: .all).entries.map(\.title) == ["Sunday Morning"])
    }

    @Test("Playlists come before songs, not buried under them")
    func rankedFirst() async throws {
        let (server, _) = server(search: Self.songSearchJSON)

        let results = try await server.search("Musicals", scope: .all)

        #expect(results.entries.map(\.title) == ["Musicals", "Musicals Medley"])
    }

    @Test("A playlist that matches nothing is not returned")
    func matchesNothing() async throws {
        let (server, _) = server()

        #expect(try await server.search("zzzz", scope: .all).entries.isEmpty)
    }

    @Test("An unevaluated smart playlist falls back to its description, never '0 tracks'")
    func doesNotClaimZeroTracks() async throws {
        let (server, _) = server()

        let entry = try #require(try await server.search("Workout", scope: .all).entries.first)
        // `songCount: 0` on a `readonly` playlist means "the rules have not been
        // run", which is why `browsePlaylists` refuses to print it as a count.
        // Search must not reintroduce the lie it avoids.
        #expect(entry.subtitle == "Anything over 140bpm")
        #expect(entry.childCount == nil)
    }

    @Test("Searching for a playlist costs no extra request per unevaluated one")
    func doesNotEvaluateCounts() async throws {
        let (server, _) = server()

        _ = try await server.search("Workout", scope: .all)

        // `browsePlaylists` spends one `getPlaylist.view` per unevaluated smart
        // playlist to earn a trustworthy count. Doing that here would fire them
        // while someone is still typing — on the reported library, eighteen per
        // keystroke.
        #expect(StubProtocol.requests(for: "/rest/getPlaylist.view") == 0)
    }

    @Test("Typing on does not refetch the whole playlist list each time")
    func cachesTheList() async throws {
        let (server, _) = server()

        for query in ["mu", "mus", "musi", "musicals"] {
            _ = try await server.search(query, scope: .all)
        }

        #expect(StubProtocol.requests(for: "/rest/getPlaylists.view") == 1)
        #expect(StubProtocol.requests(for: "/rest/search3.view") == 4)
    }

    @Test("A search scoped to books or podcasts still asks Navidrome nothing")
    func ignoresOtherKinds() async throws {
        let (server, _) = server()

        #expect(try await server.search("Musicals", scope: .kind(.audiobook)).entries.isEmpty)
        #expect(StubProtocol.requests(for: "/rest/getPlaylists.view") == 0)
    }

    @Test("A failed playlist fetch leaves the song results intact")
    func survivesPlaylistFailure() async throws {
        StubProtocol.install(["/rest/search3.view": Self.songSearchJSON])
        let descriptor = ServerDescriptor(
            kind: .navidrome,
            displayName: "Music",
            baseURL: URL(string: "https://music.example.test")!,
            username: "jacob"
        )
        let server = NavidromeServer(
            descriptor: descriptor,
            credential: .password("secret"),
            protocolClasses: [StubProtocol.self]
        )

        // `getPlaylists.view` 404s here. A search that found a song must still
        // return it rather than throwing the whole result away.
        let results = try await server.search("Musicals", scope: .all)

        #expect(results.entries.map(\.title) == ["Musicals Medley"])
    }
}
