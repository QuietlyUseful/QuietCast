import Foundation

/// What a credential looks like inside a URL, and the one place it is taken out.
///
/// **Credentials live in the Keychain, in the memory of the server they belong
/// to, and on the request on its way to that server. Nowhere else.** That is
/// what `docs/quietcast-privacy.md` says, and on 2026-10-03 it was untrue in
/// five places at once, all the same shape: a URL an adapter had signed, kept
/// after the request it was signed for. The download records, the saved queue,
/// the artwork cache's file names, the system's URL cache, and one public log
/// line (state-of-the-app §3.73).
///
/// So a URL handed around the app is never signed. The adapter that owns it
/// signs it at the moment it is fetched (`MediaServer.signedRequest(for:)`,
/// reached through `PinnedURLSession.data(from:)`), and anything that writes a
/// URL down passes it through `redacting(_:)` first, so a URL signed by an
/// older build, or by a path nobody has thought of yet, is cleaned on its way
/// to disk rather than trusted not to arrive.
///
/// The stream URLs `AVPlayer` is given are the one exception: it has no way to
/// send a header, so they carry their credential in the query, in memory, for
/// as long as the item plays. Nothing writes one down.
public enum CredentialRedaction {

    /// Query items that authenticate rather than describe.
    ///
    /// Subsonic's salted token (`u`, `t`, `s`) and its plain form (`p`),
    /// OpenSubsonic's `apiKey`, and Audiobookshelf's `token`. `t` and `s`
    /// together are worth more than they look: MD5 is fast, so an observed pair
    /// is an offline guess at the password, and Navidrome accepts the same pair
    /// again for as long as the password stands.
    public static let queryNames: Set<String> = ["u", "p", "t", "s", "apiKey", "token"]

    /// Whether a URL carries a credential: in its query, or as `user:password@`.
    public static func carriesCredentials(_ url: URL) -> Bool {
        guard !url.isFileURL else { return false }
        if url.user(percentEncoded: true) != nil || url.password(percentEncoded: true) != nil { return true }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQueryItems ?? []
        return items.contains { queryNames.contains($0.name) }
    }

    /// The same URL with every credential taken out.
    ///
    /// Everything else is left exactly as it was, encoding included: a cover's
    /// `id`, `size` and `width` are what make it that cover, and the artwork
    /// cache's key is derived from what this returns.
    public static func redacting(_ url: URL) -> URL {
        guard carriesCredentials(url),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return url }
        components.user = nil
        components.password = nil
        if let items = components.percentEncodedQueryItems {
            let kept = items.filter { !queryNames.contains($0.name) }
            components.percentEncodedQueryItems = kept.isEmpty ? nil : kept
        }
        return components.url ?? url
    }

    /// An error with any URL inside it redacted.
    ///
    /// A `URLError`'s description is its whole failing URL, query and all, so
    /// `String(describing:)` of one thrown by a signed request is the
    /// credential. `AudioSessionManager` logged exactly that as `.public`
    /// whenever a lock-screen cover failed to load: the ordinary case when a
    /// car connects before the network is up. The code is kept, because
    /// callers read it (`.cancelled` above all); everything else in `userInfo`
    /// goes, the underlying error included, since it names the URL again.
    public static func redacting(_ error: any Error) -> any Error {
        guard let urlError = error as? URLError else { return error }
        guard let failing = urlError.failingURL else { return URLError(urlError.code) }
        return URLError(urlError.code, userInfo: [NSURLErrorFailingURLErrorKey: redacting(failing)])
    }
}

