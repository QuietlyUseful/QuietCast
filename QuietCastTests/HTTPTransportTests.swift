import Foundation
import Testing
@testable import QuietCastCore

/// The HTTP transport port (docs/android/shared-code.md §3), against a real
/// server on a real socket: the same suite on iOS and on the Android
/// emulator, so the two Foundations are held to one contract.
///
/// What it guards, each a fault this project has had: a body read whole
/// (forensic audit H3, the app killed for memory), a redirect that carried a
/// credential to another host or followed a server off itself
/// (`HostileServerTests`), a cookie that outlived its secret (§3.73).
@Suite("The HTTP transport port", .serialized)
struct HTTPTransportTests {

    private static let credential = "Bearer eyJSECRET"

    private func server(_ answer: @escaping @Sendable (LoopbackHTTPServer.Request) -> LoopbackHTTPServer.Answer) throws -> LoopbackHTTPServer {
        try LoopbackHTTPServer(answer: answer)
    }

    /// A server's own client: no redirect off it.
    private func serverTransport(_ base: URL) -> URLSessionTransport {
        URLSessionTransport(.server(ServerDescriptor(
            kind: .audiobookshelf, displayName: "Books", baseURL: base, username: "jacob"
        )))
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(Self.credential, forHTTPHeaderField: "Authorization")
        return request
    }

    private func status(_ response: URLResponse) -> Int? { (response as? HTTPURLResponse)?.statusCode }

