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
