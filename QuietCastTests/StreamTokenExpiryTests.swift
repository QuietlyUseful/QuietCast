import Foundation
import Testing
@testable import QuietCastCore

/// A stream URL that outlives the credential in it (pre-submission hardening
/// S3).
///
/// Audiobookshelf 2.26 and later can issue an access token that lasts an hour
/// and is refused in a URL's `token=` once it has expired (`jwtAuthCheck`, in
/// its source). QuietCast prefers the legacy token, which never expires and
/// which every release to 2.37.1 still issues, so this is for the server that
/// stops: a long book would otherwise stop part way through, and a queued
/// download start with a token already spent.
@Suite("Stream URLs and tokens that expire", .serialized)
struct StreamTokenExpiryTests {

    private final class SilentSession: AudioSessionControlling, @unchecked Sendable {
        func activate(forSpokenWord: Bool) throws {}
        func deactivate() throws {}
    }

    private final class SilentNowPlaying: NowPlayingPresenting, @unchecked Sendable {
        @MainActor func update(item: PlaybackItem, itemTime: TimeInterval, duration: TimeInterval, rate: Double) {}
        @MainActor func clear() {}
    }

    /// A JWT whose only claim that matters here is `exp`.
    static func jwt(expiringIn seconds: TimeInterval, id: String) -> String {
        func encode(_ object: [String: Any]) -> String {
            let data = try! JSONSerialization.data(withJSONObject: object)
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = encode(["alg": "HS256", "typ": "JWT"])
        let payload = encode(["userId": "u1", "type": "access", "jti": id, "exp": Int(Date().timeIntervalSince1970 + seconds)])
        return "\(header).\(payload).signature"
    }

    /// Hands out a fresh hour-long token at `/auth/refresh` and opens a play
    /// session for any bearer, recording which token each request carried.
    final class RenewingProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var renewed = ""
        nonisolated(unsafe) private static var log: [String] = []
        private static let lock = NSLock()

        static func reset() {
            lock.withLock {
                log = []
                renewed = StreamTokenExpiryTests.jwt(expiringIn: 3600, id: "fresh")
            }
        }
        static var requests: [String] { lock.withLock { log } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let path = request.url?.path() ?? ""
            let fresh = Self.lock.withLock { () -> String in
                Self.log.append("\(request.httpMethod ?? "GET") \(path)")
                return Self.renewed
            }
            let body: String = if path == "/auth/refresh" {
                #"{"user":{"accessToken":"\#(fresh)","refreshToken":"r2"}}"#
            } else if path.hasSuffix("/play") {
                #"{"id":"s1","duration":600,"audioTracks":[{"index":0,"startOffset":0,"duration":600,"contentUrl":"/api/items/book-1/file/7"}],"chapters":[]}"#
            } else {
                "{}"
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func adapter(access: String) -> AudiobookshelfServer {
        RenewingProtocol.reset()
        return AudiobookshelfServer(
            descriptor: ServerDescriptor(
                kind: .audiobookshelf,
                displayName: "Books",
                baseURL: URL(string: "https://books.example.invalid")!,
                username: "jacob"
            ),
            credential: .audiobookshelfTokens(access: access, refresh: "r1"),
            protocolClasses: [RenewingProtocol.self]
        )
    }

    private func token(in item: PlaybackItem) -> String? {
        item.timeline.part(at: 0).flatMap {
            URLComponents(url: $0.source.url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "token" }?.value
        }
    }

    @Test("A token's expiry is read from the token, and the legacy token has none")
    func readsExpiry() throws {
        let token = Self.jwt(expiringIn: 120, id: "a")
        let expiry = try #require(AudiobookshelfServer.expiry(ofToken: token))
        #expect(abs(expiry.timeIntervalSinceNow - 120) < 5)
        #expect(AudiobookshelfServer.expiry(ofToken: "legacy-token-without-dots") == nil)
        #expect(AudiobookshelfServer.expiry(ofToken: "a.!!!.c") == nil)
    }

    @Test("A token with minutes left is renewed before it is written into stream URLs")
    func renewsBeforeSigningStreams() async throws {
        let dying = Self.jwt(expiringIn: 120, id: "dying")
        let books = adapter(access: dying)
        let book = MediaID(serverID: books.descriptor.id, kind: .audiobook, remoteID: "book-1")

        let item = try await books.playbackItem(for: book)

        #expect(token(in: item) == RenewingProtocol.renewed, "a stream signed with two minutes left stops two minutes in")
        #expect(RenewingProtocol.requests.first == "POST /auth/refresh")
    }

    @Test("A token with hours left, or one that never expires, is not renewed")
    func leavesLongTokensAlone() async throws {
        for access in [Self.jwt(expiringIn: 3 * 3600, id: "long"), "legacy-token"] {
            let books = adapter(access: access)
            let book = MediaID(serverID: books.descriptor.id, kind: .audiobook, remoteID: "book-1")
            let item = try await books.playbackItem(for: book)
            #expect(token(in: item) == access)
            #expect(!RenewingProtocol.requests.contains("POST /auth/refresh"))
        }
    }

    @Test("A playing item's streams are signed afresh only when its server's tokens expire")
    func refreshesOnlyExpiringStreams() async throws {
        let legacy = adapter(access: "legacy-token")
        let legacyBook = MediaID(serverID: legacy.descriptor.id, kind: .audiobook, remoteID: "book-1")
        let playing = try await legacy.playbackItem(for: legacyBook)
        #expect(try await legacy.refreshedTimeline(for: playing) == nil, "nothing to renew, and nothing must change")

        let expiring = adapter(access: Self.jwt(expiringIn: 3 * 3600, id: "long"))
        let book = MediaID(serverID: expiring.descriptor.id, kind: .audiobook, remoteID: "book-1")
        let item = try await expiring.playbackItem(for: book)
        let refreshed = try #require(try await expiring.refreshedTimeline(for: item))
        #expect(refreshed.parts.count == item.timeline.parts.count)
        #expect(RenewingProtocol.requests.filter { $0.hasSuffix("/play") }.count == 2, "a new session, so new URLs")
    }

    // MARK: - The player

    @Test("A stream that fails is signed afresh once, and carries on where it stopped")
    @MainActor
    func playerRenewsAFailedStreamOnce() async throws {
        let controller = PlaybackController(session: SilentSession(), nowPlaying: SilentNowPlaying())
        let made = try TestAudio.makeFiles(count: 1, seconds: 30)
        // Nothing listens on port 9, so this stream fails at once.
        let item = PlaybackItem(
            id: MediaID(serverID: UUID(), kind: .audiobook, remoteID: "bk"),
            title: "The Long Corridor",
            duration: 30,
            timeline: .single(duration: 30, source: .remote(URL(string: "http://127.0.0.1:9/file/7.wav?token=spent")!))
        )
        var asked = 0
        controller.refreshStreams = { _ in
            asked += 1
            return .single(duration: 30, source: .local(made.urls[0]))
        }

        await controller.play(item)
        let carriedOn = await waitFor(within: .seconds(5)) {
            controller.item?.timeline.part(at: 0)?.source.isLocal == true && controller.status == .playing
        }

        #expect(carriedOn)
        #expect(asked == 1)
        controller.stop()
    }

    @Test("A stream that still fails after being signed afresh is not renewed again")
    @MainActor
    func playerDoesNotRenewTwice() async throws {
        let controller = PlaybackController(session: SilentSession(), nowPlaying: SilentNowPlaying())
        let item = PlaybackItem(
            id: MediaID(serverID: UUID(), kind: .audiobook, remoteID: "bk"),
            title: "The Long Corridor",
            duration: 30,
            timeline: .single(duration: 30, source: .remote(URL(string: "http://127.0.0.1:9/file/7.wav?token=a")!))
        )
        var asked = 0
        controller.refreshStreams = { _ in
            asked += 1
            return .single(duration: 30, source: .remote(URL(string: "http://127.0.0.1:9/file/7.wav?token=b")!))
        }

        await controller.play(item)
        let gaveUp = await waitFor(within: .seconds(5)) {
            if case .failed = controller.status { return true }
            return false
        }

        #expect(gaveUp, "a second failure is a failure, reported as one")
        #expect(asked == 1)
        controller.stop()
    }

    @MainActor
    private func waitFor(within limit: Duration, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }
}
