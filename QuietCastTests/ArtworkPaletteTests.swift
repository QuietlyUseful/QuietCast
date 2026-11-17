import Foundation
import Testing
@testable import QuietCastCore

/// The half of artwork-derived backgrounds that can be tested without a screen.
///
/// The property that matters is not "does it find the right colour" — it is
/// **does it ever return something that makes text unreadable**, and does it
/// admit when a cover has no colour rather than inventing one. The lightness is
/// supplied by the app and is constant, so those two are the whole safety
/// argument.
@Suite("Artwork palette")
struct ArtworkPaletteTests {

    private func samples(
        _ colour: (Double, Double, Double),
        count: Int
    ) -> [ArtworkPalette.Sample] {
        Array(
            repeating: ArtworkPalette.Sample(red: colour.0, green: colour.1, blue: colour.2),
            count: count
        )
    }

    private let red = (0.85, 0.15, 0.15)
    private let green = (0.15, 0.75, 0.25)
    private let blue = (0.15, 0.25, 0.85)
    private let grey = (0.55, 0.55, 0.56)
    private let white = (0.98, 0.98, 0.98)
    private let black = (0.02, 0.02, 0.02)

    /// Hue is circular, so "how close" has to wrap.
    private func distance(_ lhs: Double, _ rhs: Double) -> Double {
        let raw = abs(lhs - rhs)
        return min(raw, 1 - raw)
    }

    @Test("A cover with one strong colour reports that colour's hue")
    func findsTheDominantHue() throws {
        let palette = try #require(ArtworkPalette.extract(from: samples(red, count: 400)))
        #expect(distance(palette.hue, 0) < 0.04, "red sits at hue 0")

        let greenPalette = try #require(ArtworkPalette.extract(from: samples(green, count: 400)))
        #expect(distance(greenPalette.hue, 1.0 / 3) < 0.05)

        let bluePalette = try #require(ArtworkPalette.extract(from: samples(blue, count: 400)))
        #expect(distance(bluePalette.hue, 2.0 / 3) < 0.05)
    }

    /// The failure this guards against: a red cover whose pixels straddle the
    /// 0/1 wrap averaging to **cyan**, the exact opposite colour. Averaging hue
    /// as a number rather than as a direction does this.
    @Test("A hue that straddles the wrap point does not average to its opposite")
    func hueWrapDoesNotInvert() throws {
        // Just above 0 (orange-red) and just below 1 (pink-red).
        var pixels = samples((0.85, 0.20, 0.15), count: 200)
        pixels += samples((0.85, 0.15, 0.20), count: 200)

        let palette = try #require(ArtworkPalette.extract(from: pixels))
        #expect(distance(palette.hue, 0) < 0.06, "still red, not cyan")
    }

    /// `nil` is a real answer. A greyscale sleeve given a faint invented tint
    /// looks like a rendering fault, so the caller keeps its per-kind wash.
    @Test("A cover with no colour in it reports no palette")
    func greyscaleHasNoPalette() {
        #expect(ArtworkPalette.extract(from: samples(grey, count: 400)) == nil)
        #expect(ArtworkPalette.extract(from: samples(white, count: 400)) == nil)
        #expect(ArtworkPalette.extract(from: samples(black, count: 400)) == nil)
        #expect(ArtworkPalette.extract(from: []) == nil)
    }

    @Test("A mostly-grey cover with a few coloured pixels reports no palette")
    func aSpeckOfColourIsNotAPalette() {
        var pixels = samples(grey, count: 400)
        pixels += samples(red, count: 8)
        #expect(ArtworkPalette.extract(from: pixels) == nil)
    }

