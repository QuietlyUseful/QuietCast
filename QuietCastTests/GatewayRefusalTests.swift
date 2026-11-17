import Foundation
import Testing
@testable import QuietCastCore

/// Something in front of the server said no (pre-submission hardening S9).
///
/// Every 401 and 403 was "That username or password was rejected", and this
/// audience puts Authelia, Authentik, Cloudflare Access or a proxy's Basic
/// auth in front of a server as a matter of course. The two servers' own
/// refusals were measured on their public demos on 2026-10-05: Navidrome
/// answers a wrong password with HTTP 200 and a Subsonic envelope (code 40);
/// Audiobookshelf answers 401 with the bare word "Unauthorized", labelled
/// `text/html` on `/login`, and no `WWW-Authenticate` header.
@Suite("Refusals from in front of the server", .serialized)
struct GatewayRefusalTests {

    final class GatewayProtocol: URLProtocol, @unchecked Sendable {
        struct Answer {
            var status: Int
            var headers: [String: String]
            var body: String
        }

        nonisolated(unsafe) private static var answer = Answer(status: 200, headers: [:], body: "{}")
        private static let lock = NSLock()

        static func stage(_ answer: Answer) { lock.withLock { self.answer = answer } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let answer = Self.lock.withLock { Self.answer }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers
            )!
            if (300..<400).contains(answer.status), let location = answer.headers["Location"], let next = URL(string: location) {
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: next), redirectResponse: response)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func client(_ kind: ServerKind, address: String = "https://media.example.invalid") -> ServerHTTPClient {
        ServerHTTPClient(
            descriptor: ServerDescriptor(kind: kind, displayName: "Home", baseURL: URL(string: address)!, username: "jacob"),
            protocolClasses: [GatewayProtocol.self]
        )
    }

    private func refusal(
        _ kind: ServerKind,
        status: Int,
        headers: [String: String] = [:],
        body: String
    ) async -> ServerError? {
        GatewayProtocol.stage(.init(status: status, headers: headers, body: body))
        let client = client(kind)
        do {
            _ = try await client.data(for: URLRequest(url: try client.url(path: "api/me")))
            return nil
        } catch {
            return error as? ServerError
        }
    }

    private static let authentikPage = """
        <!DOCTYPE html>
        <html lang="en"><head><title>authentik</title></head><body><ak-flow-executor></ak-flow-executor></body></html>
        """

    /// Found on Android's setup screen, 2026-10-17: a server that is not
    /// Audiobookshelf answered `/login` with Python's HTML error page, and the
    /// listener was shown its first 200 characters of markup as the reason.
    @Test("An error page's markup is not shown as the server's words")
    func errorPageIsNotDetail() async {
        let page = """
            <!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 4.01//EN" "http://www.w3.org/TR/html4/strict.dtd">
            <html><head><title>Error response</title></head><body><h1>Error response</h1><p>Error code: 501</p></body></html>
            """
        let error = await refusal(.audiobookshelf, status: 501, headers: ["Content-Type": "text/html;charset=utf-8"], body: page)
        #expect(error == .httpStatus(code: 501, detail: nil))
    }

    @Test("A server's own plain words are still shown")
    func plainDetailIsKept() async {
        let error = await refusal(.audiobookshelf, status: 500, headers: ["Content-Type": "text/plain"], body: "  database is locked\n")
        #expect(error == .httpStatus(code: 500, detail: "database is locked"))
    }

    @Test("Audiobookshelf's own refusal is still a wrong password")
    func audiobookshelfRefusalIsCredentials() async {
        // Exactly what audiobooks.dev sent for a wrong password.
        let error = await refusal(.audiobookshelf, status: 401, headers: ["Content-Type": "text/html; charset=utf-8"], body: "Unauthorized")
        #expect(error == .credentialsRejected)
    }

    @Test("A 401 or 403 on Navidrome's API is never Navidrome's own")
    func navidromeNeverAnswers401() async {
        #expect(await refusal(.navidrome, status: 401, body: "Unauthorized") == .gatewayRefused(.refused(status: 401)))
        #expect(await refusal(.navidrome, status: 403, body: "Forbidden") == .gatewayRefused(.refused(status: 403)))
    }

    @Test("A proxy asking for a password of its own is said to be one")
    func basicAuthIsAProxy() async {
        let error = await refusal(
            .audiobookshelf, status: 401,
            headers: ["WWW-Authenticate": #"Basic realm="Restricted""#],
            body: "401 Authorization Required"
        )
        #expect(error == .gatewayRefused(.passwordPrompt))
        #expect(error?.isAuthenticationFailure == false, "re-entering the server's password cannot help, and must not be offered")
    }

    @Test("A gateway's web page refusing the request is not the server's refusal")
    func htmlRefusalIsAGateway() async {
        let error = await refusal(.audiobookshelf, status: 403, headers: ["Content-Type": "text/html"], body: Self.authentikPage)
        #expect(error == .gatewayRefused(.refused(status: 403)))
    }

    @Test("A sign-in page where the API should be is said to be one, not a garbled response")
    func signInPageIsNamed() async throws {
        GatewayProtocol.stage(.init(status: 200, headers: ["Content-Type": "text/html"], body: Self.authentikPage))
        let client = client(.audiobookshelf)
        struct Me: Decodable, Sendable { let id: String }
        await #expect(throws: ServerError.gatewayRefused(.signInPage)) {
            _ = try await client.decode(Me.self, from: URLRequest(url: try client.url(path: "api/me")))
        }
    }

    @Test("HTML inside a JSON answer is not a web page")
    func htmlInsideJSONIsFine() async throws {
        GatewayProtocol.stage(.init(
            status: 200, headers: ["Content-Type": "application/json"],
            body: #"{"description":"<html><body><p>A podcast about servers</p></body></html>"}"#
        ))
        let client = client(.audiobookshelf)
        struct Show: Decodable, Sendable { let description: String }
        let show = try await client.decode(Show.self, from: URLRequest(url: try client.url(path: "api/items/1")))
        #expect(show.description.hasPrefix("<html>"))
    }

    @Test("http:// sent to https:// on the same server says to type https://")
    func upgradeIsExplained() async {
        GatewayProtocol.stage(.init(
            status: 301, headers: ["Location": "https://media.example.invalid/api/me"], body: ""
        ))
        let client = client(.audiobookshelf, address: "http://media.example.invalid")
        do {
            _ = try await client.data(for: URLRequest(url: try client.url(path: "api/me")))
            Issue.record("a refused redirect must fail")
        } catch let ServerError.unsupportedServer(detail) {
            #expect(detail == CoreStrings.text("This server only answers over HTTPS. Enter its address with https:// at the start."))
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test("Only a same-server move from http to https counts as an upgrade")
    func upgradeDetection() {
        let http = URL(string: "http://music.example.test:4533/rest/ping.view")!
        #expect(ServerHTTPClient.isUpgradeToHTTPS(from: http, location: "https://music.example.test/rest/ping.view"))
        #expect(!ServerHTTPClient.isUpgradeToHTTPS(from: http, location: "https://auth.example.test/login"))
        #expect(!ServerHTTPClient.isUpgradeToHTTPS(from: http, location: "/login"))
        #expect(!ServerHTTPClient.isUpgradeToHTTPS(from: URL(string: "https://music.example.test")!, location: "https://music.example.test/x"))
    }
}
