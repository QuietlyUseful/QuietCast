import Foundation

/// What goes behind a screen grounded in its cover: the player, the spoken
/// player, a collection's header. Decided once, for every setting with a say,
/// on both platforms (iOS's `QuietArtworkBackground`, Android's `CoverGround`):
/// an album page and that album's player disagreeing about the record's colour
/// is worse than neither having one.
public enum ArtworkGround: Equatable, Sendable {
    /// No colour behind the text: the plain page.
    case page
    /// The media kind's accent, faintly (`kindWashOpacity`).
    case kindWash
    /// The cover's own hue, at the fixed lightness `ArtworkPalette.wash(dark:)` sets.
    case derived

    /// How strongly the kind's accent shows when there is no cover hue.
    public static let kindWashOpacity = 0.22

    /// Increase Contrast (Android: a raised contrast level) means "stop putting
    /// decorative colour behind my text", and a wash is exactly that, so it is
    /// dropped entirely rather than made subtler. This read Bold Text for years
    /// on iOS: a listener who had asked for more contrast still got the wash,
    /// and one who had asked only for heavier type lost the cover's colour.
    public static func choose(hasPalette: Bool, increasedContrast: Bool, reduceTransparency: Bool) -> ArtworkGround {
        if increasedContrast { return .page }
        if reduceTransparency || !hasPalette { return .kindWash }
        return .derived
    }
}

extension ArtworkPalette {
    /// A ground colour as hue, saturation and brightness, each 0 to 1: what
    /// SwiftUI's `Color(hue:saturation:brightness:)` and Compose's `Color.hsv`
    /// both take.
    public struct Wash: Equatable, Sendable {
        public let hue: Double
        public let saturation: Double
        public let brightness: Double
    }

    /// How far a derived ground moves from the page colour. Low, on purpose: it
    /// is a wash behind content, not a colour field. The lightness is a
    /// constant per appearance and never comes from the cover. That is the
    /// whole safety property: the text on top has the same contrast over every
    /// album in the library, and a cover that is mostly bright yellow produces
    /// a dim yellow-tinted ground rather than a yellow one.
    static let lightWash = (saturation: 0.42, brightness: 0.94)
    static let darkWash = (saturation: 0.50, brightness: 0.30)

    /// The ground colour for the current appearance.
    public func wash(dark: Bool) -> Wash {
        let wash = dark ? Self.darkWash : Self.lightWash
        return Wash(hue: hue, saturation: saturation * wash.saturation, brightness: wash.brightness)
    }
}

/// Palettes already worked out, by cover. The same cover appears on the
/// player, the collection header and the mini player, and sampling is the
/// expensive half.
///
/// **Bounded, oldest evicted first.** This was an unbounded `static`
/// dictionary: one entry for every cover the app had ever grounded a screen
/// in, growing for the life of the process with nothing that could ever
/// remove one. Each value is tiny, a hue and a saturation, which is exactly
/// why it went unnoticed. The fault is that nothing capped it, not that the
/// entries were large.
@MainActor
public final class ArtworkPalettes {
    public static let shared = ArtworkPalettes()

    /// Generous, because a miss costs a fetch and a decode, and 256 covers is
    /// far more than any one session grounds a screen in.
    public static let maximumCachedPalettes = 256

    private var cache: [String: ArtworkPalette?] = [:]
    /// Keys in the order they were first stored, so the oldest can be dropped.
    private var order: [String] = []
    /// A cover the whole library shares, a compilation or a podcast, is asked
    /// for by several views at once on the same frame.
    private var inFlight: [String: Task<ArtworkPalette?, Never>] = [:]

    public init() {}

    /// What the cache is holding. For the eviction test, which would otherwise
    /// have to infer the bound from a screen's behaviour.
    public var cachedCount: Int { cache.count }

    /// Empties the cache, so one test cannot see what another left behind.
    public func removeAll() {
        cache.removeAll()
        order.removeAll()
    }

    /// The palette already worked out for `key`, if any, without waiting: a
    /// screen opened again starts on its cover's colour rather than fading to it.
    public func cached(_ key: String) -> ArtworkPalette? {
        cache[key] ?? nil
    }

    /// The palette of the cover named `key`, read from `samples` the first
    /// time (`ArtworkPalette.samples(in:)`, at `ArtworkPalette.sampleSize`).
    /// `nil` when the cover has no usable hue: callers must have a fallback,
    /// and all use the kind's wash.
    public func palette(for key: String, samples: @escaping @Sendable () async -> [ArtworkPalette.Sample]) async -> ArtworkPalette? {
        if let known = cache[key] { return known }
        if let running = inFlight[key] { return await running.value }

        let task = Task<ArtworkPalette?, Never> {
            ArtworkPalette.extract(from: await samples())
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
    /// us whether the key was already present: appending to `order`
    /// unconditionally would record a key twice and evict a live entry early.
    public func remember(_ palette: ArtworkPalette?, for key: String) {
        if cache.updateValue(palette, forKey: key) == nil {
            order.append(key)
        }
        while order.count > Self.maximumCachedPalettes {
            cache.removeValue(forKey: order.removeFirst())
        }
    }
}