/// Whether a URL is on a given server: the same scheme, host and port, and
/// inside its path.
///
/// What decides where a credential may be sent. A host alone is not enough:
/// `https://home.example` and `https://home.example/abs` can be two different
/// servers, and the first must not be handed the second's covers.
enum ServerOrigin {
    static func contains(_ url: URL, base: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == base.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host()?.lowercased(), host == base.host()?.lowercased(),
              effectivePort(url) == effectivePort(base),
              url.user(percentEncoded: true) == nil, url.password(percentEncoded: true) == nil
        else { return false }
        // A path that climbs is not inside anything (pre-submission hardening
        // TR2): `/abs/../rest/x` starts with `/abs/` as text and names
        // `/rest/x`, which may be another server on the same host, once
        // anything between here and there tidies the dots away.
        guard !hasDotSegments(url) else { return false }
        var basePath = base.path(percentEncoded: true)
        while basePath.hasSuffix("/") { basePath.removeLast() }
        guard !basePath.isEmpty else { return true }
        let path = url.path(percentEncoded: true)
        return path == basePath || path.hasPrefix(basePath + "/")
    }

    /// `url`, which is under `base`, as the same thing under `other`: scheme,
    /// host, port and the base's own path exchanged, and everything after
    /// kept, the query with it. `nil` if `url` is not under `base`.
    ///
    /// For a server with two addresses (`ServerRoute.rebased`). The query is
    /// kept because it is the request: a Subsonic stream's is its whole
    /// sign-in, and it belongs to the server, not to the address it was
    /// first written for.
    static func rebase(_ url: URL, from base: URL, to other: URL) -> URL? {
        guard contains(url, base: base),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let target = URLComponents(url: other, resolvingAgainstBaseURL: false)
        else { return nil }
        var basePath = base.path(percentEncoded: true)
        while basePath.hasSuffix("/") { basePath.removeLast() }
        var otherPath = target.percentEncodedPath
        while otherPath.hasSuffix("/") { otherPath.removeLast() }
        components.scheme = target.scheme
        components.percentEncodedHost = target.percentEncodedHost
        components.port = target.port
        components.percentEncodedPath = otherPath + String(components.percentEncodedPath.dropFirst(basePath.count))
        return components.url
    }

    /// Whether a URL's path has a `.` or `..` segment, or a slash hidden in a
    /// segment, however it is encoded.
    static func hasDotSegments(_ url: URL) -> Bool {
        hasDotSegments(path: url.path(percentEncoded: true))
    }

    static func hasDotSegments(path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: false).contains { segment in
            let decoded = segment.removingPercentEncoding ?? String(segment)
            return decoded == "." || decoded == ".." || decoded.contains("/") || decoded.contains("\\")
        }
    }

    static func effectivePort(_ url: URL) -> Int? {
        url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
    }

    /// The scheme, host and port, for comparing two URLs' origins.
    static func origin(of url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return nil }
        return "\(scheme)://\(host):\(effectivePort(url) ?? 0)"
    }
}

/// What earlier builds left in the system's shared HTTP stores.
///
/// Every session this app made was `.default`, which means the shared
/// `URLCache` and the shared cookie jar. The cache kept signed URLs and request
/// headers in `Library/Caches/<bundle id>/Cache.db`; the jar kept
/// Audiobookshelf's 30-day `refresh_token`, which `/login` sets as a cookie
/// even when the tokens are asked for in the body. Neither is used any more,
/// and nothing in this app has any other use for them.
public enum LegacyHTTPState {

    /// Set once the shared cache's files have been deleted.
    static let filesDeletedKey = "quietcast.legacyHTTPState.filesDeleted"

