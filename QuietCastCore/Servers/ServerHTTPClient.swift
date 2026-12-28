import Foundation
import Synchronization

/// The HTTP layer both adapters share.
///
/// Its whole job is turning transport failures into `ServerError` cases the
/// setup UI can act on. "The operation couldn't be completed" tells a user
/// nothing; "that host isn't answering" and "the certificate isn't trusted" tell
/// them what to do next.
actor ServerHTTPClient {
    private let transport: any HTTPTransport
    /// Where requests go, of the addresses this server is known at. Behind a
    /// lock and read from anywhere: a URL is built outside the actor
    /// (`url(path:)`), and the transport asks it for a pin from a delegate
    /// queue.
    private let routing: Routing
    private nonisolated var baseURL: URL { routing.route.active }
    private let decoder: JSONDecoder

    /// A server's route, shared between its client and its transport.
    final class Routing: Sendable {
        private let state: Mutex<ServerRoute>
        init(_ route: ServerRoute) { state = Mutex(route) }
        var route: ServerRoute {
            get { state.withLock { $0 } }
            set { state.withLock { $0 = newValue } }
        }
    }

    /// Where this server's requests go now, and every address it has.
    nonisolated var route: ServerRoute { routing.route }

    /// Moves to another of the server's addresses. Requests in flight finish
    /// where they were sent; everything built from here on goes to the new
    /// one. See `ServerRoute`.
    nonisolated func follow(_ route: ServerRoute) { routing.route = route }

    /// - Parameter protocolClasses: stand-ins for the network, for tests. A
    ///   `URLProtocol` registered globally is **not** consulted by a session
    ///   built from its own configuration — only by `URLSession.shared` — so a
    ///   test with no way in here cannot exercise an adapter above the JSON
    ///   decoder at all, which is why every server test in this project stops at
    ///   the model layer. `nil` in production, and the configuration is otherwise
    ///   untouched.
    init(
        descriptor: ServerDescriptor,
        decoder: JSONDecoder = JSONDecoder(),
        protocolClasses: [AnyClass]? = nil,
        maximumResponseBytes: Int = ServerHTTPClient.maximumResponseBytes
    ) {
        let routing = Routing(ServerRoute(descriptor))
        self.routing = routing
        kind = descriptor.kind
        self.decoder = decoder
        self.maximumResponseBytes = maximumResponseBytes

        // Ephemeral, with no URL cache, a pin for this server's own host and
        // port only, no redirect off it, and waiting for a network that is
        // still settling: `HTTPTransportPolicy.server`, `URLSessionTransport`.
        transport = HTTPTransports.make(.server(routing, protocolClasses: protocolClasses))
    }

    /// Who is asking, for the server's own logs (pre-submission hardening
    /// C5): the app's real version, which said 0.1 since the first build, and
    /// where to find out what it is, so an administrator looking at a burst
    /// of requests knows what made them and where to say so.
    static let userAgent: String = {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        return "QuietCast/\(version ?? "1") (\(PlatformHTTP.systemName); +https://quietlyuseful.co.uk/quietcast/)"
    }()

    /// The longest `Retry-After` worth waiting for before trying once more.
    /// A server asking for longer is told no by the listener seeing the
    /// error, rather than by this client queueing up behind it.
    static let longestRetryAfter: TimeInterval = 10

    /// Which server this is, which decides who a 401 came from. See
    /// `refusal(status:response:body:kind:)`.
    private let kind: ServerKind

    /// Whether the listener pinned the certificate of the address a request
    /// went to, which is what makes a certificate failure mean "it changed"
    /// rather than "it is not trusted". See `translate(_:host:pinned:)`.
    private nonisolated func isPinned(_ url: URL?) -> Bool {
        let route = routing.route
        return PinScope(url: url ?? route.active).map { route.pins[$0] != nil } ?? false
    }

    /// What this client's session keeps, for the tests that say it keeps
    /// nothing on disk.
    nonisolated var configuration: URLSessionConfiguration? { (transport.platform as? URLSessionTransport)?.configuration }

    /// Drops the cookies named, whichever host set them.
    ///
    /// The session keeps cookies in memory for its life, which a proxy that
    /// sets its own may need. A cookie that carries a secret this app already
    /// keeps in the Keychain is another matter: it would be sent back with
    /// every request until the app quits. See
    /// `AudiobookshelfServer.secretCookies`.
    func forgetCookies(named names: Set<String>) {
        transport.forgetCookies(named: names)
    }

    /// The most any API response may be.
    ///
    /// `session.data(for:)` buffered a response whole, bounded only by the
    /// 120-second resource timeout, which on a home LAN is many gigabytes: a
    /// broken server streaming an endless body would have had the app killed
    /// for memory. The largest real response measured against a full library
    /// is a few hundred kilobytes; 32 MB is two orders of magnitude over it.
    /// Audio never comes through here: it streams through `AVPlayer` and
    /// downloads through the download session, straight to disk.
    static let maximumResponseBytes = 32 * 1024 * 1024
    private let maximumResponseBytes: Int

    deinit {
        transport.invalidate()
    }

    /// Builds a URL against the server's base, appending path and query.
    ///
    /// - Parameter percentEncodedQuery: items whose values are already escaped.
    ///   `URLComponents` leaves `+` alone in a query value, and a server that
    ///   parses its query string the usual way reads that as a space — which
    ///   silently corrupts anything base64, such as an Audiobookshelf filter.
    ///   Values passed here are written through verbatim.
    nonisolated func url(
        path: String,
        query: [URLQueryItem] = [],
        percentEncodedQuery: [URLQueryItem] = []
    ) throws -> URL {
        // Read once: a route may move between two lines of this.
        let baseURL = baseURL
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        // Paths are built from what the server sends (an item's id, a track's
        // `contentUrl`), and `appending(path:)` keeps `..` as it is: a hostile
        // server could aim its own token at another path on this host
        // (pre-submission hardening TR2). Nothing legitimate climbs.
        guard !ServerOrigin.hasDotSegments(path: trimmed) else {
            throw ServerError.invalidURL(baseURL.absoluteString + "/" + trimmed)
        }
        guard var components = URLComponents(
            url: baseURL.appending(path: trimmed),
            resolvingAgainstBaseURL: false
        ) else {
            throw ServerError.invalidURL(baseURL.absoluteString + "/" + trimmed)
        }
        if !query.isEmpty {
            components.queryItems = (components.queryItems ?? []) + query
        }
        if !percentEncodedQuery.isEmpty {
            components.percentEncodedQueryItems =
                (components.percentEncodedQueryItems ?? []) + percentEncodedQuery
        }
        Self.encodePlus(&components)
        guard let url = components.url else {
            throw ServerError.invalidURL(baseURL.absoluteString + "/" + trimmed)
        }
        return url
    }

    /// Escapes every `+` left in a query.
    ///
    /// `URLComponents` leaves `+` as it is in a query value, and a server that
    /// parses its query the usual way (Navidrome's Go, Audiobookshelf's
    /// Express) reads it as a space. So a username like `me+music@example.com`
    /// was refused as a wrong password, an API key with a `+` in it did not
    /// work, and a search for "rock+roll" looked for "rock roll"
    /// (pre-submission hardening CR4). A `+` still in the encoded query can
    /// only have come from a value, so escaping all of them is exact.
    nonisolated static func encodePlus(_ components: inout URLComponents) {
        guard let query = components.percentEncodedQuery, query.contains("+") else { return }
        components.percentEncodedQuery = query.replacingOccurrences(of: "+", with: "%2B")
    }

    func data(for request: URLRequest) async throws -> Data {
        // Only the path is logged. A full URL would leak the salted token or API
        // key that Subsonic auth puts in the query string.
        let path = request.url?.path() ?? "?"
        let method = request.httpMethod ?? "GET"

        let response: (Data, URLResponse)
        do {
            response = try await politely(request)
        } catch let error as ServerError {
            ServerLog.http.error(
                "\(method, privacy: .public) \(path, privacy: .public) failed: \(LogSafe.describe(error), privacy: .public)"
            )
            throw error
        } catch {
            let translated = Self.translate(error, host: request.url?.host() ?? baseURL.host() ?? "", pinned: isPinned(request.url))
            // The `URLError`'s code, never its description: the description is
            // the failing URL, query and all, and for Subsonic that is the
            // credential. The code is also the more exact diagnosis; the
            // translated sentence names the host, which a public line must not.
            let code = (error as? URLError).map { "URLError \($0.code.rawValue)" } ?? "\(type(of: error))"
            ServerLog.http.error(
                "\(method, privacy: .public) \(path, privacy: .public) failed: \(code, privacy: .public), \(String(describing: translated), privacy: .public)"
            )
            throw translated
        }

        guard let http = response.1 as? HTTPURLResponse else {
            throw ServerError.network(detail: CoreStrings.text("The server sent a response that wasn't HTTP."))
        }

        ServerLog.http.debug(
            "\(method, privacy: .public) \(path, privacy: .public) → \(http.statusCode, privacy: .public), \(response.0.count, privacy: .public) bytes"
        )

        // A redirect this app refused (see `RedirectPolicy`) arrives as the
        // 3xx itself. Said plainly, because the fix is on the server.
        if (300..<400).contains(http.statusCode) {
            // The commonest one has a one-line answer: `http://` typed for a
            // server whose proxy sends everything to HTTPS.
            if Self.isUpgradeToHTTPS(from: request.url, location: http.value(forHTTPHeaderField: "Location")) {
                throw ServerError.unsupportedServer(
                    detail: CoreStrings.text("This server only answers over HTTPS. Enter its address with https:// at the start.")
                )
            }
            throw ServerError.unsupportedServer(
                detail: CoreStrings.text("The server redirected to a different address, which QuietCast doesn't follow. Check the server's address and its proxy settings.")
            )
        }

        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                let refusal = Self.refusal(status: http.statusCode, response: http, body: response.0, kind: kind)
                if refusal != .credentialsRejected {
                    ServerLog.http.error(
                        "\(method, privacy: .public) \(path, privacy: .public) was refused by something in front of the server: \(String(describing: refusal), privacy: .public)"
                    )
                }
                throw refusal
            }
            let detail = Self.readableDetail(response.0)
            ServerLog.http.error(
                "\(method, privacy: .public) \(path, privacy: .public) returned \(http.statusCode, privacy: .public)"
            )
            throw ServerError.httpStatus(code: http.statusCode, detail: detail)
        }

        // A web page where the API should be is never the server's own
        // answer: both APIs speak JSON. It is a gateway's sign-in page,
        // reached through a redirect on the same host, or a Wi-Fi network's.
        if Self.isWebPage(response.0) {
            ServerLog.http.error(
                "\(method, privacy: .public) \(path, privacy: .public) answered with a web page"
            )
            throw ServerError.gatewayRefused(.signInPage)
        }

        return response.0
    }

    /// Who refused a 401 or 403: the server itself, or something in front.
    ///
    /// **Both used to be "That username or password was rejected"**, and this
    /// audience puts Authelia, Authentik, Cloudflare Access or a proxy's Basic
    /// auth in front of a server as a matter of course. Told apart by what the
    /// server itself never does, measured against both projects' public
    /// demos: Navidrome refuses a wrong password with HTTP 200 and a Subsonic
    /// envelope, never with 401 or 403; Audiobookshelf refuses with a bare
    /// "Unauthorized" and no `WWW-Authenticate` header (labelled `text/html`,
    /// which is why the body is read rather than the content type). A password
    /// challenge, or a real HTML document, is someone else's.
    nonisolated static func refusal(
        status: Int,
        response: HTTPURLResponse,
        body: Data,
        kind: ServerKind
    ) -> ServerError {
        if let challenge = response.value(forHTTPHeaderField: "WWW-Authenticate")?.lowercased(),
           ["basic", "digest", "negotiate", "ntlm", "bearer realm"].contains(where: { challenge.hasPrefix($0) }) {
            return .gatewayRefused(.passwordPrompt)
        }
        if isWebPage(body) || kind == .navidrome {
            return .gatewayRefused(.refused(status: status))
        }
        return .credentialsRejected
    }

    /// Whether a body is an HTML document, by its opening rather than by a
    /// content type a server may set carelessly.
    ///
    /// Markup first, and an `<html` tag near the start: JSON never opens with
    /// `<`, so an item description full of HTML inside a JSON answer cannot
    /// be mistaken for a page, while a page that opens with a byte-order
    /// mark, a comment or an XML declaration still is one.
    nonisolated static func isWebPage(_ body: Data) -> Bool {
        let opening = String(decoding: body.prefix(1_024), as: UTF8.self)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
            .lowercased()
        return opening.hasPrefix("<") && opening.contains("<html")
    }

    /// Whether a redirect is the same server sending `http` to `https`.
    /// The words of an error's body worth showing a listener, if any: a
    /// server's own plain sentence, trimmed and capped. **Never a web page**,
    /// whatever it is labelled: an error page's markup read as the reason
    /// (found 2026-10-17, a 501 page on Android's setup screen). The body's
    /// shape decides, not `Content-Type`, because Audiobookshelf labels its
    /// bare "Unauthorized" `text/html`.
    nonisolated static func readableDetail(_ body: Data) -> String? {
        guard let text = String(data: body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, !text.hasPrefix("<")
        else { return nil }
        return String(text.prefix(200))
    }

    nonisolated static func isUpgradeToHTTPS(from original: URL?, location: String?) -> Bool {
        guard let original, original.scheme?.lowercased() == "http",
              let location, let next = URL(string: location, relativeTo: original)?.absoluteURL,
              next.scheme?.lowercased() == "https"
        else { return false }
        return next.host()?.lowercased() == original.host()?.lowercased()
    }

    /// The response, asking once more after the wait a busy server named.
    ///
    /// A 429 or 503 with a short `Retry-After` is the server saying "not this
    /// second": an idempotent request waits as long as it asked and tries
    /// once more, and nothing else does. Without this the listener saw an
    /// error for a server that had said exactly when it would answer.
    private func politely(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let first = try await boundedData(for: request)
        guard ["GET", "HEAD"].contains(request.httpMethod ?? "GET"),
              let http = first.1 as? HTTPURLResponse,
              let wait = Self.retryAfter(http)
        else { return first }
        ServerLog.http.info("The server asked for \(wait, privacy: .public)s; asking again")
        try await Task.sleep(for: .seconds(wait))
        return try await boundedData(for: request)
    }

    /// How long a 429 or 503 asked to be left, when it is short enough to wait.
    nonisolated static func retryAfter(_ response: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        guard response.statusCode == 429 || response.statusCode == 503,
              let header = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces)
        else { return nil }
        let seconds: TimeInterval? = if let delay = TimeInterval(header) {
            delay
        } else {
            Self.httpDate.date(from: header).map { $0.timeIntervalSince(now) }
        }
        guard let seconds, seconds >= 0, seconds <= longestRetryAfter else { return nil }
        return seconds
    }

    private nonisolated static let httpDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    /// The body, read until it ends or passes `maximumResponseBytes`: refused
    /// early when the server declares a length over the cap, and cut off as
    /// soon as it passes it when it declares none.
    private func boundedData(for request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await transport.data(for: request, limit: maximumResponseBytes)
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
            throw Self.tooLarge
        }
    }

    private static var tooLarge: ServerError {
        .network(detail: CoreStrings.text("The server sent far more than expected, so QuietCast stopped reading."))
    }

    func decode<T: Decodable>(_ type: T.Type, from request: URLRequest) async throws -> T {
        let data = try await data(for: request)
        do {
            return try decoder.decode(type, from: data)
        } catch let refusal as ServerError {
            // **Not a decoding failure.** Subsonic refuses a request with HTTP
            // 200 and a `failed` envelope, so its refusals are only found, and
            // thrown, while the body is being decoded (`subsonicBody`). This
            // catch-all used to wrap them with everything else, and a listener
            // was told "The server's response couldn't be read.
            // credentialsRejected": a Swift case name, about a response that
            // was read perfectly well. What the server said is what is thrown.
            //
            // Only the shape is logged in the clear. A refusal's message is
            // the server's own sentence and can name what was asked for.
            let shape: String = switch refusal {
            case let .remote(code, _): "remote(code: \(code))"
            case let .httpStatus(code, _): "httpStatus(\(code))"
            default: String(String(describing: refusal).prefix { $0 != "(" })
            }
            ServerLog.http.error(
                "\(String(describing: type), privacy: .public) was refused: \(shape, privacy: .public)"
            )
            throw refusal
        } catch {
            // The body is logged at debug because a decode failure is otherwise
            // near-impossible to diagnose against someone else's server version.
            // It is `.private`, so it is redacted unless the device is being
            // actively debugged.
            ServerLog.http.error(
                "Failed to decode \(String(describing: type), privacy: .public): \(LogSafe.describe(error), privacy: .public)"
            )
            ServerLog.http.debug(
                "Body was: \(String(data: data.prefix(2_000), encoding: .utf8) ?? "<not text>", privacy: .private)"
            )
            // The shape, not Swift's description of it: this detail is logged
            // in the clear wherever the error goes (`ServerError.description`),
            // and a `DecodingError`'s debug description can quote the body.
            throw ServerError.decoding(detail: LogSafe.describe(error))
        }
    }

    nonisolated static func tailnetNotAnswering(host: String) -> String {
        CoreStrings.text("\(host) didn't respond. It's a Tailscale address, so check that Tailscale is connected on this device.")
    }

    /// Maps `URLError` onto something a user can act on.
    ///
    /// - Parameter pinned: whether the listener pinned this server's
    ///   certificate. A pinned certificate is accepted whatever the system
    ///   thinks of it, so a certificate failure on a pinned server means the
    ///   one presented is not the one pinned: renewed, replaced, or
    ///   intercepted. That is `certificateChanged`, which says so, rather than
    ///   the first-meeting `untrustedCertificate`.
    nonisolated static func translate(_ error: Error, host: String, pinned: Bool = false) -> ServerError {
        if error is CancellationError { return .cancelled }
        guard let urlError = error as? URLError else {
            return .network(detail: error.localizedDescription)
        }

        // A Tailscale address answers only while Tailscale is connected on
        // the phone, and a tailnet's names do not resolve without it: "check
        // the address for typos" and "if it's on your home network" both
        // sent its owner the wrong way. Said as something to check, since the
        // app cannot see whether it is on (1.4). Not for a refused
        // connection: that reached the machine. **Asked before the switch**:
        // a `where` after several patterns guards only the last of them, and
        // the first draft told every listener whose server timed out to
        // check Tailscale (`aSilentTailscaleAddressSaysSo` caught it).
        let silent: Set<URLError.Code> = [.cannotFindHost, .timedOut, .notConnectedToInternet, .dnsLookupFailed, .networkConnectionLost]
        if silent.contains(urlError.code), AddressScope(host: host) == .tailnet {
            return .network(detail: Self.tailnetNotAnswering(host: host))
        }

        switch urlError.code {
        case .cancelled:
            return .cancelled
        case .serverCertificateUntrusted,
             .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid:
            return pinned ? .certificateChanged(host: host) : .untrustedCertificate(host: host)
        case .secureConnectionFailed:
            return .untrustedCertificate(host: host)
        case .cannotFindHost:
            return .network(detail: CoreStrings.text("Couldn't find \(host). Check the address for typos."))
        case .cannotConnectToHost:
            return .network(detail: CoreStrings.text("\(host) refused the connection. Check the port, and that the server is running."))
        case .timedOut:
            return .network(detail: CoreStrings.text("\(host) didn't respond in time. If it's on your home network, check you're connected to it."))
        case .notConnectedToInternet:
            // Do not assert the device is offline. iOS reports -1009 with a
            // satisfied network path when a connection is refused early, so the
            // observed message claimed "this device isn't on a network" while the
            // phone was on good Wi-Fi. Describe the symptom, not a guessed cause.
            return .network(detail: CoreStrings.text("Couldn't reach \(host). Check the address, and that the server is running and reachable from this network."))
        case .appTransportSecurityRequiresSecureConnection:
            // It said "connect over your local network", to listeners who
            // already were: iOS refuses plain HTTP to `.lan`, `.home.arpa`,
            // `.internal` and Tailscale's addresses too. See `PlaintextPolicy`.
            return .network(detail: PlaintextPolicy.refusalText(host: host))
        default:
            return .network(detail: urlError.localizedDescription)
        }
    }
}
