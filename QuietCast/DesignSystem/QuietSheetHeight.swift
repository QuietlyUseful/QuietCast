import SwiftUI

/// The height of a sheet that is as tall as what it holds, and no taller.
///
/// **A sheet must not be sized from its own geometry.** The speaker's controls
/// measured their content, added the sheet's own safe-area insets, top and
/// bottom, and asked for that height. But the bottom inset of a sheet depends
/// on how tall the sheet is (a part-height sheet floats clear of the home
/// indicator and a tall one does not), so the answer changed the question:
/// on a real iPhone the system logged "presentation preference is rapidly
/// switching" and the glass under it redrew several times a frame
/// (28 December 2026, FI1).
///
/// So the height here is made only of things the sheet cannot move:
///
/// - **the content**, measured in a scroll view at the sheet's fixed width;
/// - **the bar**, read from the top inset alone, and not trusted as it
///   arrives (`bar(accepting:after:)`);
/// - **the window's own bottom inset**, read from the window.
///
/// A rule with no view in it, so it can be tested without a sheet.
enum QuietSheetHeight {

    /// An inline navigation bar in a sheet, grabber included, until one has
    /// been read. Measured from a photograph on iOS 27.2: the sheet's top
    /// edge at 301.3pt and its content at 368 (the speaker's controls on an
    /// iPhone 18 Pro, 28 December 2026).
    static let usualBar: CGFloat = 67

    /// No bar is shorter than the smallest thing a finger is asked to hit.
    static let smallestBar: CGFloat = QuietGlass.minimumHitTarget

    /// And none is taller than the usual one by a whole control. A reading
    /// with a status bar in it is: the shortest status bar over a sheet
    /// that floats is 47pt.
    static let largestBar: CGFloat = usualBar + smallestBar

    /// The bar's height to keep, given a reading that has just arrived.
    ///
    /// **Three readings are wrong and one of them arrives first.** Zero comes
    /// from the pass before the bar is installed. A reading with the status
    /// bar in it comes while the sheet is still opening at the window's full
    /// height. Both are outside what a bar can be and are ignored.
    ///
    /// **Of the rest, the smallest is kept, for the whole presentation.** Once
    /// there is a reading the bar term can step down and can never step up,
    /// so no run of readings can make the height go back and forth, even if
    /// the top inset turned out to follow the sheet's height after all. The
    /// worst a wrong reading can do is leave the content a few points short,
    /// and it scrolls.
    ///
    /// - Parameters:
    ///   - reading: the scroll view's top safe-area inset, as just reported.
    ///   - kept: what earlier readings left, or `nil` before any was valid.
    /// - Returns: what to keep. `nil` still means "use `usualBar`".
    static func bar(accepting reading: CGFloat, after kept: CGFloat?) -> CGFloat? {
        guard reading.isFinite, reading >= smallestBar, reading <= largestBar else { return kept }
        guard let kept else { return reading }
        return min(kept, reading)
    }

    /// The height to ask for, or `nil` while the content has not been
    /// measured: the sheet then opens at the system's medium height, where
    /// anything taller scrolls, and moves once when the measurement arrives.
    static func detent(content: CGFloat, bar: CGFloat?, windowBottom: CGFloat) -> CGFloat? {
        guard content.isFinite, content > 0 else { return nil }
        return (content + (bar ?? usualBar) + max(0, windowBottom)).rounded(.up)
    }

    /// The home indicator's strip, from the window and not from the sheet.
    @MainActor
    static var windowBottom: CGFloat {
        #if canImport(UIKit)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.keyWindow?.safeAreaInsets.bottom ?? 0
        #else
        return 0
        #endif
    }
}
