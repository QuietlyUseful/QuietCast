import SwiftUI
import QuietCastCore
#if canImport(UIKit)
import UIKit
#endif

/// The QuietCast palette.
///
/// Ported from the Claude Design project (`QuietCast.dc.html`), which specified a
/// dark-only set of hex values. Two deliberate departures from that source, both
/// to meet iOS 26 expectations rather than the mock's:
///
/// 1. Every token resolves for light *and* dark. The mock only ever drew dark, so
///    the light values are derived here — same hue, inverted lightness ramp.
/// 2. Every token also has an increased-contrast variant, picked up automatically
///    when Settings › Accessibility › Increase Contrast is on.
///
/// Chrome (tab bar, mini player, player controls) deliberately has no colour token:
/// those surfaces use Liquid Glass, so their appearance comes from what is behind
/// them. See `QuietGlass`.
enum QuietColours {

    // MARK: - Surfaces

    /// The page ground. Everything else sits on top of this.
    static let background = adaptive(
        light: Hex(0xF2F2F7), dark: Hex(0x0E0F14),
        lightContrast: Hex(0xFFFFFF), darkContrast: Hex(0x000000)
    )

    /// Cards, list rows, grouped content.
    static let surface = adaptive(
        light: Hex(0xFFFFFF), dark: Hex(0x1E2229),
        lightContrast: Hex(0xFFFFFF), darkContrast: Hex(0x1A1E25)
    )

    /// A step above `surface` — selected rows, stacked cards, hover-ish states.
    static let elevated = adaptive(
        light: Hex(0xF7F7FA), dark: Hex(0x262B34),
        lightContrast: Hex(0xEFEFF4), darkContrast: Hex(0x2E343E)
    )

    /// Loading placeholders.
    ///
    /// Needs its own token because it is the one fill that must contrast with
    /// **`background`**, not sit on `surface`. The obvious choice, `elevated`,
    /// is `#F7F7FA` in light mode — *lighter* than the `#F2F2F7` page ground it
    /// would be drawn on, so a screen of skeletons was very nearly invisible.
    /// This steps away from the ground in both directions: darker in light,
    /// lighter in dark.
    static let skeleton = adaptive(
        light: Hex(0xDFE1E7), dark: Hex(0x232833),
        lightContrast: Hex(0xC9CCD4), darkContrast: Hex(0x2F3542)
    )

    // MARK: - Text

    static let textPrimary = adaptive(
        light: Hex(0x11131A), dark: Hex(0xF5F6F8),
        lightContrast: Hex(0x000000), darkContrast: Hex(0xFFFFFF)
    )

    static let textSecondary = adaptive(
        light: Hex(0x5A6472), dark: Hex(0x8B949E),
        lightContrast: Hex(0x3C4450), darkContrast: Hex(0xB2BAC4)
    )

    /// Supporting copy on tinted or gradient grounds — the mock's `#bfbfbf`.
    ///
    /// Light was `#7A8290`, 3.5 to 1 on the page: the track numbers and
    /// timings Apple's accessibility audit failed. `PaletteContrastTests`
    /// measures every text token against every ground.
    static let textTertiary = adaptive(
        light: Hex(0x666E7B), dark: Hex(0xBFBFBF),
        lightContrast: Hex(0x565E6B), darkContrast: Hex(0xD9D9D9)
    )

    // MARK: - Accents

    /// The app tint. Matches `QuietAccent.music`, which is the app's primary hue.
    static let accent = QuietAccent.music.colour

    // MARK: - Semantic

    // ⚠️ **These four values were reconstructed on 2026-08-11 and are not the
    // originals.** A dead-code sweep removed this block by mistake: `accentSoft`
    // above it genuinely was unused, but the tool used to strip it matched
    // braces forward from a declaration that has none, and took everything down
    // to the next `{` with it — `separator`, these three, and the `Hex` type.
    // The original hex values existed only in this file and are gone; the design
    // system doc names the tokens but records no values for them.
    //
    // What is preserved: the shape (adaptive, with increased-contrast variants),
    // the roles, and adequate contrast on both grounds. What is not: the exact
    // hues someone chose. **Worth eyeballing against a screenshot before
    // release** — the warning colour in particular appears on the plaintext
    // server banner, which is the one place it carries a real caution.

    /// Hairlines between rows and around cards.
    static let separator = adaptive(
        light: Hex(0xD8D8DE), dark: Hex(0x30353F),
        lightContrast: Hex(0xA8A8B0), darkContrast: Hex(0x4C525E)
    )

    /// Light was `#1E8E4A`, 3.8 to 1 on the page; warning's was `#A8620A`,
    /// 4.3. Both are set as text (Pro's "unlocked", the plaintext banner).
    static let success = adaptive(
        light: Hex(0x1A7D41), dark: Hex(0x35C46E),
        lightContrast: Hex(0x146B36), darkContrast: Hex(0x5FD98F)
    )

