import Foundation

/// One header the listener asked to be sent to their server: a service
/// token for an access gateway (Cloudflare Access), a proxy's own password.
/// The value is a secret and is kept where the sign-in is, never in the
/// saved server list (1.4, F12; state-of-the-app.md §3.115).
public struct RequestHeader: Hashable, Codable, Sendable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// Every header the listener has given, by the address it is for, and the
/// one function that puts them on a request.
///
/// **By address, as a certificate pin is, and for the main address only.**
/// A gateway stands in front of the address the world sees; the address at
/// home (`ServerDescriptor.homeURL`) is the server itself, often over plain
/// HTTP, and a service token sent there is a secret told to the house for
/// nothing. So a request carries the headers when it is inside the address
/// they were given for (`ServerOrigin.contains`: scheme, host, port and
/// path), and no other request does.
///
/// Process-wide because the requests are: covers, streams and background
/// downloads are made by sessions that belong to no one server
/// (`PinnedURLSession`, `PinnedStreamTransport`, the transfer engine).
/// `ServerStore` publishes here, as it publishes pins and signers.
public final class RequestHeaders: @unchecked Sendable {
    public static let shared = RequestHeaders()

    private let lock = NSLock()
    private var entries: [(base: URL, headers: [RequestHeader])] = []

    public init() {}

    /// The headers for one address, replacing what it had. None removes it.
    public func set(_ headers: [RequestHeader], for base: URL) {
        lock.withLock {
            entries.removeAll { $0.base == base }
            if !headers.isEmpty { entries.append((base, headers)) }
        }
    }

    /// Everything at once, as the saved servers have it.
    public func replaceAll(_ all: [(base: URL, headers: [RequestHeader])]) {
        lock.withLock { entries = all.filter { !$0.headers.isEmpty } }
    }

    /// What was given for exactly this address.
    public func headers(givenFor base: URL) -> [RequestHeader] {
        lock.withLock { entries.first { $0.base == base }?.headers ?? [] }
    }

    /// What a request to this URL carries.
    public func headers(for url: URL?) -> [RequestHeader] {
        guard let url else { return [] }
        return lock.withLock {
            entries
                .filter { ServerOrigin.contains(url, base: $0.base) }
                // The longest address wins where one is inside another: two
                // servers behind one host, at `/` and at `/books`.
                .max { $0.base.absoluteString.count < $1.base.absoluteString.count }?
                .headers ?? []
        }
    }

    public func hasHeaders(for url: URL?) -> Bool { !headers(for: url).isEmpty }

    /// The request, with the listener's headers for its address. **Never
    /// over one the request already has**: the app's own `Authorization` is
    /// the sign-in, and `RequestHeaderForm` refuses the name for that reason;
    /// this is the same rule held a second time.
    public func applied(to request: URLRequest) -> URLRequest {
        let headers = headers(for: request.url)
        guard !headers.isEmpty else { return request }
        var request = request
        for header in headers where request.value(forHTTPHeaderField: header.name) == nil {
            request.setValue(header.value, forHTTPHeaderField: header.name)
        }
        return request
    }

    /// Taken off a request that is leaving the address they were for
    /// (`RedirectPolicy.stripped`): Foundation copies a request's headers to
    /// wherever a redirect points.
    func removed(from request: URLRequest, sentTo original: URL?) -> URLRequest {
        let headers = headers(for: original)
        guard !headers.isEmpty else { return request }
        var request = request
        for header in headers { request.setValue(nil, forHTTPHeaderField: header.name) }
        return request
    }
}

/// A transport that sends the listener's headers. Everything that talks to
/// a server over `HTTPTransport` is made by `HTTPTransports.make`, so the
/// API, the covers, the sign-in check and the address probe carry them
/// without each remembering to.
final class HeaderedTransport: HTTPTransport {
    /// The platform's transport underneath (`HTTPTransport.platform`).
    let inner: any HTTPTransport
    private let headers: RequestHeaders

    init(_ inner: any HTTPTransport, headers: RequestHeaders = .shared) {
        self.inner = inner
        self.headers = headers
    }

    func data(for request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {
        try await inner.data(for: headers.applied(to: request), limit: limit)
    }

    func forgetCookies(named names: Set<String>) { inner.forgetCookies(named: names) }
    func invalidate() { inner.invalidate() }
}

extension HTTPTransport {
    /// The platform's own transport, whatever stands in front of it.
    var platform: any HTTPTransport { (self as? HeaderedTransport)?.inner ?? self }
}

enum HTTPTransports {
    /// The platform's transport for this policy, sending the listener's
    /// headers. **Use this, not `PlatformHTTP.makeTransport`**: a transport
    /// made there reaches a server behind an access gateway as a stranger.
    static func make(_ policy: HTTPTransportPolicy) -> any HTTPTransport {
        HeaderedTransport(PlatformHTTP.makeTransport(policy))
    }
}
