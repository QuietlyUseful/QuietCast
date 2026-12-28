import Foundation

/// Cover bytes, fetched once, kept between launches: the platform-neutral half
/// of what was iOS's `ArtworkCache`, moved here so Android's covers follow the
/// same rules (phase 4). Each app keeps only its own decoding and its own
/// memory cache of decoded images: `ArtworkCache` on iOS, `Covers` on Android.
///
/// Through `PinnedURLSession.data(from:)`, which signs the unsigned cover URL
/// for this one request and honours the listener's pin. Only a picture is
/// kept, named by a hash of its URL with every credential taken out.
public actor ArtworkStore {
    public static let shared = ArtworkStore()

    private let maxCachedObjectBytes = 8 * 1024 * 1024

    /// Where fetched covers are kept between launches.
    ///
    /// Injectable for the same reason `LibraryCache`'s is: a test that writes
    /// into the real caches directory leaves its leftovers on the simulator,
    /// and two tests sharing one directory are two tests that can only be run
    /// in one order.
    private let directory: URL

    /// How cover bytes are fetched. Replaced only by tests.
    ///
    /// A seam for the same reason `NowPlayingPresenter.fetchArtworkData` is
    /// one. What is worth testing here is **how many of these run at once**,
    /// and what happens to one that nobody is waiting for any more — neither of
    /// which can be staged through a real session, and both of which are the
    /// whole point of the machinery below.
    private let fetchData: @Sendable (URL) async throws -> (Data, URLResponse)

    public init(
        directory: URL? = nil,
        fetchData: @escaping @Sendable (URL) async throws -> (Data, URLResponse) = {
            // Pinned, not `.shared`. See `PinnedHosts` — without this, a user
            // running a self-signed server sees no cover art at all. And
            // through `data(from:)`, which signs the unsigned cover URL for
            // this one request.
            try await PinnedURLSession.data(from: $0)
        }
    ) {
        self.directory = directory ?? Self.defaultDirectory
        self.fetchData = fetchData
        if directory == nil { Self.removeLegacyDirectory() }
    }


    /// One fetch, and how many callers still want it.
    ///
    /// **Reference-counted, because these are unstructured tasks that nothing
    /// could previously stop.** `ArtworkImage` loads inside `.task(id: url)`,
    /// so SwiftUI cancels the *caller* the moment a cell scrolls off — but
    /// cancelling the caller of `await task.value` does not cancel an
    /// unstructured task, and `value` does not return early either. So every
    /// cover a fast scroll went past ran its fetch through to completion,
    /// holding its whole response in memory, with nothing bounding how many
    /// were doing that at once.
    ///
    /// A count rather than a flag: the same cover is legitimately wanted by
    /// several views at once — every track of a compilation, the mini player
    /// over a list showing the same album — and stopping the shared fetch
    /// because one of them went away would blank the cover for the ones that
    /// stayed.
    private struct Fetch {
        /// Tells this fetch apart from a later one for the same key, so a
        /// cancellation that arrives after the entry was replaced cannot stop
        /// the replacement.
        let id: Int
        let task: Task<Data, Error>
        var waiters: Int
        var cancelledWaiters: Int
    }

    /// Fetches in flight, so a grid scrolling past twelve cells of the same
    /// album asks the server once rather than twelve times. Actors suspend at
    /// every `await`, so without this each caller arrived, found nothing cached,
    /// and started its own download.
    private var inFlight: [String: Fetch] = [:]
    private var nextFetchID = 0

    /// How many covers may be **on the network** at once.
    ///
    /// `httpMaximumConnectionsPerHost` is not this limit and cannot be made to
    /// be: it caps *connections*, and HTTP/2 and HTTP/3 multiplex many requests
    /// onto one — which is what a self-hosted server behind any modern reverse
    /// proxy speaks. So an ungated grid put every cover it scrolled past on the
    /// wire simultaneously, each holding its response until it finished.
    ///
    /// Six is what HTTP/1.1 would have allowed anyway, so this costs a plain
    /// server nothing and bounds the modern one.
    public static let maximumConcurrentFetches = 6
    private var activeFetches = 0
    /// Fetches waiting for a slot, oldest first.
    private var fetchWaiters: [CheckedContinuation<Void, Never>] = []

    /// Covers asked for since launch: each cache key, and which picture it
    /// is whatever size it was asked for at. What `forget(like:)` finds a
    /// cover's other sizes by; a file's name is a hash and says nothing.
    private var seen: [String: String] = [:]

    /// Posted when covers are forgotten, with their cache keys under
    /// `forgottenKeys`, so whatever holds a decoded copy can drop it too.
    public static let didForgetCovers = Notification.Name("QuietCast.ArtworkStore.didForgetCovers")
    public static let forgottenKeys = "keys"

    /// A cover's URL with its credentials and its size taken out: the same
    /// for the 300 pixel tile and the 420 pixel header of one picture.
    public static func coverIdentity(of url: URL) -> String {
        let redacted = CredentialRedaction.redacting(url)
        guard var parts = URLComponents(url: redacted, resolvingAgainstBaseURL: false) else {
            return redacted.absoluteString
        }
        let sizes: Set<String> = ["size", "width", "height"]
        let kept = (parts.queryItems ?? []).filter { !sizes.contains($0.name) }
        parts.queryItems = kept.isEmpty ? nil : kept
        return parts.string ?? redacted.absoluteString
    }

    /// Forgets the picture behind `url`, at every size it has been asked for
    /// since launch, so the next reader fetches it again.
    ///
    /// **For a cover whose picture changes under one name.** Navidrome makes
    /// a playlist's cover from its songs and, measured on 0.66 on
    /// 2026-12-27, goes on calling it `pl-<id>` after songs are added: the
    /// name a new, empty playlist's blank disc was fetched and kept under.
    /// Keyed by URL, this cache drew the blank disc for good.
    @discardableResult
    public func forget(like url: URL) -> Set<String> {
        guard !url.isFileURL else { return [] }
        let identity = Self.coverIdentity(of: url)
        var keys: Set<String> = [Self.cacheKey(for: url)]
        for (key, known) in seen where known == identity { keys.insert(key) }
        for key in keys {
            try? FileManager.default.removeItem(at: diskURL(forKey: key))
        }
        NotificationCenter.default.post(
            name: Self.didForgetCovers,
            object: self,
            userInfo: [Self.forgottenKeys: keys]
        )
        return keys
    }

    public func data(for url: URL) async throws -> Data {
        let key = Self.cacheKey(for: url)
        if !url.isFileURL, seen[key] == nil { seen[key] = Self.coverIdentity(of: url) }

        let fetch = join(key: key, url: url)
        let fetchID = fetch.id
        defer { leave(key: key, fetchID: fetchID) }

        return try await withTaskCancellationHandler {
            try await fetch.task.value
        } onCancel: {
            // A hop, not a direct call: `onCancel` runs on whichever thread did
            // the cancelling and cannot touch this actor synchronously. One
            // task per cell that scrolled away, against one network fetch each.
            Task { await self.waiterCancelled(key: key, fetchID: fetchID) }
        }
    }

    /// How many callers are waiting on the fetch for `url`, and how many
    /// fetches exist at all.
    ///
    /// For the tests, which would otherwise have to time a join and hope. A
    /// concurrency test that guesses when the work it is measuring has actually
    /// started is a test that passes on a fast machine — §7's "a test that
    /// decides for itself the very ordering the bug is about proves nothing".
    public func waiterCount(for url: URL) -> Int {
        inFlight[Self.cacheKey(for: url)]?.waiters ?? 0
    }

    public var inFlightCount: Int { inFlight.count }

    /// Whether the fetch for `url` has been cancelled, for the same tests.
    public func fetchIsCancelled(for url: URL) -> Bool? {
        inFlight[Self.cacheKey(for: url)]?.task.isCancelled
    }

    /// Joins the fetch already running for `key`, or starts one.
    private func join(key: String, url: URL) -> Fetch {
        // **Not one that has been cancelled** (pre-submission hardening CC10).
        // Every waiter gone cancels the fetch, but one still waiting for a slot
        // stays here until it gets one, and a cell scrolled back into view
        // joined it and was handed its `CancellationError`: a blank cover, and
        // nil in the car. A cancelled fetch is replaced; its own `leave` and
        // `waiterCancelled` match on its id, so they cannot touch this one.
        if var existing = inFlight[key], !existing.task.isCancelled {
            existing.waiters += 1
            inFlight[key] = existing
            return existing
        }
        nextFetchID += 1
        let started = Fetch(
            id: nextFetchID,
            task: Task { try await self.fetch(key: key, from: url) },
            waiters: 1,
            cancelledWaiters: 0
        )
        inFlight[key] = started
        return started
    }

    /// One caller is done with a fetch — with data, or with an error.
    private func leave(key: String, fetchID: Int) {
        guard var entry = inFlight[key], entry.id == fetchID else { return }
        entry.waiters -= 1
        if entry.waiters <= 0 {
            inFlight[key] = nil
        } else {
            inFlight[key] = entry
        }
    }

    /// One caller has been cancelled. The fetch itself stops only once *every*
    /// caller has gone — see `Fetch`.
    private func waiterCancelled(key: String, fetchID: Int) {
        guard var entry = inFlight[key], entry.id == fetchID else { return }
        entry.cancelledWaiters += 1
        inFlight[key] = entry
        guard entry.cancelledWaiters >= entry.waiters else { return }
        entry.task.cancel()
    }

    private func acquireFetchSlot() async {
        guard activeFetches >= Self.maximumConcurrentFetches else {
            activeFetches += 1
            return
        }
        await withCheckedContinuation { continuation in
            fetchWaiters.append(continuation)
        }
        // Resumed by `releaseFetchSlot`, which hands its slot straight over
        // rather than freeing it — so `activeFetches` is already correct and
        // must not be incremented again here.
    }

    private func releaseFetchSlot() {
        if fetchWaiters.isEmpty {
            activeFetches -= 1
        } else {
            fetchWaiters.removeFirst().resume()
        }
    }

    /// The disk-then-network read behind one cache key.
    private func fetch(key: String, from url: URL) async throws -> Data {
        // A downloaded cover is already a file on this device, kept beside the
        // audio it belongs to by `DownloadStore.saveArtwork`. Copying it into
        // this cache would store every downloaded cover twice — in a
        // *purgeable* directory, which is the failure this whole path was
        // changed to avoid — and put a network-shaped slot wait in front of a
        // local read.
        if url.isFileURL {
            let data = try Data(contentsOf: url)
            guard !data.isEmpty else { throw URLError(.zeroByteResource) }
            return data
        }

        let diskURL = diskURL(forKey: key)
        if let cached = try? Data(contentsOf: diskURL), !cached.isEmpty {
            guard cached.count <= maxCachedObjectBytes else {
                try? FileManager.default.removeItem(at: diskURL)
                throw URLError(.dataLengthExceedsMaximum)
            }
            // A file written before the check below was here, discarded so
            // the cover can be fetched properly rather than drawn as nothing.
            if ArtworkData.looksLikeAnImage(cached) { return cached }
            try? FileManager.default.removeItem(at: diskURL)
        }

        // The disk hit above deliberately takes no slot. It is local, and making
        // an already-cached cover queue behind six downloads is the opposite of
        // what the cache exists for.
        try Task.checkCancellation()
        await acquireFetchSlot()
        defer { releaseFetchSlot() }
        // Again after the wait: a slot can be several seconds coming, and by
        // then every view that wanted this may have gone.
        try Task.checkCancellation()

        let (data, response) = try await fetchData(url)
        if let httpResponse = response as? HTTPURLResponse, !(200..<300).contains(httpResponse.statusCode) {
            throw URLError(.badServerResponse)
        }
        guard data.count <= maxCachedObjectBytes else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        // **Only a picture is kept.** Navidrome refuses a cover with HTTP 200
        // and a Subsonic error envelope, which is what an unsigned request
        // gets: a cover asked for before its server has connected, from a
        // saved queue on Home at launch. Written to disk it was drawn as
        // nothing, and since §3.73 a cover's file name no longer changes with
        // the salt, so it would have been drawn as nothing for good, where
        // before it was merely never found again.
        guard ArtworkData.looksLikeAnImage(data) else {
            throw URLError(.cannotDecodeContentData)
        }
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        try? data.write(to: diskURL, options: [.atomic])
        return data
    }


    /// A cover's name in the cache: a SHA-256 of its URL with every credential
    /// taken out.
    ///
    /// **It was the base64 of the whole URL**, and base64 is an encoding, not a
    /// hash: every file in the directory was named for a signed URL that read
    /// straight back out of the name, Navidrome's salted token and salt or
    /// Audiobookshelf's token (§3.73). Redacting first is also what makes the
    /// cache work for Navidrome at all: a fresh salt per resolution gave the
    /// same cover a different name every time it was asked for, so it never
    /// hit, and filled the directory with copies.
    public static func cacheKey(for url: URL) -> String {
        Hashing.hex(Hashing.sha256(Data(CredentialRedaction.redacting(url).absoluteString.utf8)))
    }

    /// Not `QuietCastArtwork`, where earlier builds' credential-named files
    /// are. That directory is deleted rather than migrated: it is a cache.
    private static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "QuietCastCovers", directoryHint: .isDirectory)
    }

    /// Deletes the directory earlier builds named every cover in by its signed
    /// URL. A file name outlives anything done to the file, so the only way to
    /// stop it naming a credential is to delete it.
    ///
    /// The `http` to `https` rewrite that used to sit beside this went too. It
    /// came from the RSS app, whose covers were on publishers' servers; every
    /// cover now comes from the listener's own server, by the scheme they gave
    /// it, and rewriting a LAN server's `http://` meant a TLS handshake with a
    /// port that does not speak TLS. No cover in the app could load.
    private static func removeLegacyDirectory() {
        let legacy = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "QuietCastArtwork", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: legacy.path(percentEncoded: false)) else { return }
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: legacy)
        }
    }

    private func diskURL(forKey key: String) -> URL {
        directory.appending(path: "\(key).image")
    }
}