    /// The legibility guarantee. Nothing may produce a ground saturated enough
    /// to compete with the text on it, whatever the cover is.
    @Test("Saturation is bounded however saturated the cover")
    func saturationIsBounded() throws {
        for colour in [(1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0), (1.0, 1.0, 0.0)] {
            let palette = try #require(ArtworkPalette.extract(from: samples(colour, count: 400)))
            #expect(palette.saturation <= ArtworkPalette.maximumSaturation)
        }
        // Including when one is constructed directly.
        #expect(ArtworkPalette(hue: 0.5, saturation: 9).saturation == ArtworkPalette.maximumSaturation)
        #expect(ArtworkPalette(hue: 0.5, saturation: -3).saturation == 0)
    }

    @Test("A hue outside 0...1 is wrapped rather than stored out of range")
    func hueIsNormalised() {
        #expect(ArtworkPalette(hue: 1.25, saturation: 0.3).hue == 0.25)
        #expect(ArtworkPalette(hue: 3.0, saturation: 0.3).hue == 0)
    }

    /// A bright subject on a large dim ground is the common cover, and the
    /// subject is what anyone would name as its colour.
    @Test("A large dim area does not outvote a saturated subject")
    func saturatedSubjectWins() throws {
        var pixels = samples((0.10, 0.10, 0.18), count: 600)   // dim blue-black
        pixels += samples((0.95, 0.55, 0.10), count: 200)      // orange subject

        let palette = try #require(ArtworkPalette.extract(from: pixels))
        #expect(distance(palette.hue, 0.09) < 0.06, "orange, not the dim ground")
    }

    /// Bimodal covers are where averaging fails: red and green must resolve to
    /// one of them, never to the yellow between.
    @Test("Two unrelated colours resolve to one of them, not the midpoint")
    func bimodalDoesNotBlend() throws {
        var pixels = samples(red, count: 300)
        pixels += samples(green, count: 120)

        let palette = try #require(ArtworkPalette.extract(from: pixels))
        let yellow = 1.0 / 6
        #expect(distance(palette.hue, yellow) > 0.06, "must not be the blend")
        #expect(distance(palette.hue, 0) < 0.06, "the larger area wins")
    }

    @Test("Fully transparent-derived black does not vote as a colour")
    func nearBlackIsIgnored() throws {
        var pixels = samples(black, count: 500)
        pixels += samples(blue, count: 300)

        let palette = try #require(ArtworkPalette.extract(from: pixels))
        #expect(distance(palette.hue, 2.0 / 3) < 0.06)
    }

    /// The safety property, now Core's on both platforms: whatever the cover,
    /// the ground's lightness is the appearance's, never the cover's.
    @Test("A wash's brightness is the appearance's, whatever the cover")
    func washBrightnessIsFixed() {
        let vivid = ArtworkPalette(hue: 0.15, saturation: 0.55)
        let muted = ArtworkPalette(hue: 0.6, saturation: 0.2)
        for dark in [false, true] {
            #expect(vivid.wash(dark: dark).brightness == muted.wash(dark: dark).brightness)
            #expect(vivid.wash(dark: dark).hue == 0.15)
            #expect(vivid.wash(dark: dark).saturation < vivid.saturation)
        }
        #expect(vivid.wash(dark: true).brightness < vivid.wash(dark: false).brightness)
    }

    /// Android asks for a cover's ground before the screen draws, so a page
    /// opened again starts on its colour; and two screens asking for one cover
    /// at once read it once.
    @MainActor
    @Test("Palettes are read once per cover, and known at once after")
    func palettesAreRememberedAndCoalesced() async {
        let palettes = ArtworkPalettes()
        let reads = Counter()
        let pixels = samples(red, count: 400)
        #expect(palettes.cached("cover") == nil)
        async let first = palettes.palette(for: "cover") { await reads.add(); return pixels }
        async let second = palettes.palette(for: "cover") { await reads.add(); return pixels }
        let (one, two) = await (first, second)
        #expect(one != nil && one == two)
        #expect(await reads.value == 1)
        #expect(palettes.cached("cover") == one)
    }

    private actor Counter {
        var value = 0
        func add() { value += 1 }
    }
}
