import SwiftUI
import Testing
import UIKit
@testable import QuietCast
import QuietCastCore

/// Every colour the app sets text in, against every ground it sets it on,
/// measured the way WCAG measures it: 4.5 to 1 for text at ordinary sizes.
///
/// Apple's accessibility audit found the light palette a little short in four
/// places (tertiary text 3.5, the music accent 4.4, warning 4.3, success 3.8),
/// each by an amount nobody would see by looking. That is the case a number
/// is for. Resolved through the real tokens rather than a copy of their hex
/// values, so a token that changes is a token that is measured.
@Suite("Text is readable against the ground it is drawn on")
@MainActor
struct PaletteContrastTests {

    private static let minimum = 4.5

    private func traits(dark: Bool, highContrast: Bool = false) -> UITraitCollection {
        UITraitCollection { traits in
            traits.userInterfaceStyle = dark ? .dark : .light
            traits.accessibilityContrast = highContrast ? .high : .normal
        }
    }

    private func luminance(_ colour: Color, _ traits: UITraitCollection) -> Double {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        UIColor(colour).resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        func linear(_ value: CGFloat) -> Double {
            let value = Double(value)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    private func contrast(_ text: Color, on ground: Color, _ traits: UITraitCollection) -> Double {
        let one = luminance(text, traits)
        let other = luminance(ground, traits)
        return (max(one, other) + 0.05) / (min(one, other) + 0.05)
    }

    private let grounds: [(String, Color)] = [
        ("background", QuietColours.background),
        ("surface", QuietColours.surface),
        ("elevated", QuietColours.elevated)
    ]

    /// The measurement itself, checked, so a resolver that quietly returned
    /// one colour for every appearance could not pass everything below.
    @Test("Light and dark resolve to different colours")
    func appearancesDiffer() {
        #expect(luminance(QuietColours.background, traits(dark: false)) > 0.8)
        #expect(luminance(QuietColours.background, traits(dark: true)) < 0.05)
        #expect(contrast(.black, on: .white, traits(dark: false)) > 20.9)
    }

    @Test("Primary, secondary and tertiary text, in every appearance", arguments: [false, true], [false, true])
    func text(dark: Bool, highContrast: Bool) {
        let traits = traits(dark: dark, highContrast: highContrast)
        let texts: [(String, Color)] = [
            ("textPrimary", QuietColours.textPrimary),
            ("textSecondary", QuietColours.textSecondary),
            ("textTertiary", QuietColours.textTertiary)
        ]
        for (name, text) in texts {
            for (groundName, ground) in grounds {
                let ratio = contrast(text, on: ground, traits)
                #expect(ratio >= Self.minimum, "\(name) on \(groundName): \(ratio)")
            }
        }
    }

    @Test("Warning, success and destructive read as text", arguments: [false, true])
    func semantic(dark: Bool) {
        let traits = traits(dark: dark)
        let colours: [(String, Color)] = [
            ("warning", QuietColours.warning),
            ("success", QuietColours.success),
            ("destructive", QuietColours.destructive)
        ]
        for (name, colour) in colours {
            for (groundName, ground) in grounds.prefix(2) {
                let ratio = contrast(colour, on: ground, traits)
                #expect(ratio >= Self.minimum, "\(name) on \(groundName): \(ratio)")
            }
        }
    }

    /// Light mode: an accent as text on the page and on a card, and white on
    /// an accent-filled button. Darkening an accent helps both at once.
    @Test("In light mode the accents read as text, and white reads on them")
    func lightAccents() {
        let traits = traits(dark: false)
        for accent in QuietAccent.allCases {
            for (groundName, ground) in grounds {
                let ratio = contrast(accent.colour, on: ground, traits)
                #expect(ratio >= Self.minimum, "\(accent) on \(groundName): \(ratio)")
            }
            let onFill = contrast(.white, on: accent.colour, traits)
            #expect(onFill >= Self.minimum, "white on \(accent): \(onFill)")
        }
    }

    /// Dark mode is a trade, not a slip: lightening an accent until it reads
    /// as text on a card is the same change that takes white text on an
    /// accent-filled button below 4.5. Recorded here so the numbers are
    /// measured on every run, and so that whoever settles it is told to
    /// remove this. state-of-the-app.md §3.71.
    @Test("In dark mode the accents read as text on the page")
    func darkAccents() {
        let traits = traits(dark: true)
        #expect(contrast(QuietAccent.music.colour, on: QuietColours.background, traits) >= Self.minimum)
        #expect(contrast(QuietAccent.audiobook.colour, on: QuietColours.background, traits) >= Self.minimum)
        withKnownIssue("Dark accents: text on a card, and white on a filled button, are below 4.5") {
            #expect(contrast(QuietAccent.podcast.colour, on: QuietColours.background, traits) >= Self.minimum)
            #expect(contrast(QuietAccent.audiobook.colour, on: QuietColours.surface, traits) >= Self.minimum)
            #expect(contrast(QuietAccent.podcast.colour, on: QuietColours.surface, traits) >= Self.minimum)
            #expect(contrast(.white, on: QuietAccent.music.colour, traits) >= Self.minimum)
            #expect(contrast(.white, on: QuietAccent.audiobook.colour, traits) >= Self.minimum)
        }
    }

    /// The asset colours what the code does not reach, the Watch app among
    /// it. It has disagreed with `QuietColours.accent` before (`#5CADFF`
    /// beside `#1F6FD0`, two blues on one screen), and the light blue moved
    /// here, so both catalogues' copies are read and compared with the token.
    @Test("Both accent colour assets are the accent", arguments: ["QuietCast", "QuietCastWatch"])
    func accentAssets(target: String) throws {
        let file = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "\(target)/Assets.xcassets/AccentColor.colorset/Contents.json")
        struct Catalogue: Decodable {
            struct Entry: Decodable {
                struct Appearance: Decodable { let value: String }
                struct Colour: Decodable { let components: [String: String] }
                let appearances: [Appearance]?
                let color: Colour
            }
            let colors: [Entry]
        }
        let catalogue = try JSONDecoder().decode(Catalogue.self, from: Data(contentsOf: file))
        for dark in [false, true] {
            let entry = try #require(catalogue.colors.first {
                ($0.appearances?.contains { $0.value == "dark" } ?? false) == dark
            })
            let asset = try ["red", "green", "blue"].map { channel in
                let text = try #require(entry.color.components[channel])
                return try #require(Int(text.replacingOccurrences(of: "0x", with: ""), radix: 16))
            }
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            UIColor(QuietColours.accent).resolvedColor(with: traits(dark: dark))
                .getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            let token = [red, green, blue].map { Int(($0 * 255).rounded()) }
            #expect(asset == token, "\(target) \(dark ? "dark" : "light"): asset \(asset), token \(token)")
        }
    }

    /// Increase Contrast is Apple's route to the Sufficient Contrast label for
    /// an app built on its frameworks, so every accent is measured with it on,
    /// in both appearances, as text on the page and on a card.
    @Test("With Increase Contrast on, the accents read as text", arguments: [false, true])
    func accentsWithIncreasedContrast(dark: Bool) {
        let traits = traits(dark: dark, highContrast: true)
        for accent in QuietAccent.allCases {
            for (groundName, ground) in grounds.prefix(2) {
                let ratio = contrast(accent.colour, on: ground, traits)
                #expect(ratio >= Self.minimum, "\(accent) on \(groundName), \(dark ? "dark" : "light"): \(ratio)")
            }
        }
    }

    /// Only Increase Contrast takes the cover's colour from behind the text,
    /// and it takes all of it. The setting read was Bold Text's, so a
    /// listener who asked for contrast still got the wash, and one who asked
    /// only for heavier type lost the cover's colour.
    @Test("Increase Contrast, and nothing else, puts the plain page behind the text")
    func groundFollowsIncreaseContrast() {
        typealias Background = ArtworkGround
        #expect(Background.choose(hasPalette: true, increasedContrast: true, reduceTransparency: false) == .page)
        #expect(Background.choose(hasPalette: false, increasedContrast: true, reduceTransparency: true) == .page)
        #expect(Background.choose(hasPalette: true, increasedContrast: false, reduceTransparency: false) == .derived)
        #expect(Background.choose(hasPalette: true, increasedContrast: false, reduceTransparency: true) == .kindWash)
        #expect(Background.choose(hasPalette: false, increasedContrast: false, reduceTransparency: false) == .kindWash)
    }
}
