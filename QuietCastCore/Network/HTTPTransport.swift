import Foundation
import Synchronization

/// The HTTP transport port (docs/android/shared-code.md §3): how Core sends a
/// request to one of the listener's servers, or fetches a cover, and reads
/// the answer.
///
/// Everything a request must obey is decided here, once, for every platform:
/// the body is capped (forensic audit H3), a redirect is followed only where
/// `RedirectPolicy` allows and with nothing of the listener's left on it, and
/// nothing is kept on disk (§3.73). What differs per platform is only how TLS
/// trust is answered and which connection settings the platform has
/// (`PlatformHTTP`).
public protocol HTTPTransport: AnyObject, Sendable {
    /// The response and its body, read until it ends.
    ///
    /// Refused with `URLError(.dataLengthExceedsMaximum)` as soon as the
    /// server declares more than `limit`, and cut off as soon as the body
    /// passes it when it declares nothing. A redirect `RedirectPolicy` refuses
    /// arrives as the 3xx itself. Cancelling the calling task cancels the
    /// request.
    func data(for request: URLRequest, limit: Int) async throws -> (Data, URLResponse)

    /// Drops the cookies named, whichever host set them. See
    /// `ServerHTTPClient.forgetCookies(named:)`.
    func forgetCookies(named names: Set<String>)

    /// Cancels whatever is in flight and refuses anything after.
    func invalidate()
}

/// The rules a transport follows, fixed when it is made.
public struct HTTPTransportPolicy: @unchecked Sendable {
    /// The pin to apply to a host and port, or `nil` for "none recorded: use
    /// the system's validation". A pin is only ever consulted for a
    /// certificate the system has already refused.
    public var pin: @Sendable (PinScope) -> String?
    /// Whether a redirect may leave the host it started on. False for a
    /// client that carries credentials. See `RedirectPolicy`.
    public var allowsCrossHostRedirects: Bool
    public var requestTimeout: TimeInterval
    public var resourceTimeout: TimeInterval
    /// Wait for a network rather than failing at once. Only where the
    /// platform can (`PlatformHTTP.configure`).
    public var waitsForConnectivity: Bool
    /// Stand-ins for the network, for tests. `nil` in production.
    var protocolClasses: [AnyClass]?

    public init(
        pin: @escaping @Sendable (PinScope) -> String?,
        allowsCrossHostRedirects: Bool,
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval,
        waitsForConnectivity: Bool = false
    ) {
        self.pin = pin
        self.allowsCrossHostRedirects = allowsCrossHostRedirects
        self.requestTimeout = requestTimeout
        self.resourceTimeout = resourceTimeout
        self.waitsForConnectivity = waitsForConnectivity
    }

    /// Who is asking, for the server's logs: what every request sends as its
    /// `User-Agent` (`ServerHTTPClient.userAgent`).
    public var userAgent: String { ServerHTTPClient.userAgent }

    /// One server's client: its pin applies to its own host and port and no
    /// other, and redirects may not leave it, because it carries the
    /// listener's credentials.
    static func server(_ descriptor: ServerDescriptor, protocolClasses: [AnyClass]? = nil) -> HTTPTransportPolicy {
        server(ServerHTTPClient.Routing(ServerRoute(descriptor)), protocolClasses: protocolClasses)
    }

    /// The same, for a server that may move between its addresses or be told
    /// of a new one: the pins are read from its route at each handshake.
    static func server(_ routing: ServerHTTPClient.Routing, protocolClasses: [AnyClass]? = nil) -> HTTPTransportPolicy {
        var policy = HTTPTransportPolicy(
            // Never apply a pin to an address it was not recorded for: each
            // of a server's addresses has its own (`ServerDescriptor.pins`).
            // `PinScope` compares the host in lower case: a host is not case
            // sensitive, and the one typed into the address field need not
            // match the one the handshake names.
            pin: { scope in routing.route.pins[scope] },
            allowsCrossHostRedirects: false,
            requestTimeout: 20,
            resourceTimeout: 120,
            // A first request to a home server can fail while the interface
            // is still settling, even with a satisfied path: what happened on
            // the first real Navidrome connection, and it succeeded on an
            // immediate retry.
            waitsForConnectivity: true
        )
        policy.protocolClasses = protocolClasses
        return policy
    }
}