    @Test("A body is read whole, with the app's own User-Agent")
    func readsBody() async throws {
        let server = try server { _ in .body(status: 200, headers: ["Content-Type": "application/json"], Data(#"{"ok":true}"#.utf8)) }
        defer { server.stop() }
        let transport = serverTransport(server.url)

        let (data, response) = try await transport.data(for: request(server.url.appending(path: "api/me")), limit: 1_000)
        #expect(status(response) == 200)
        #expect(String(decoding: data, as: UTF8.self) == #"{"ok":true}"#)
        #expect(server.requests.first?.headers["user-agent"] == ServerHTTPClient.userAgent)
    }

    @Test("An endless body is cut off at the limit, and the caller answered at once")
    func endlessBodyIsCutOff() async throws {
        // 128 MB on offer, a megabyte allowed.
        let server = try server { _ in .endless(chunk: 64 * 1_024, count: 2_048) }
        defer { server.stop() }
        let transport = URLSessionTransport(PinnedURLSession.policy)

        let started = ContinuousClock.now
        await #expect(throws: URLError(.dataLengthExceedsMaximum)) {
            _ = try await transport.data(for: URLRequest(url: server.url.appending(path: "cover")), limit: 1_000_000)
        }
        let written = server.bytesWritten
        // Answered when the task completed rather than at the limit, the error
        // came after 39 to 134 MB of this on Android (and up to a gigabyte of
        // a longer one); at the limit, after 6 to 11 MB, in 10 to 25 ms.
        // Socket buffers account for the rest.
        #expect(written < 32 * 1_024 * 1_024, "wrote \(written) bytes before the caller was answered")
        #expect(ContinuousClock.now - started < .milliseconds(500))
        // **The server is not always left alone at once**: on Android libcurl
        // goes on draining the connection, into nothing, until corelibs
        // Foundation's queued chunks reach the cancel (docs/android/
        // shared-code.md §14, the HTTP transport port). Memory stays flat.
    }

    @Test("A body that declares more than the limit is refused before it is read")
    func declaredOversizeIsRefused() async throws {
        // Declares 128 MB and sends one: read rather than refused, the body
        // would fit the limit and then end short, which is another error.
        let server = try server { _ in
            .body(status: 200, headers: ["Content-Length": String(128 * 1_024 * 1_024)], Data(count: 1_000_000))
        }
        defer { server.stop() }
        let transport = URLSessionTransport(PinnedURLSession.policy)

        await #expect(throws: URLError(.dataLengthExceedsMaximum)) {
            _ = try await transport.data(for: URLRequest(url: server.url.appending(path: "cover")), limit: 2_000_000)
        }
    }

    @Test("A redirect on the same server is followed")
    func sameServerRedirectIsFollowed() async throws {
        let server = try server { request in
            request.path == "/old"
                ? .body(status: 302, headers: ["Location": "/new"])
                : .body(status: 200, Data("new".utf8))
        }
        defer { server.stop() }
        let transport = serverTransport(server.url)

        let (data, response) = try await transport.data(for: request(server.url.appending(path: "old")), limit: 1_000)
        #expect(status(response) == 200)
        #expect(String(decoding: data, as: UTF8.self) == "new")
        #expect(server.requests.map(\.path) == ["/old", "/new"])
        // **The two Foundations differ here, and neither is this port's
        // choice** (measured 2026-10-17, this server): Apple's `URLSession`
        // takes `Authorization` off every redirect, even one on the same
        // server, before the delegate sees it; Android's keeps it on every
        // redirect, to another host too. What both must do, and do, is never
        // let it leave the server (`crossServerRedirectIsRefused`,
        // `coverRedirectIsStripped`).
        #if canImport(Darwin)
        #expect(server.requests.last?.headers["authorization"] == nil)
        #else
        #expect(server.requests.last?.headers["authorization"] == Self.credential)
        #endif
    }

    @Test("A server's client does not follow it to another address: the 3xx comes back")
    func crossServerRedirectIsRefused() async throws {
        let elsewhere = try server { _ in .body(status: 200, Data("elsewhere".utf8)) }
        defer { elsewhere.stop() }
        let target = elsewhere.url.appending(path: "steal")
        let server = try server { _ in .body(status: 302, headers: ["Location": target.absoluteString]) }
        defer { server.stop() }
        let transport = serverTransport(server.url)

        let (_, response) = try await transport.data(for: request(server.url.appending(path: "api/me")), limit: 1_000)
        #expect(status(response) == 302)
        #expect(elsewhere.requests.isEmpty, "nothing, the credential included, may reach the other address")
    }

    @Test("A cover may follow a redirect elsewhere, but takes no credential with it")
    func coverRedirectIsStripped() async throws {
        let elsewhere = try server { _ in .body(status: 200, Data("jpeg".utf8)) }
        defer { elsewhere.stop() }
        let target = elsewhere.url.appending(path: "cover.jpg")
        let server = try server { _ in .body(status: 302, headers: ["Location": target.absoluteString]) }
        defer { server.stop() }
        let transport = URLSessionTransport(PinnedURLSession.policy)

        var cover = request(server.url.appending(path: "api/items/1/cover"))
        cover.setValue("refresh_token=SECRET", forHTTPHeaderField: "Cookie")
        let (data, _) = try await transport.data(for: cover, limit: 1_000)
        #expect(String(decoding: data, as: UTF8.self) == "jpeg")
        let arrived = try #require(elsewhere.requests.first)
        #expect(arrived.headers["authorization"] == nil)
        #expect(arrived.headers["cookie"] == nil)
    }

    @Test("Cancelling the caller cancels the request")
    func cancellationReachesTheRequest() async throws {
        let server = try server { _ in .hold }
        defer { server.stop() }
        let transport = serverTransport(server.url)
        let url = server.url.appending(path: "api/me")

        let task = Task { try await transport.data(for: URLRequest(url: url), limit: 1_000) }
        while server.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let started = ContinuousClock.now
        task.cancel()
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(ContinuousClock.now - started < .seconds(5), "a cancelled request must not wait out its timeout")
    }

    @Test("Cookies are kept for the transport's life, and a named one can be forgotten")
    func cookiesAreForgotten() async throws {
        let server = try server { request in
            request.path == "/login"
                ? .body(status: 200, headers: ["Set-Cookie": "refresh_token=SECRET; Path=/"])
                : .body(status: 200)
        }
        defer { server.stop() }
        let transport = serverTransport(server.url)

        _ = try await transport.data(for: URLRequest(url: server.url.appending(path: "login")), limit: 1_000)
        _ = try await transport.data(for: URLRequest(url: server.url.appending(path: "me")), limit: 1_000)
        transport.forgetCookies(named: ["refresh_token"])
        _ = try await transport.data(for: URLRequest(url: server.url.appending(path: "me")), limit: 1_000)

        let cookies = server.requests.map { $0.headers["cookie"] ?? "" }
        #expect(cookies.count == 3)
        #expect(cookies.dropFirst().first?.contains("refresh_token=SECRET") == true, "kept between requests")
        #expect(cookies.last?.contains("refresh_token") == false, "forgotten when asked")
    }

    @Test("Through the server client, a refused redirect is explained, not followed")
    func clientExplainsRefusedRedirect() async throws {
        let elsewhere = try server { _ in .body(status: 200, Data("{}".utf8)) }
        defer { elsewhere.stop() }
        let target = elsewhere.url.appending(path: "login")
        let server = try server { _ in .body(status: 302, headers: ["Location": target.absoluteString]) }
        defer { server.stop() }
        let client = ServerHTTPClient(descriptor: ServerDescriptor(
            kind: .audiobookshelf, displayName: "Books", baseURL: server.url, username: "jacob"
        ))

        do {
            _ = try await client.data(for: URLRequest(url: try client.url(path: "api/me")))
            Issue.record("a refused redirect must fail")
        } catch let ServerError.unsupportedServer(detail) {
            #expect(detail == CoreStrings.text("The server redirected to a different address, which QuietCast doesn't follow. Check the server's address and its proxy settings."))
        }
        #expect(elsewhere.requests.isEmpty)
    }

    @Test("Through the server client, an endless answer is stopped")
    func clientStopsEndlessAnswer() async throws {
        let server = try server { _ in .endless(chunk: 64 * 1_024, count: 2_048) }
        defer { server.stop() }
        let client = ServerHTTPClient(
            descriptor: ServerDescriptor(kind: .navidrome, displayName: "Music", baseURL: server.url, username: "jacob"),
            maximumResponseBytes: 1_000_000
        )

        await #expect(throws: ServerError.network(detail: CoreStrings.text("The server sent far more than expected, so QuietCast stopped reading."))) {
            _ = try await client.data(for: URLRequest(url: try client.url(path: "rest/ping.view")))
        }
    }
}
