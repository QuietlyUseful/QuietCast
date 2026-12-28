import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The measurements every screen shares.
///
/// Before this file the app used nine different corner radii — 8, 9, 10, 12, 14,
/// 16, 18, 20, 22 — chosen per call site as each screen was built. Nothing was
/// wrong with any one of them; the problem is that a 42pt row thumbnail and a
/// 138pt shelf cover rounded at unrelated rates, so the same object looked like
/// a different object on each screen it appeared.
///
/// The scale below is proportional: radius grows with the thing it is rounding,
/// which is what keeps a thumbnail and a hero cover recognisably the same shape.
enum QuietMetrics {

    /// Corner radius by the size of what is being rounded.
    enum Radius {
        /// Row thumbnails and small badges, up to ~48pt.
        static let small: CGFloat = 8
        /// Grid tiles and shelf covers, ~100–160pt.
        static let medium: CGFloat = 12
        /// Detail headers and player artwork, 180pt and up.
        static let large: CGFloat = 18
        /// Cards, panels and sheets.
        static let card: CGFloat = 16
        /// Glass containers. Matches `QuietGlass.containerRadius`.
        static let container: CGFloat = 22

        /// The radius for artwork of a given edge length.
        ///
        /// Used by `QuietArtwork` so a cover is rounded by its size rather than
        /// by which screen happens to be drawing it.
        static func forArtwork(edge: CGFloat) -> CGFloat {
            switch edge {
            case ..<64: small
            case ..<180: medium
            default: large
            }
        }
    }

    /// Horizontal inset for screen-level content. One value, so shelf titles,
    /// grids and rows all start on the same line.
    static let screenInset: CGFloat = 20

    enum Spacing {
        static let tight: CGFloat = 6
        static let row: CGFloat = 12
        static let section: CGFloat = 18
        /// Between shelves on Home.
        static let shelf: CGFloat = 26
    }

    /// A round secondary control in a page's header (Shuffle, Download,
    /// More): as tall as the prominent Play beside it, whose label is 46
    /// points and which the system pads by seven above and below.
    static let headerControl: CGFloat = 60

    /// Artwork edge lengths, so a shelf cover and a grid tile are deliberately
    /// related rather than coincidentally close.
    enum Artwork {
        static let thumbnail: CGFloat = 44

        /// A row thumbnail that grows with the text beside it.
        ///
        /// A fixed 44pt cover next to 40pt type is not a thumbnail, it is a
        /// speck: at `accessibility-extra-large` the search rows were three
        /// lines tall with the artwork still the size it is at the default. Use
        /// this wherever a cover sits in a row of text.
        @MainActor
        static func thumbnail(for typeSize: DynamicTypeSize) -> CGFloat {
            typeSize.isAccessibilitySize ? 64 : thumbnail
        }
        /// A cover in a compact list row, such as the queue.
        static let queueRow: CGFloat = 40
        static let shelf: CGFloat = 138

        /// A shelf card that grows with the text under it, as a row's
        /// thumbnail does (`thumbnail(for:)`): at an accessibility size a
        /// 138 point card held seven letters of a title.
        @MainActor
        static func shelf(for typeSize: DynamicTypeSize) -> CGFloat {
            typeSize.isAccessibilitySize ? 200 : shelf
        }

        /// A card of Home's Continue listening: what the listener opened
        /// the app for, so larger than a card of the shelves under it. Two
        /// and the edge of a third on a 6.3 inch phone, so the shelf still
        /// says it scrolls.
        static let resume: CGFloat = 164

        @MainActor
        static func resume(for typeSize: DynamicTypeSize) -> CGFloat {
            typeSize.isAccessibilitySize ? 232 : resume
        }
        /// Album grid tiles. Two columns on a phone, not three.
        ///
        /// At 402pt with the screen inset, three columns gave ~110pt tiles and
        /// **nine of twelve visible album titles truncated** — "The Lion King
        /// 2…", "Frozen: The Bro…", "Aladdin Origina…". Apple Music, Spotify
        /// and Amazon Music all use two at this width, which is what this
        /// minimum now forces.
        static let gridMinimum: CGFloat = 150
        /// Between columns of `QuietCoverGrid`.
        static let gridSpacing: CGFloat = 14
        /// Between rows of `QuietCoverGrid`, where a title and a subtitle sit
        /// under each cover.
        static let gridRowSpacing: CGFloat = 18
        static let header: CGFloat = 190
        /// The now-playing cover, at its largest.
        ///
        /// 320 since the quiet player (1.4): with the volume row and a row
        /// of controls gone there is the room under it, and on a 6.3 inch
        /// phone the cover has 354 points of width to sit in. It was 284,
        /// set when eight bands had to fit beneath it. A ceiling only: the
        /// cover still takes what the bands leave (`QuietCoverStack`), and
        /// is smaller wherever they leave less.
        static let player: CGFloat = 320
        /// …and at its smallest, on a short screen or at an accessibility text
        /// size. A floor exists at all because without one the cover had no
        /// claim on any space and silently became nothing.
        static let playerMinimum: CGFloat = 120
    }

    /// The real device screen width, read from the connected window scene
    /// rather than trusted from any ancestor's layout proposal.
    ///
    /// A screenshot from real use showed the mini player and the full player
    /// both drawn as if the space on offer were wider than the (portrait-
    /// locked) phone screen actually is — content centred as though for a
    /// wider frame and clipped hard at the true right edge. No orientation
    /// change and no oversized `GeometryReader` proxy explained it on their
    /// own; the more it recurred, the more it looked like the *window*
    /// itself was momentarily wider than the screen during a relayout, which
    /// a child view cannot correct — only refuse to draw past. Every screen
    /// this has been seen on now clamps its own outer width against this
    /// value, so even a wrong ancestor width cannot carry all the way to
    /// what is drawn.
    ///
    /// `UIScreen.main` is deprecated in favour of a screen reached through a
    /// window's own scene; `nil` only when no window scene is connected,
    /// which does not happen while a screen using this is on it.
    @MainActor
    static var screenWidth: CGFloat {
        #if canImport(UIKit)
        let windowScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first
        return windowScene?.screen.bounds.width ?? .infinity
        #else
        return .infinity
        #endif
    }
}
