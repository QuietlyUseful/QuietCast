import Foundation
import Testing
@testable import QuietCastCore

/// Renewing an Audiobookshelf access token while several requests want it
/// (pre-submission hardening S4, S5).
///
/// Audiobookshelf rotates the refresh token at every renewal; up to 2.31 it
/// refused the previous one outright, and since then it allows a grace period
/// an administrator can shorten (`REFRESH_TOKEN_GRACE_PERIOD`). The server
/// here rotates strictly, as 2.26 did, over real TLS, and holds its answers
/// back so that requests genuinely overlap, which is what Home does when it
/// asks for every shelf at once.
@Suite("Audiobookshelf renewal under load", .serialized)
struct AudiobookshelfRefreshRaceTests {

    /// What the fake server has seen, and the tokens it currently honours.
    final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var refresh = "r1"
        private var issued = 1
        private var accepted: Set<String> = []
        private(set) var refreshes = 0
        private(set) var refreshAuthorisations: [String] = []
        private(set) var apiCookies: [String] = []

        func renew(with presented: String?) -> (access: String, refresh: String)? {
            lock.withLock {
                refreshes += 1
                guard presented == refresh else { return nil }
                issued += 1
                refresh = "r\(issued)"
                let access = "a\(issued)"
                accepted.insert(access)
                return (access, refresh)
            }
        }

        func accepts(_ authorisation: String?) -> Bool {
            lock.withLock {
                guard let authorisation, authorisation.hasPrefix("Bearer ") else { return false }
                return accepted.contains(String(authorisation.dropFirst("Bearer ".count)))
            }
        }

        func noteRefresh(authorisation: String?) {
            lock.withLock { refreshAuthorisations.append(authorisation ?? "") }
        }

        func noteAPI(cookie: String?) {
            lock.withLock { apiCookies.append(cookie ?? "") }
        }

        var counts: (refreshes: Int, authorisations: [String], cookies: [String]) {
            lock.withLock { (refreshes, refreshAuthorisations, apiCookies) }
        }
    }

    /// The fake: `/auth/refresh` rotates, `/api/libraries` answers a current
    /// token, and `/api/me` is slow to refuse, standing in for a request that
    /// was already on its way when the token was renewed.
    private func makeServer(_ state: State) throws -> LocalTLSServer {
        try LocalTLSServer(identity: .first) { request in
            switch request.path {
            case "/auth/refresh":
                state.noteRefresh(authorisation: request.header("Authorization"))
                guard let renewed = state.renew(with: request.header("x-refresh-token")) else {
                    return .json(#"{"error":"Invalid refresh token"}"#, status: 401, delay: .milliseconds(150))
                }
                var response = LocalTLSServer.Response.json(
                    #"{"user":{"accessToken":"\#(renewed.access)","refreshToken":"\#(renewed.refresh)"}}"#,
                    delay: .milliseconds(150)
                )
                response.headers["Set-Cookie"] = "refresh_token=\(renewed.refresh); Path=/; HttpOnly; Secure"
                return response
            case "/api/libraries":
                state.noteAPI(cookie: request.header("Cookie"))
                guard state.accepts(request.header("Authorization")) else {
                    return .json("Unauthorized", status: 401, delay: .milliseconds(40))
                }
                return .json(#"{"libraries":[{"id":"lib-1","name":"Audiobooks","mediaType":"book"}]}"#)
            case "/api/me":
                guard state.accepts(request.header("Authorization")) else {
                    return .json("Unauthorized", status: 401, delay: .milliseconds(600))
                }
                return .json("{}")
            default:
                return .json("{}", status: 404)
            }
        }
    }

    /// The last credential the adapter asked to have saved.
    final class Saved: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ServerCredential?
        func set(_ credential: ServerCredential) { lock.withLock { value = credential } }
        var credential: ServerCredential? { lock.withLock { value } }
    }

    private func adapter(port: UInt16, saved: Saved) throws -> AudiobookshelfServer {
        AudiobookshelfServer(
            descriptor: ServerDescriptor(
                kind: .audiobookshelf,
                displayName: "Books",
                baseURL: URL(string: "https://127.0.0.1:\(port)")!,
                username: "jacob",
                pinnedCertificateSHA256: try LocalTLSServer.Identity.first.fingerprint()
            ),
            credential: .audiobookshelfTokens(access: "expired", refresh: "r1"),
            credentialUpdated: { saved.set($0) }
        )
    }

    @Test("Eight requests refused together renew once, and every one of them succeeds")
    func burstRenewsOnce() async throws {
        let state = State()
        let server = try makeServer(state)
        let port = try await server.start()
        defer { server.stop() }
        let saved = Saved()
        let books = try adapter(port: port, saved: saved)

        let succeeded = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask { (try? await books.libraries()) != nil }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }

        #expect(succeeded == 8, "every refusal after the first renewal said 'sign-in expired'")
        #expect(state.counts.refreshes == 1)
        #expect(saved.credential == .audiobookshelfTokens(access: "a2", refresh: "r2"))
    }

    @Test("A request refused for a token already renewed tries again rather than renewing twice")
    func lateRefusalDoesNotRenewAgain() async throws {
        let state = State()
        let server = try makeServer(state)
        let port = try await server.start()
        defer { server.stop() }
        let saved = Saved()
        let books = try adapter(port: port, saved: saved)

        // `authenticate` checks the expired token with `/api/me`, which takes
        // 600ms to refuse; the library request is refused at once and renews
        // in the meantime. By the time the slow refusal lands, its token is
        // history.
        async let verified: Void = books.authenticate()
        try await Task.sleep(for: .milliseconds(50))
        _ = try await books.libraries()
        try await verified

        #expect(state.counts.refreshes == 1, "a second renewal spends the rotated token for nothing")
        #expect(saved.credential == .audiobookshelfTokens(access: "a2", refresh: "r2"))
    }

    @Test("The refresh token goes in its own header, not as a bearer token, and is not sent back as a cookie")
    func refreshTokenTravelsOnce() async throws {
        let state = State()
        let server = try makeServer(state)
        let port = try await server.start()
        defer { server.stop() }
        let books = try adapter(port: port, saved: Saved())

        _ = try await books.libraries()
        _ = try await books.libraries()

        let counts = state.counts
        #expect(counts.authorisations == [""], "Audiobookshelf reads x-refresh-token or the cookie, never Authorization")
        #expect(counts.cookies.allSatisfy { !$0.contains("refresh_token") }, "\(counts.cookies)")
    }
}
