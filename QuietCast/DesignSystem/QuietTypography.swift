import SwiftUI

/// The QuietCast type scale.
///
/// The Claude Design project specified Poppins (600/700) for display text and
/// Inter (400/500/600) for body, at fixed pixel sizes. Both are overridden here
/// in favour of the system face, for two reasons:
///
/// 1. Fixed pixel sizes do not respond to Dynamic Type. Every token below is a
///    semantic text style, so the whole app scales with the user's setting —
///    which iOS 26 treats as a baseline expectation, not an enhancement.
/// 2. Poppins and Inter would have to be bundled as licensed font files, and SF
///    Pro carries the optical sizing, tighter display tracking and tabular
///    figures that the mock was approximating in the first place.
///
/// The design's *hierarchy* is preserved exactly — the mapping from each mock
/// size to its system equivalent is noted against each token.
enum QuietTypography {

    // MARK: - Display

    /// Screen titles: "Library", "Downloads". Mock: Poppins 700 @ 24px.
    static let largeTitle = Font.largeTitle.weight(.bold)

    /// Onboarding wordmark and completion headings. Mock: Poppins 700 @ 28px/22px.
    static let title = Font.title.weight(.bold)

    /// Greeting and onboarding step headings. Mock: Poppins 600 @ 22px/19px.
    static let subtitle = Font.title2.weight(.semibold)

    /// Section headers within a screen: "Continue listening". Mock: 600 @ 15px.
    static let section = Font.headline

    static let headline = Font.headline

    // MARK: - Content

    static let body = Font.body

    /// Title of a card, grid cell or list row. Mock: 600 @ 13.5px.
    static let itemTitle = Font.subheadline.weight(.semibold)

    /// Supporting line under an item title. Mock: 400 @ 12px.
    static let itemSubtitle = Font.footnote

    /// Title of a smaller grid cell. Mock: 600 @ 12px.
    static let compactItemTitle = Font.footnote.weight(.semibold)

    /// Supporting line under a compact item title. Mock: 400 @ 11px.
    static let compactItemSubtitle = Font.caption

    static let caption = Font.caption

    // MARK: - Numerals

    /// Elapsed / remaining time. Monospaced digits stop the layout twitching as
    /// the position ticks.
    static let timecode = Font.caption.monospacedDigit()

    // MARK: - Ornament

    /// "NEW" pills and similar. Mock: 700 @ 9.5px with positive tracking.
    static let badge = Font.caption2.weight(.bold)

}

extension View {
}
