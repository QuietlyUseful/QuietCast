import CryptoKit
import Foundation
import SwiftUI
import ImageIO
import QuietCastCore

actor ArtworkCache {
    static let shared = ArtworkCache()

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

    init(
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

    #if canImport(UIKit)
    /// Decoded images, keyed by URL *and* the size they were decoded at.
    ///
    /// This used to cache the compressed bytes and downsample again on every
    /// appearance — so scrolling a library back over covers it had already
    /// fetched still paid for a JPEG decode per cell, on the main thread's
    /// critical path for that frame. A 420px thumbnail is under a megabyte
    /// decoded; the decode is the expensive half.
    ///
    /// `NSCache` rather than a dictionary and an LRU list of our own, because it
    /// evicts under memory pressure. Artwork is the largest thing this app holds
    /// that it can always fetch again, so it is exactly what should go first
    /// when the system asks — and a hand-rolled cache would instead sit on tens
    /// of megabytes while playback was killed around it.
    private let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()
    #endif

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
    static let maximumConcurrentFetches = 6
    private var activeFetches = 0
    /// Fetches waiting for a slot, oldest first.
    private var fetchWaiters: [CheckedContinuation<Void, Never>] = []

    func data(for url: URL) async throws -> Data {
        let key = Self.cacheKey(for: url)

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
    func waiterCount(for url: URL) -> Int {
        inFlight[Self.cacheKey(for: url)]?.waiters ?? 0
    }

    var inFlightCount: Int { inFlight.count }

    /// Whether the fetch for `url` has been cancelled, for the same tests.
    func fetchIsCancelled(for url: URL) -> Bool? {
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

    #if canImport(UIKit)
    func image(for url: URL, maxPixelSize: CGFloat = 420) async throws -> UIImage {
        let key = Self.imageKey(for: url, maxPixelSize: maxPixelSize)
        if let cached = images.object(forKey: key) {
            return cached
        }

        let data = try await data(for: url)
        // Re-checked after the await: an actor suspends there, so another caller
        // may have decoded the same cover in the meantime.
        if let cached = images.object(forKey: key) {
            return cached
        }

        // The decode is the expensive half, and by here the view that asked may
        // already have gone. Drawing a cover for a cell that scrolled off is
        // work nobody will see.
        try Task.checkCancellation()

        let image = try Self.downsample(data: data, maxPixelSize: maxPixelSize)
        images.setObject(image, forKey: key, cost: Self.decodedBytes(of: image))
        return image
    }

    /// The size a decoded image actually occupies, which is what the cache is
    /// budgeting — not the size of the file it came from.
    private static func decodedBytes(of image: UIImage) -> Int {
        guard let cgImage = image.cgImage else { return 0 }
        return cgImage.bytesPerRow * cgImage.height
    }

    /// Keyed by size as well as URL: the grid asks for 420px and CarPlay for
    /// considerably more, and handing the car a thumbnail meant for a phone cell
    /// would put a soft cover on a dashboard.
    private static func imageKey(for url: URL, maxPixelSize: CGFloat) -> NSString {
        "\(cacheKey(for: url))@\(Int(maxPixelSize))" as NSString
    }
    #endif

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
    static func cacheKey(for url: URL) -> String {
        SHA256.hash(data: Data(CredentialRedaction.redacting(url).absoluteString.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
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

    #if canImport(UIKit)
    private static func downsample(data: Data, maxPixelSize: CGFloat) throws -> UIImage {
        // The one decoder for covers, which also refuses an image claiming
        // more pixels than any cover has (HS7).
        guard let cgImage = CoverDecoding.thumbnail(data, maxPixelSize: max(80, Int(maxPixelSize))) else {
            throw URLError(.cannotDecodeContentData)
        }
        return UIImage(cgImage: cgImage)
    }
    #endif
}

struct ArtworkImage: View {
    let url: URL?
    var cornerRadius: CGFloat = 14
    var maxPixelSize: CGFloat = 420
    var title: String = ""
    /// Shown instead of an initial when there is no title to take one from.
    /// Prefer `QuietArtwork`, which supplies the media kind's symbol.
    var fallbackSymbol: String?
    @State private var image: UIImage?
    /// Which URL `image` actually belongs to. Without it, clearing on every load
    /// blanked already-cached art for a frame, and *not* clearing showed the
    /// previous cell's cover after a grid reused this view.
    @State private var loadedURL: URL?
    @State private var failed = false

    var body: some View {
        ZStack {
            // The placeholder stays mounted underneath rather than being swapped
            // out, so the cover fades onto it instead of the two trading places.
            placeholder(showsInitial: image == nil)
                .opacity(image == nil ? 1 : 0)

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity)
            }
        }
        // Artwork arriving is the most frequent visual change in the app — every
        // shelf, grid and row. Popping in hard is the single loudest tell that
        // this is not a finished product, and the fade costs nothing.
        .animation(.easeOut(duration: 0.28), value: image)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .task(id: url) {
            await load()
        }
        .accessibilityHidden(true)
    }

    private func load() async {
        failed = false
        // Showing the wrong cover is worse than showing none, so anything left
        // over from a different URL goes immediately.
        if loadedURL != url {
            image = nil
            loadedURL = nil
        }
        guard let url else { return }
        do {
            let loaded = try await ArtworkCache.shared.image(for: url, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled else { return }
            image = loaded
            loadedURL = url
        } catch {
            // **A cancelled load is not a cover that failed.** The cache now
            // propagates cancellation rather than running every abandoned fetch
            // to completion, so this path is reached routinely — once per cell
            // that scrolls off, and once more whenever `url` changes, because
            // `.task(id:)` cancels the old load before starting the new one.
            // Clearing here would blank whatever the next load is about to show.
            guard !Task.isCancelled else { return }
            image = nil
            loadedURL = nil
            failed = true
        }
    }

    /// The initial goes once a cover is drawn over it. Invisible under the
    /// cover and hidden from VoiceOver, it was still text to Apple's
    /// accessibility audit, which measured its contrast against the cover and
    /// reported a failed "T" on every Treasure Island in the app.
    private func placeholder(showsInitial: Bool) -> some View {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return ZStack {
            LinearGradient(
                colors: placeholderColours(for: trimmed),
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if !showsInitial {
                EmptyView()
            } else if let initial = trimmed.first {
                Text(String(initial).uppercased())
                    .font(.system(.title2, design: .rounded, weight: .bold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
            } else if let fallbackSymbol {
                Image(systemName: fallbackSymbol)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
    }

    private func placeholderColours(for title: String) -> [Color] {
        guard !title.isEmpty else {
            return [
                Color(.tertiarySystemGroupedBackground),
                Color(.secondarySystemGroupedBackground)
            ]
        }
        // `StableHash`, not `hashValue`: the point of deriving the colour from
        // the title is that a show looks like itself. The standard hash is
        // seeded per process, so the same show came back a different colour
        // every launch. (It also avoids `abs` trapping on `Int.min`.)
        let hash = StableHash.of(title)
        let hueA = Double(hash % 360) / 360
        let hueB = Double((hash / 360) % 360) / 360
        return [
            Color(hue: hueA, saturation: 0.58, brightness: 0.82),
            Color(hue: hueB, saturation: 0.68, brightness: 0.58)
        ]
    }
}
