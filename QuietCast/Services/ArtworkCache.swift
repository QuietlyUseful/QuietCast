import Foundation
import SwiftUI
import ImageIO
import QuietCastCore

actor ArtworkCache {
    /// Over Core's shared store, which the app's other cover readers use too.
    static let shared = ArtworkCache(store: .shared)

    /// The bytes: fetched once, coalesced, six at a time, kept on disk, only
    /// a picture, named without a credential. Core's (`ArtworkStore`), so
    /// Android's covers follow the same rules; this keeps only what is
    /// Apple's, decoding and the decoded images.
    let store: ArtworkStore

    init(
        directory: URL? = nil,
        fetchData: @escaping @Sendable (URL) async throws -> (Data, URLResponse) = {
            try await PinnedURLSession.data(from: $0)
        }
    ) {
        store = ArtworkStore(directory: directory, fetchData: fetchData)
    }

    private init(store: ArtworkStore) {
        self.store = store
        // The store forgets a cover whose picture changed under its name (a
        // playlist's, after its songs change). The decoded copies here are
        // of the old picture, and so is whatever each view is holding.
        NotificationCenter.default.addObserver(
            forName: ArtworkStore.didForgetCovers, object: store, queue: nil
        ) { [weak self] note in
            guard let keys = note.userInfo?[ArtworkStore.forgottenKeys] as? Set<String> else { return }
            Task { await self?.coversWereForgotten(keys) }
        }
    }

    /// Posted on the main actor once the decoded copies of some covers have
    /// gone, with their cache keys under `ArtworkStore.forgottenKeys`: an
    /// `ArtworkImage` drawing one of them loads it again.
    static let coversChanged = Notification.Name("QuietCast.ArtworkCache.coversChanged")

    private func coversWereForgotten(_ keys: Set<String>) async {
        #if canImport(UIKit)
        // All of them: the cache is keyed by size as well and cannot be asked
        // which sizes it holds. Rare (a playlist was edited), and what is
        // left on disk decodes again.
        images.removeAllObjects()
        #endif
        await MainActor.run {
            NotificationCenter.default.post(
                name: Self.coversChanged, object: nil,
                userInfo: [ArtworkStore.forgottenKeys: keys]
            )
        }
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

    static var maximumConcurrentFetches: Int { ArtworkStore.maximumConcurrentFetches }

    func data(for url: URL) async throws -> Data {
        try await store.data(for: url)
    }

    // For the tests: see `ArtworkStore`.
    func waiterCount(for url: URL) async -> Int { await store.waiterCount(for: url) }
    var inFlightCount: Int { get async { await store.inFlightCount } }
    func fetchIsCancelled(for url: URL) async -> Bool? { await store.fetchIsCancelled(for: url) }

    static func cacheKey(for url: URL) -> String { ArtworkStore.cacheKey(for: url) }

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
        // The picture behind this URL changed (`ArtworkCache.coversChanged`).
        // The one on screen stays until the new one is here: `load` clears
        // only for a different URL.
        .onReceive(NotificationCenter.default.publisher(for: ArtworkCache.coversChanged)) { note in
            guard let url,
                  let keys = note.userInfo?[ArtworkStore.forgottenKeys] as? Set<String>,
                  keys.contains(ArtworkCache.cacheKey(for: url)) else { return }
            Task { await reload() }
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

    /// Fetches the cover on screen again, after the picture behind its URL
    /// changed. Only what is on screen now, and only replaced by a picture:
    /// this runs outside `.task(id:)`, so the view may have moved on to
    /// another cover by the time it returns, and a fetch that fails (no
    /// signal) leaves the old cover where it is.
    private func reload() async {
        guard let url, loadedURL == url else { return }
        guard let loaded = try? await ArtworkCache.shared.image(for: url, maxPixelSize: maxPixelSize) else { return }
        guard loadedURL == url else { return }
        image = loaded
    }

    /// The initial goes once a cover is drawn over it. Invisible under the
    /// cover and hidden from VoiceOver, it was still text to Apple's
    /// accessibility audit, which measured its contrast against the cover and
    /// reported a failed "T" on every Treasure Island in the app.
    private func placeholder(showsInitial: Bool) -> some View {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // **Sized from the cover, not from the text size.** The initial was
        // 22pt whatever it was drawn on: right in a 44pt row thumbnail, and a
        // speck in the middle of a genre's 186pt header or a grid tile (seen
        // on Rock, 2026-12-27). A cover is a picture, so its letter scales
        // with it, as the initials in Contacts do.
        return GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                LinearGradient(
                    colors: placeholderColours(for: trimmed),
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                if !showsInitial {
                    EmptyView()
                } else if let initial = trimmed.first {
                    Text(String(initial).uppercased())
                        .font(.system(size: Self.monogramSize(for: side), weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.18), radius: max(1, side / 60), y: max(0.5, side / 120))
                } else if let fallbackSymbol {
                    Image(systemName: fallbackSymbol)
                        .font(.system(size: Self.monogramSize(for: side), weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }

    /// Two fifths of the cover, and never smaller than can be read.
    static func monogramSize(for side: CGFloat) -> CGFloat {
        max(13, (side * 0.4).rounded())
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