/// The transport, over Foundation's `URLSession`, which both platforms have:
/// Apple's, and swift-corelibs-foundation's on Android (libcurl underneath).
///
/// **Driven by a delegate, not by `bytes(for:)` or `data(for:)`.** Android's
/// Foundation has no `bytes(for:)`, and `data(for:)` buffers a body whole,
/// which is the endless-body crash the cap exists for. A data task reporting
/// to a delegate streams on both, and asks the delegate about every redirect
/// on both (measured on the Android emulator against a real server,
/// 2026-10-17: a redirect the delegate refuses completes with the 3xx, and one
/// it follows to another host carries the original's `Authorization` header,
/// as Apple's does).
///
/// **Ephemeral, and no URL cache at all**: a cache writes signed URLs and
/// `Authorization` headers into `Cache.db`, and the shared cookie jar keeps
/// Audiobookshelf's 30-day `refresh_token` (§3.73). Ephemeral keeps cookies
/// in memory for this transport's life.
final class URLSessionTransport: HTTPTransport {
    private let session: URLSession
    let delegate: TransportDelegate

    init(_ policy: HTTPTransportPolicy) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = policy.requestTimeout
        configuration.timeoutIntervalForResource = policy.resourceTimeout
        configuration.httpAdditionalHeaders = ["User-Agent": ServerHTTPClient.userAgent]
        if let protocolClasses = policy.protocolClasses {
            configuration.protocolClasses = protocolClasses
        }
        PlatformHTTP.configure(configuration, for: policy)
        delegate = TransportDelegate(policy: policy)
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// What this transport's session keeps, for the tests that say it keeps
    /// nothing on disk.
    var configuration: URLSessionConfiguration { session.configuration }

    func data(for request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(task, limit: limit, continuation: continuation)
            }
        } onCancel: {
            task.cancel()
        }
    }

    func forgetCookies(named names: Set<String>) {
        guard let jar = session.configuration.httpCookieStorage else { return }
        for cookie in jar.cookies ?? [] where names.contains(cookie.name) {
            jar.deleteCookie(cookie)
        }
    }

    func invalidate() {
        session.invalidateAndCancel()
    }
}

/// Collects each task's answer, applies the cap, and answers redirects. TLS
/// trust is answered in the platform's adapter file
/// (`PlatformHTTP+Apple.swift`), which is the only part that differs.
final class TransportDelegate: NSObject, URLSessionDataDelegate, Sendable {
    let policy: HTTPTransportPolicy

    private struct Load {
        let continuation: CheckedContinuation<(Data, URLResponse), Error>
        let limit: Int
        var response: URLResponse?
        var data = Data()
    }

    private let loads = Mutex<[Int: Load]>([:])

    init(policy: HTTPTransportPolicy) {
        self.policy = policy
    }

    func start(
        _ task: URLSessionDataTask,
        limit: Int,
        continuation: CheckedContinuation<(Data, URLResponse), Error>
    ) {
        loads.withLock { $0[task.taskIdentifier] = Load(continuation: continuation, limit: limit) }
        task.resume()
    }

    /// Answers the caller now and lets go of what was read, rather than at
    /// the task's completion. **On Android that can be a gigabyte later**:
    /// corelibs Foundation queues every chunk for the delegate, libcurl reads
    /// on ahead of it, and the cancel lands only once the queue drains
    /// (measured on the emulator, 2026-10-17, over loopback: the error
    /// arrived after 0.8 to 1.3 GB of an endless body).
    private func refuse(_ task: URLSessionTask) {
        loads.withLock { $0.removeValue(forKey: task.taskIdentifier) }?
            .continuation.resume(throwing: URLError(.dataLengthExceedsMaximum))
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let declared = response.expectedContentLength
        let allowed = loads.withLock { loads -> Bool in
            guard var load = loads[dataTask.taskIdentifier] else { return false }
            guard declared <= Int64(load.limit) else { return false }
            load.response = response
            if declared > 0 { load.data.reserveCapacity(Int(declared)) }
            loads[dataTask.taskIdentifier] = load
            return true
        }
        if !allowed { refuse(dataTask) }
        completionHandler(allowed ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let over = loads.withLock { loads -> Bool in
            guard var load = loads[dataTask.taskIdentifier] else { return false }
            guard load.data.count + data.count <= load.limit else { return true }
            load.data.append(data)
            loads[dataTask.taskIdentifier] = load
            return false
        }
        if over {
            refuse(dataTask)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let load = loads.withLock({ $0.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let error {
            load.continuation.resume(throwing: error)
        } else if let response = load.response {
            load.continuation.resume(returning: (load.data, response))
        } else {
            load.continuation.resume(throwing: URLError(.badServerResponse))
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // `nil` refuses it: the task completes with the 3xx itself, which
        // `ServerHTTPClient.data(for:)` reports as a refusal.
        completionHandler(RedirectPolicy.follow(
            request,
            from: task.originalRequest,
            crossHost: policy.allowsCrossHostRedirects
        ))
    }
}
