import Foundation

/// The certificate pins the user has recorded, by host.
///
/// `ServerHTTPClient` builds a session per server and knows that server's pin.
/// **Cover art does not go through it.** Three places fetch an image straight
/// from a URL the adapter handed them — the lock screen and CarPlay
/// (`NowPlayingPresenter`), the Watch payload
/// (`PhoneWatchConnectivityCoordinator`) and the in-app image cache
/// (`ArtworkCache`) — and all three used `URLSession.shared`, which has no
/// delegate and therefore performs default validation only.
///
/// For anyone running a home server behind a **self-signed certificate they
/// pinned in this app** — a case QuietCast explicitly supports, and one of the
/// commonest ways a self-hosted server is set up — that means every one of
/// those requests fails and no cover art appears anywhere. It is not a security
/// hole (default validation is the stricter option), it is a feature that
/// silently does not work for the audience most likely to need it.
///
/// This is the shared registry those three consult, kept current by
/// `ServerStore`. The background download session and the pinned stream
/// loader consult it too.
public final class PinnedHosts: @unchecked Sendable {
    /// Seeded from the saved server list, so it knows every pin from the
    /// moment anything first asks.
    ///
    /// **A background relaunch reaches the download session before anything
    /// has had a chance to publish.** iOS relaunches the app to answer a
    /// download's TLS challenge as well as to deliver finished transfers, and
    /// the session's delegate answers from here. `ServerStore` publishing pins
    /// in its initialiser was only first because `AppServices.init` happens to
    /// list its parameters in that order.
    public static let shared = PinnedHosts(savedIn: PlatformDefaults.standard)

    private let lock = NSLock()
    private var fingerprints: [PinScope: String] = [:]

    init() {}

    /// Starts from the pins saved with the server list in `defaults`.
    init(savedIn defaults: any KeyValueStore) {
        fingerprints = Self.pins(for: ServerStore.savedDescriptors(in: defaults))
    }

    /// Every pin the descriptors record, by host and port.
    static func pins(for descriptors: [ServerDescriptor]) -> [PinScope: String] {
        var pins: [PinScope: String] = [:]
        // Both of a server's addresses, each with its own.
        for descriptor in descriptors {
            pins.merge(descriptor.pins) { _, new in new }
        }
        return pins
    }

    /// Replaces the whole set. Called whenever the configured servers change,
    /// so a pin removed in Settings stops being honoured immediately rather
    /// than at the next launch.
    ///
    /// Keyed by `PinScope`, the host in lower case and the port. A host is not
    /// case sensitive, `URL.host()` keeps whatever case was typed, and a pin
    /// filed under `Music.Example.com` was never found for a challenge naming
    /// `music.example.com`: the server's covers simply did not load.
    public func update(_ fingerprints: [PinScope: String]) {
        lock.lock()
        defer { lock.unlock() }
        self.fingerprints = fingerprints
    }

    public func fingerprint(for scope: PinScope) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return fingerprints[scope]
    }

    /// The pin for the server `url` is on, if the listener recorded one.
    func fingerprint(for url: URL) -> String? {
        PinScope(url: url).flatMap(fingerprint(for:))
    }
}

/// The transport that honours the user's pins, for fetches that do not belong
/// to one server's client. **Fetch through `data(from:)`, never through
/// `shared` directly**: that is where a URL is signed, and where its signature
/// is taken back out of anything that fails.
///
/// Ephemeral, with no URL cache at all. It was `.default`, which writes every
/// response and the request that fetched it into the shared `Cache.db`: a
/// signed cover URL in its key column, an `Authorization` header in its blob,
/// read back off the developer's own simulators by the hundred (§3.73).
/// Covers are cached by `ArtworkCache`, under a name that is a digest of the
/// URL with its credentials taken out, and a download keeps its own copy, so
/// there is nothing a second cache was adding.
public enum PinnedURLSession {
    /// Cross-host redirects allowed, because a cover may be served from
    /// elsewhere; what the request carried comes off first
    /// (`RedirectPolicy.stripped`). The pin is looked up per request, from
    /// whichever server the address is on.
    static var policy: HTTPTransportPolicy {
        HTTPTransportPolicy(
            pin: { scope in PinnedHosts.shared.fingerprint(for: scope) },
            allowsCrossHostRedirects: true,
            // A cover is a few hundred kilobytes and should arrive in
            // seconds. Left to the defaults, a request idle for under a
            // minute at a time could run for seven days, so a server dripping
            // a byte every fifty seconds held a fetch slot for a week
            // (pre-submission hardening TR1).
            requestTimeout: 20,
            resourceTimeout: 60
        )
    }

