import QuietCastCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Turns a cover into the ground the player sits on.
///
/// Two halves, deliberately: `ArtworkPalette` in Core decides *which hue*, and
/// is tested; this decides *what a hue looks like on this screen*, which needs
/// UIKit and cannot be.
///
/// The lightness is a constant per appearance and never comes from the cover.
/// That is the whole safety property — the text on top has the same contrast
/// over every album in the library, and a cover that is mostly bright yellow
/// produces a dim yellow-tinted ground rather than a yellow one.
@MainActor
enum ArtworkPaletteCache {

    /// How far a derived ground moves from the page colour. Low, on purpose: it
    /// is a wash behind content, not a colour field.
    ///
    /// `fileprivate` so `washColour` below can read them. It previously
    /// hard-coded the same four numbers a few lines further down while these sat
    /// unread, carrying the only explanation of what they were for — the
    /// "a value copied by hand where the compiler would have copied it" pattern,
    /// one edit away from a light wash and a dark wash that disagreed about what
    /// subtle means.
    nonisolated fileprivate static let lightWash = (saturation: 0.42, brightness: 0.94)
    nonisolated fileprivate static let darkWash = (saturation: 0.50, brightness: 0.30)

    /// Keyed by the artwork URL, because the same cover appears on the player,
    /// the collection header and the mini player, and sampling is the expensive
    /// half.
    ///
    /// **Bounded, oldest evicted first.** This was an unbounded `static`
    /// dictionary: one entry for every cover the app had ever grounded a screen
    /// in, growing for the life of the process with nothing that could ever
    /// remove one. Each value is tiny — a hue and a saturation — which is
    /// exactly why it went unnoticed. The fault is that nothing capped it, not
    /// that the entries were large.
    ///
    /// The cap is generous because a miss costs a fetch and a decode, and 256
    /// covers is far more than any one session grounds a screen in.
    static let maximumCachedPalettes = 256
    private static var cache: [String: ArtworkPalette?] = [:]
    /// Keys in the order they were first stored, so the oldest can be dropped.
    private static var cacheOrder: [String] = []

    /// What the cache is holding. For the eviction test, which would otherwise
    /// have to infer the bound from a screen's behaviour.
    static var cachedCount: Int { cache.count }

    /// Empties the cache, so one test cannot see what another left behind.
    static func removeAll() {
        cache.removeAll()
        cacheOrder.removeAll()
    }
    /// A cover the whole library shares — a compilation, a podcast — is asked
    /// for by several views at once on the same frame.
    private static var inFlight: [String: Task<ArtworkPalette?, Never>] = [:]

    /// `nil` when the cover has no usable hue, or there is no cover. Callers
    /// must have a fallback; they all use the per-kind wash they had before.
    static func palette(for url: URL?) async -> ArtworkPalette? {
        guard let url else { return nil }
        let key = ArtworkCache.cacheKey(for: url)

        if let known = cache[key] { return known }
        if let running = inFlight[key] { return await running.value }

        let task = Task<ArtworkPalette?, Never> {
            guard let samples = try? await samples(for: url) else { return nil }
            return ArtworkPalette.extract(from: samples)
        }
        inFlight[key] = task
        let palette = await task.value
        inFlight[key] = nil
        remember(palette, for: key)
        return palette
    }

    /// Stores one palette, evicting the oldest entries once the cap is passed.
    ///
    /// `updateValue` rather than a subscript assignment because its return tells
    /// us whether the key was already present — appending to `cacheOrder`
    /// unconditionally would record a key twice and evict a live entry early.
    static func remember(_ palette: ArtworkPalette?, for key: String) {
        if cache.updateValue(palette, forKey: key) == nil {
            cacheOrder.append(key)
        }
        while cacheOrder.count > maximumCachedPalettes {
            cache.removeValue(forKey: cacheOrder.removeFirst())
        }
    }

    /// Reads the cover at a deliberately tiny size.
    ///
    /// 32×32 is 1,024 pixels, which is plenty to find a dominant hue and cheap
    /// enough to do on every track change. Sampling the full image would be
    /// hundreds of times the work for an answer that does not change.
    private static func samples(for url: URL) async throws -> [ArtworkPalette.Sample] {
        #if canImport(UIKit)
        let image = try await ArtworkCache.shared.image(for: url, maxPixelSize: 32)
        guard let cgImage = image.cgImage else { return [] }

        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return [] }

