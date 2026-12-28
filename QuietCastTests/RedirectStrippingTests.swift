import Foundation
import Testing
@testable import QuietCastCore

/// Every session that may follow a redirect to another host takes the
/// listener's credentials off it first (pre-submission hardening TR4).
///
/// `RedirectPolicy.stripped` is applied in three delegates, and only one call
/// site, for one header, was tested: nothing failed if a delegate dropped it,
/// and the cookie and query branches were never exercised anywhere.
@Suite("Redirects carry nothing of the listener's away", .serialized)
@MainActor
struct RedirectStrippingTests {

    enum Delegate: String, CaseIterable, Sendable {
        case covers, downloads, streams
    }

    private func follow(_ delegate: Delegate, to next: String) async -> URLRequest? {
        var original = URLRequest(url: URL(string: "https://a.test/f?token=SECRET&x=1")!)
        original.setValue("Bearer eyJSECRET", forHTTPHeaderField: "Authorization")
        original.setValue("refresh_token=SECRET", forHTTPHeaderField: "Cookie")
        let task = URLSession(configuration: .ephemeral).dataTask(with: original)
        // Foundation copies the headers onto a redirect, and a proxy that
        // rewrites `$request_uri` copies the query into `Location` itself.
        var redirected = URLRequest(url: URL(string: next)!)
        redirected.allHTTPHeaderFields = original.allHTTPHeaderFields
        let response = HTTPURLResponse(url: original.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": next])!

        return await withCheckedContinuation { continuation in
            switch delegate {
            case .covers:
                (PinnedURLSession.shared.platform as! URLSessionTransport).delegate.urlSession(
                    URLSession.shared, task: task, willPerformHTTPRedirection: response, newRequest: redirected
                ) { continuation.resume(returning: $0) }
            case .downloads:
                DownloadManager(
                    store: DownloadStore(rootDirectory: URL.temporaryDirectory.appending(path: "qc-strip-\(UUID().uuidString)")),
                    sessionIdentifier: "quietcast.tests.strip.\(UUID().uuidString)"
                ).backgroundEngine.urlSession(
                    URLSession.shared, task: task, willPerformHTTPRedirection: response, newRequest: redirected
                ) { continuation.resume(returning: $0) }
            case .streams:
                let transport = PinnedStreamTransport(pin: { _ in nil })
                transport.urlSession(
                    URLSession.shared, task: task, willPerformHTTPRedirection: response, newRequest: redirected
                ) { continuation.resume(returning: $0) }
                transport.invalidate()
            }
        }
    }

    @Test("Leaving the server strips the header, the cookie and the query credential", arguments: Delegate.allCases)
    func crossOriginIsStripped(_ delegate: Delegate) async throws {
        let followed = try #require(await follow(delegate, to: "https://b.test/f?token=SECRET&x=1"))
        #expect(followed.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(followed.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(followed.url?.query() == "x=1")
    }

    @Test("Staying on the server keeps what the request had", arguments: Delegate.allCases)
    func sameOriginIsKept(_ delegate: Delegate) async throws {
        let followed = try #require(await follow(delegate, to: "https://a.test/g?token=SECRET&x=1"))
        #expect(followed.value(forHTTPHeaderField: "Authorization") == "Bearer eyJSECRET")
        #expect(followed.url?.query()?.contains("token=SECRET") == true)
    }

    @Test("Never down to plain text", arguments: Delegate.allCases)
    func downgradeIsRefused(_ delegate: Delegate) async {
        #expect(await follow(delegate, to: "http://a.test/f?x=1") == nil)
    }
}