    /// Made on first use, which on Android is after the bridge has installed
    /// its transport (`PlatformHTTP.install`, from `Application.onCreate`).
    static let shared: any HTTPTransport = HTTPTransports.make(policy)

    /// Fetches `url`, signed by whichever of the listener's servers it is on.
    ///
    /// The one place an artwork URL acquires a credential, and only for the
    /// request in hand: the URLs the app passes around are unsigned
    /// (`MediaServer.artworkURL(for:size:)`), so nothing that keeps one, a
    /// download record, a saved queue, a cache's file name, can keep a
    /// credential by accident. A URL on no server of the listener's goes as it
    /// is.
    ///
    /// **A file URL, which a downloaded cover is, is read from disk here**,
    /// under the same cap: Apple's `URLSession` loads one and Android's does
    /// not, and the car draws a downloaded album's cover from exactly that.
    ///
    /// A thrown `URLError` is redacted on the way out, because its description
    /// is the request's whole URL and that is now the signed one.
    public static func data(from url: URL) async throws -> (Data, URLResponse) {
        if url.isFileURL { return try file(url, limit: maximumBytes) }
        let request = await SigningServers.shared.request(for: url)
        do {
            // **`data(for:)` buffered whatever came**, and every cover the app
            // draws comes through here: the in-app cache, the lock screen, the
            // Watch and a download's cover. A broken or hostile server
            // answering one with an endless body had the app killed for
            // memory, and again at the next cover (forensic audit H3).
            return try await shared.data(for: request, limit: maximumBytes)
        } catch {
            throw CredentialRedaction.redacting(error)
        }
    }

    /// Whether the server refuses `url` as it stands, credential included.
    ///
    /// Two bytes are asked for. A server that ignores the range and sends the
    /// whole file is cut off at the limit, which throws, and is an answer: it
    /// was not refusing. So is no answer at all, since nothing can be signed
    /// afresh without one.
    static func refuses(_ url: URL) async -> Bool {
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        guard let (_, response) = try? await shared.data(for: request, limit: 4096) else { return false }
        return [401, 403].contains((response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// The most a cover may be. Covers are asked for at 600 pixels, a few
    /// hundred kilobytes; a server that ignores the size and sends the
    /// original is still nowhere near this.
    static let maximumBytes = 16 * 1024 * 1024

    static func file(_ url: URL, limit: Int) throws -> (Data, URLResponse) {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        let data = try Data(contentsOf: url)
        return (data, URLResponse(url: url, mimeType: nil, expectedContentLength: data.count, textEncodingName: nil))
    }
}

/// The listener's live servers, so a URL can be signed by the one it is on at
/// the moment it is fetched, and by no other.
///
/// Kept current by `ServerStore`, like `PinnedHosts`, and for the same reason:
/// the three things that fetch covers outside a server's own client are in
/// Core, on other actors, and should not have to know `ServerStore` exists.
public final class SigningServers: @unchecked Sendable {
    public static let shared = SigningServers()

    private let lock = NSLock()
    private var servers: [any MediaServer] = []

    init() {}

    /// Replaces the whole set, so a removed server stops signing at once.
    func update(_ servers: [any MediaServer]) {
        lock.lock()
        defer { lock.unlock() }
        self.servers = servers
    }

    /// `url` as the request to send: signed by the server it is on, if any,
    /// and sent to whichever of that server's addresses is in use.
    ///
    /// **Moved even when there is nothing to sign.** A cover's address is
    /// kept in cached pages, saved queues and download records, so it names
    /// the address the server had when it was first seen: one written at
    /// home has to be fetched from the other once the listener has left
    /// (`ServerRoute.rebased`).
    func request(for url: URL) async -> URLRequest {
        guard let owner = owner(of: url) else { return URLRequest(url: url) }
        let moved = owner.route.rebased(url) ?? url
        return await owner.signedRequest(for: moved) ?? URLRequest(url: moved)
    }

    /// `url` at the address its server is using now, or as it is.
    public func current(_ url: URL) -> URL {
        owner(of: url)?.route.rebased(url) ?? url
    }

    /// The server whose address `url` is under, the longest match winning.
    ///
    /// Longest, because two servers can share a host: Navidrome at
    /// `https://home.example` and Audiobookshelf at `https://home.example/abs`
    /// both contain a URL under `/abs`, and it is only the second's.
    ///
    /// Under **any** of a server's addresses, not only the one in use: see
    /// `request(for:)`.
    func owner(of url: URL) -> (any MediaServer)? {
        lock.lock()
        defer { lock.unlock() }
        return servers
            .compactMap { server in server.route.depth(containing: url).map { (server, $0) } }
            .max { $0.1 < $1.1 }?
            .0
    }
}