        // Drawn into a known format rather than read directly: a JPEG, a PNG
        // with alpha and a CMYK TIFF all arrive with different byte layouts,
        // and reading `dataProvider` assumes one of them.
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return [] }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        return stride(from: 0, to: pixels.count, by: 4).compactMap { index in
            let alpha = Double(pixels[index + 3]) / 255
            // A transparent pixel is not a colour. Premultiplied means its
            // channels are near zero, so counting it would vote for black.
            guard alpha > 0.5 else { return nil }
            return ArtworkPalette.Sample(
                red: Double(pixels[index]) / 255 / alpha,
                green: Double(pixels[index + 1]) / 255 / alpha,
                blue: Double(pixels[index + 2]) / 255 / alpha
            )
        }
        #else
        return []
        #endif
    }
}

extension ArtworkPalette {
    /// The ground colour for the current appearance.
    ///
    /// Built from the extracted hue and a **fixed** lightness, which is what
    /// keeps `QuietColours.textPrimary` legible over every cover rather than
    /// over most of them.
    func washColour(dark: Bool) -> Color {
        let wash = dark ? ArtworkPaletteCache.darkWash : ArtworkPaletteCache.lightWash
        return Color(
            hue: hue,
            saturation: saturation * wash.saturation,
            brightness: wash.brightness
        )
    }
}

/// A background derived from the cover, falling back to the per-kind wash.
///
/// A `ViewModifier` rather than repeated code, because the player, the spoken
/// player and the collection header all need identical behaviour — including
/// the two accessibility settings, which are the easiest half to forget on the
/// third copy.
struct QuietArtworkBackground: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    /// Increase Contrast means "stop putting decorative colour behind my text",
    /// and a wash is exactly that, so it is dropped entirely rather than made
    /// subtler. This read `legibilityWeight` for years, which is Bold Text: a
    /// listener who had asked for more contrast still got the wash, and one
    /// who had asked only for heavier type lost the cover's colour.
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let artworkURL: URL?
    /// What to use when the cover has no usable hue, or has not arrived.
    let fallback: Color

    @State private var palette: ArtworkPalette?

    func body(content: Content) -> some View {
        content
            .background(
                LinearGradient(
                    colors: [top, QuietColours.background],
                    startPoint: .top,
                    endPoint: .center
                )
                // Crossfaded, because the cover resolves after the screen is
                // already up. Cutting from the kind wash to the derived one is
                // a visible flash on every track change.
                .animation(.easeInOut(duration: 0.45), value: top)
                .ignoresSafeArea()
            )
            .task(id: artworkURL) {
                palette = await ArtworkPaletteCache.palette(for: artworkURL)
            }
    }

    private var top: Color {
        switch Self.ground(
            hasPalette: palette != nil,
            increasedContrast: contrast == .increased,
            reduceTransparency: reduceTransparency
        ) {
        case .page: QuietColours.background
        case .kindWash: fallback.opacity(0.22)
        case .derived: palette?.washColour(dark: scheme == .dark) ?? fallback.opacity(0.22)
        }
    }

    enum Ground: Equatable {
        /// No colour behind the text: the plain page.
        case page
        /// The media kind's accent, faintly.
        case kindWash
        /// The cover's own hue, at the fixed lightness `washColour` sets.
        case derived
    }

    /// What goes behind a screen, decided once for every setting with a say.
    static func ground(hasPalette: Bool, increasedContrast: Bool, reduceTransparency: Bool) -> Ground {
        if increasedContrast { return .page }
        if reduceTransparency || !hasPalette { return .kindWash }
        return .derived
    }
}

extension View {
    /// Grounds a screen in its artwork. `fallback` is the per-kind accent, used
    /// until the cover arrives and for any cover with no usable hue.
    func quietArtworkBackground(url: URL?, fallback: Color) -> some View {
        modifier(QuietArtworkBackground(artworkURL: url, fallback: fallback))
    }
}
