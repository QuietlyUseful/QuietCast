import QuietCastCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Turns a cover into the ground the player sits on.
///
/// Two halves, deliberately: Core decides *which hue*, what a hue looks like
/// as a ground and which ground a screen gets (`ArtworkPalette`,
/// `ArtworkGround`, `ArtworkPalettes`), and is tested on both platforms; this
/// reads the cover's pixels through UIKit, which Core cannot.
@MainActor
enum ArtworkPaletteCache {
    static var maximumCachedPalettes: Int { ArtworkPalettes.maximumCachedPalettes }
    static var cachedCount: Int { ArtworkPalettes.shared.cachedCount }
    static func removeAll() { ArtworkPalettes.shared.removeAll() }
    static func remember(_ palette: ArtworkPalette?, for key: String) {
        ArtworkPalettes.shared.remember(palette, for: key)
    }

    /// `nil` when the cover has no usable hue, or there is no cover. Callers
    /// must have a fallback; they all use the per-kind wash they had before.
    static func palette(for url: URL?) async -> ArtworkPalette? {
        guard let url else { return nil }
        return await ArtworkPalettes.shared.palette(for: ArtworkCache.cacheKey(for: url)) {
            (try? await samples(for: url)) ?? []
        }
    }

    /// Reads the cover at a deliberately tiny size (`ArtworkPalette.sampleSize`):
    /// sampling the full image would be hundreds of times the work for an
    /// answer that does not change. The pixels are read the way Core reads
    /// them on every platform (`ArtworkPalette.samples(in:)`).
    private static func samples(for url: URL) async throws -> [ArtworkPalette.Sample] {
        #if canImport(UIKit)
        let image = try await ArtworkCache.shared.image(for: url, maxPixelSize: CGFloat(ArtworkPalette.sampleSize))
        guard let cgImage = image.cgImage, let pixels = DecodedImage(cgImage: cgImage) else { return [] }
        return ArtworkPalette.samples(in: pixels)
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
        let wash = wash(dark: dark)
        return Color(hue: wash.hue, saturation: wash.saturation, brightness: wash.brightness)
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
    /// Increase Contrast, not `legibilityWeight` (Bold Text): `ArtworkGround.choose`.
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
        switch ArtworkGround.choose(
            hasPalette: palette != nil,
            increasedContrast: contrast == .increased,
            reduceTransparency: reduceTransparency
        ) {
        case .page: QuietColours.background
        case .kindWash: fallback.opacity(ArtworkGround.kindWashOpacity)
        case .derived: palette?.washColour(dark: scheme == .dark) ?? fallback.opacity(ArtworkGround.kindWashOpacity)
        }
    }
}

extension View {
    /// Grounds a screen in its artwork. `fallback` is the per-kind accent, used
    /// until the cover arrives and for any cover with no usable hue.
    func quietArtworkBackground(url: URL?, fallback: Color) -> some View {
        modifier(QuietArtworkBackground(artworkURL: url, fallback: fallback))
    }
}