    /// Empties both, every launch, and deletes the cache's files once.
    ///
    /// Through the API every launch, which is cheap when there is nothing
    /// there and covers anything a system framework or a background session
    /// left. The cookie jar is a flat file the API rewrites whole, so that is
    /// the end of the refresh token. `Cache.db` is SQLite, where a deleted row
    /// lives on in the free pages until something overwrites them, readable by
    /// anything that opens the file itself; so the files go too, once.
    ///
    /// **The files go first, and only while nothing in this process has them
    /// open.** The first version emptied the cache through the API, which
    /// opens the database, and then deleted it from under itself; SQLite
    /// noticed, logged "BUG IN CLIENT OF libsqlite3.dylib: database integrity
    /// compromised by API violation: vnode unlinked while in use" and
    /// invalidated the descriptors (the developer's phone, 2026-10-04).
    /// Nothing reads that cache, so nothing broke, but it is a misuse of an
    /// API and it says so in every log. Now nothing here opens it before the
    /// files are gone, and if something else already has, they are left for a
    /// launch where nothing has.
    ///
    /// - Parameters:
    ///   - cachesDirectory: where the shared cache keeps its files,
    ///     `Library/Caches/<bundle id>`. A parameter for the tests.
    ///   - urlCache: the cache to empty, `URLCache.shared` but for a test,
    ///     which must not race the rest of the suite over the shared one.
    public static func purge(
        defaults: any KeyValueStore = PlatformDefaults.standard,
        cachesDirectory: URL? = nil,
        urlCache: URLCache = .shared
    ) {
        deleteFilesOnce(defaults: defaults, directory: cachesDirectory ?? sharedCacheDirectory)
        urlCache.removeAllCachedResponses()
        HTTPCookieStorage.shared.removeCookies(since: .distantPast)
    }

    /// The purge, **at most once in a process, and finished before this
    /// returns** (1.4, the fresh-install finding FI4).
    ///
    /// It ran on the main thread at every launch, in `AppServices.init`:
    /// file deletes, a cache emptied and a cookie file rewritten before the
    /// first frame. It is started off the main thread there now, and what
    /// makes that safe is here and not in the timing. Whoever is first runs
    /// the purge; anyone who calls while it runs waits for it to finish;
    /// anyone after that returns at once. So nothing that calls this first
    /// can act before the shared jar and cache are empty, whichever thread
    /// got there first and however slowly.
    ///
    /// **Who must call it:** anything that can read the system's shared
    /// cookie jar or URL cache. Every session this app makes is ephemeral
    /// with no cache, or refuses cookies, and cannot. One thing can: a
    /// stream played by AVFoundation's own networking, `AVURLAsset(url:)`
    /// for a remote address (`PinnedStream.playerItem`), which reads the
    /// default jar for the address, where an old build's refresh-token
    /// cookie would ride along.
    public static func ensurePurged() {
        processGate.run { purge() }
    }

    static let processGate = OnceGate()

    /// Runs one piece of work once, and makes every other caller wait for
    /// it. A lock held across the work, which is the whole point: a flag
    /// set before the work finished would let the second caller past it.
    final class OnceGate: @unchecked Sendable {
        private let lock = NSLock()
        private var isDone = false

        func run(_ work: () -> Void) {
            lock.lock()
            defer { lock.unlock() }
            guard !isDone else { return }
            work()
            isDone = true
        }
    }

    private static func deleteFilesOnce(defaults: any KeyValueStore, directory: URL?) {
        guard !defaults.bool(forKey: filesDeletedKey), let directory else { return }
        let database = ["Cache.db", "Cache.db-wal", "Cache.db-shm"].map { directory.appending(path: $0) }
        if isOpenInThisProcess(database) {
            ServerLog.connection.info("The shared URL cache is open; its files are left for the next launch")
            return
        }
        var deleted = 0
        for url in database + [directory.appending(path: "fsCachedData")] {
            if (try? FileManager.default.removeItem(at: url)) != nil { deleted += 1 }
        }
        defaults.set(true, forKey: filesDeletedKey)
        ServerLog.connection.info(
            "Deleted \(deleted, privacy: .public) file(s) of the shared URL cache earlier builds wrote"
        )
    }

    /// Whether any of `files` is open in this process: `PlatformFiles`.
    static func isOpenInThisProcess(_ files: [URL]) -> Bool {
        PlatformFiles.isOpenInThisProcess(files)
    }

    private static var sharedCacheDirectory: URL? {
        guard let bundle = Bundle.main.bundleIdentifier,
              let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return nil }
        return caches.appending(path: bundle, directoryHint: .isDirectory)
    }
}
