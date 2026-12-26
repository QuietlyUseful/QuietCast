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

        /// The hour is up: every access token issued so far is refused.
        func expireAccessTokens() { lock.withLock { accepted.removeAll() } }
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

// MARK: - One server, one sign-in (audit of 1.3, F3 and F4)

extension AudiobookshelfRefreshRaceTests {
    /// A store as a launch finds it: the sign-in saved by an earlier one, its
    /// access token long expired, and the real factory making the real adapter.
    @MainActor
    private func storeAtLaunch(port: UInt16) async throws -> (store: ServerStore, credentials: InMemoryCredentialStore, id: UUID) {
        let descriptor = ServerDescriptor(
            kind: .audiobookshelf,
            displayName: "Books",
            baseURL: URL(string: "https://127.0.0.1:\(port)")!,
            username: "jacob",
            pinnedCertificateSHA256: try LocalTLSServer.Identity.first.fingerprint()
        )
        let credentials = InMemoryCredentialStore()
        let defaults = TestDefaults.named("quietcast.tests.\(UUID().uuidString)")
        try await ServerStore(credentials: credentials, defaults: defaults).commit(.init(
            descriptor: descriptor,
            libraries: [],
            server: AudiobookshelfServer(
                descriptor: descriptor,
                credential: .audiobookshelfTokens(access: "expired", refresh: "r1"),
                credentialUpdated: { _ in }
            )
        ))
        return (ServerStore(credentials: credentials, defaults: defaults), credentials, descriptor.id)
    }

    /// "Check now" on a server that was answering made a second adapter from
    /// the Keychain. Both held refresh token r2. An hour later whichever was
    /// asked first renewed (r2 for r3); the other then offered r2, was
    /// refused, and if it was the one in use the app said to sign in again.
    @MainActor
    @Test("Check now, and the hour after it, leave one adapter holding the newest sign-in")
    func checkNowDoesNotSplitTheSignIn() async throws {
        let state = State()
        let server = try makeServer(state)
        let port = try await server.start()
        defer { server.stop() }
        let (store, credentials, id) = try await storeAtLaunch(port: port)

        await store.connectAll()
        try #require(store.connections.first?.status.isConnected == true)
        let atLaunch = try #require(store.server(providing: .audiobook))

        // "Check now", on a server that is answering.
        await store.reconnect(id: id)
        let afterCheck = try #require(store.server(providing: .audiobook))
        #expect(atLaunch === afterCheck, "Check now left two live adapters for one server")
        #expect(store.connections.first?.status.isConnected == true)

        // An hour later the access token has run out. Whatever was handed the
        // server at launch asks first, then whatever asks the store for it.
        state.expireAccessTokens()
        #expect((try? await atLaunch.libraries()) != nil)
        #expect((try? await afterCheck.libraries()) != nil, "the adapter in use was refused after the other renewed")
        await store.reconnect(id: id)
        try? await Task.sleep(for: .milliseconds(300))

        #expect(store.connections.first?.status.isConnected == true, "the connection says the sign-in was refused")
        // Once at launch, once when the hour was up; never with a retired token.
        #expect(state.counts.refreshes == 2)
        #expect(try credentials.credential(for: id) == .audiobookshelfTokens(access: "a3", refresh: "r3"))
    }

    /// The adapter a sign-in replaces is still alive wherever a request of
    /// its own is in flight, and its gate was left open.
    @MainActor
    @Test("An adapter replaced by signing in again cannot save its sign-in over the new one")
    func aReplacedAdapterSavesNothing() async throws {
        let state = State()
        let server = try makeServer(state)
        let port = try await server.start()
        defer { server.stop() }
        let (store, credentials, id) = try await storeAtLaunch(port: port)
        await store.connectAll()
        let replaced = try #require(store.server(providing: .audiobook))
        let descriptor = try #require(store.connections.first?.descriptor)

        // Signed in again: a session of its own, saved by `commit`.
        let fresh = ServerCredential.audiobookshelfTokens(access: "another-session", refresh: "another-refresh")
        try await store.commit(.init(
            descriptor: descriptor,
            libraries: [],
            server: AudiobookshelfServer(descriptor: descriptor, credential: fresh, credentialUpdated: { _ in })
        ))
        try #require(try credentials.credential(for: id) == fresh)

        // The old adapter's hour runs out, and it renews its old session.
        state.expireAccessTokens()
        _ = try? await replaced.libraries()
        try #require(state.counts.refreshes == 2, "setup: the replaced adapter did not renew")

        #expect(try credentials.credential(for: id) == fresh, "the replaced adapter saved its sign-in over the new one")
    }

    /// Audiobookshelf says who the account is in answer to `/api/me`, and a
    /// renewal at connect was never followed by one.
    @Test("An admin whose access token had expired at launch is still an admin once it is renewed")
    func adminSurvivesARenewalAtConnect() async throws {
        let state = State()
        let server = try LocalTLSServer(identity: .first) { request in
            switch request.path {
            case "/auth/refresh":
                guard let renewed = state.renew(with: request.header("x-refresh-token")) else {
                    return .json("{}", status: 401)
                }
                return .json(#"{"user":{"type":"root","accessToken":"\#(renewed.access)","refreshToken":"\#(renewed.refresh)"}}"#)
            case "/api/me":
                guard state.accepts(request.header("Authorization")) else { return .json("Unauthorized", status: 401) }
                return .json(#"{"type":"root"}"#)
            default:
                return .json("{}", status: 404)
            }
        }
        let port = try await server.start()
        defer { server.stop() }
        let books = try adapter(port: port, saved: Saved())

        try await books.authenticate()

        let capabilities = await books.capabilities
        #expect(capabilities.canAddPodcasts)
        #expect(capabilities.canRemovePodcasts)
    }
}