    /// Caution rather than failure — an unencrypted server, a download that will
    /// not play offline. Dark enough in light mode to be read as text, not only
    /// seen as a tint.
    static let warning = adaptive(
        light: Hex(0x9F5D09), dark: Hex(0xF0A33C),
        lightContrast: Hex(0x7C4706), darkContrast: Hex(0xF7BF74)
    )

    static let destructive = adaptive(
        light: Hex(0xC42B1C), dark: Hex(0xFF6B5E),
        lightContrast: Hex(0x94190D), darkContrast: Hex(0xFF9086)
    )

    /// A colour written as `0xRRGGBB`.
    ///
    /// Restored exactly: its shape is fully determined by the two things that
    /// use it — `uiColor` below reads `red`/`green`/`blue` as unit `CGFloat`s,
    /// and the non-UIKit `adaptive` fallback reads `colour`.
    struct Hex {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat

        init(_ value: Int) {
            red = CGFloat((value >> 16) & 0xFF) / 255
            green = CGFloat((value >> 8) & 0xFF) / 255
            blue = CGFloat(value & 0xFF) / 255
        }

        var colour: Color { Color(red: red, green: green, blue: blue) }
    }

    #if canImport(UIKit)
    fileprivate static func adaptive(
        light: Hex,
        dark: Hex,
        lightContrast: Hex,
        darkContrast: Hex
    ) -> Color {
        Color(uiColor: UIColor { traits in
            let highContrast = traits.accessibilityContrast == .high
            switch (traits.userInterfaceStyle, highContrast) {
            case (.dark, true): return darkContrast.uiColor
            case (.dark, false): return dark.uiColor
            case (_, true): return lightContrast.uiColor
            case (_, false): return light.uiColor
            }
        })
    }
    #else
    fileprivate static func adaptive(
        light: Hex,
        dark: Hex,
        lightContrast: Hex,
        darkContrast: Hex
    ) -> Color {
        dark.colour
    }
    #endif
}

#if canImport(UIKit)
extension QuietColours.Hex {
    var uiColor: UIColor {
        UIColor(red: red, green: green, blue: blue, alpha: 1)
    }
}
#endif

/// The three content accents.
///
/// These are load-bearing rather than decorative: the design uses hue as the
/// primary signal for what kind of thing you are looking at, so a music row is
/// blue everywhere it appears and an audiobook is violet everywhere it appears.
/// Phase 1's `MediaKind` maps onto this.
///
/// Hue is never the *only* signal — every surface that colours by kind also
/// carries the kind's SF Symbol, so the distinction survives colour-blindness.
enum QuietAccent: String, CaseIterable, Sendable {
    case music
    case audiobook
    case podcast

    var colour: Color {
        switch self {
        case .music:
            // Light was `#1F6FD0`, 4.4 to 1 on the page: "See all" and every
            // other link in the app's own colour, short by a shade.
            QuietColours.adaptive(
                light: .init(0x1E6CCB), dark: .init(0x3D8AE8),
                lightContrast: .init(0x14579F), darkContrast: .init(0x6BA8EF)
            )
        case .audiobook:
            QuietColours.adaptive(
                light: .init(0x5B4FE0), dark: .init(0x7D71FF),
                lightContrast: .init(0x453BB4), darkContrast: .init(0x9D94FF)
            )
        case .podcast:
            QuietColours.adaptive(
                light: .init(0x7B34BE), dark: .init(0x9D4EDD),
                lightContrast: .init(0x5E2492), darkContrast: .init(0xB878E6)
            )
        }
    }

    /// Tint for a filled container behind an icon of this kind.
    var softColour: Color { colour.opacity(0.15) }

    /// SF Symbol carrying the same meaning as the accent, so hue is never alone.
    var symbolName: String {
        switch self {
        case .music: "opticaldisc"
        case .audiobook: "book.closed"
        case .podcast: "headphones"
        }
    }

    /// Which server this kind is served from — shown as "Streaming from …".
    var sourceLabel: String {
        switch self {
        case .music: "Navidrome"
        case .audiobook, .podcast: "Audiobookshelf"
        }
    }

    /// Music gets transport controls; spoken audio gets skip/speed/chapters.
    var isSpokenWord: Bool {
        switch self {
        case .music: false
        case .audiobook, .podcast: true
        }
    }
}

extension QuietAccent {
    /// Maps the domain's kind onto the design system's accent.
    ///
    /// `QuietCastCore` cannot import SwiftUI, so it names accents with
    /// `QuietAccentKind` and this is where the two meet.
    init(_ kind: MediaKind) {
        switch kind {
        case .music: self = .music
        case .audiobook: self = .audiobook
        case .podcast: self = .podcast
        }
    }

    /// Back to the domain's kind, for the views that hold an accent and need to
    /// hand a kind to `QuietArtwork`.
    var kind: MediaKind {
        switch self {
        case .music: .music
        case .audiobook: .audiobook
        case .podcast: .podcast
        }
    }
}
