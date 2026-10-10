import SwiftUI

/// A player's cover above its controls, with the cover given whatever height
/// the controls leave.
///
/// Both players are a cover followed by everything else, inside a scroll view
/// that should only ever scroll at an accessibility text size or on the
/// smallest phone. The cover used to take a fixed share of the screen's height
/// (36 %), a number chosen when there were fewer rows beneath it. A volume
/// slider was added later and the whole player stopped fitting a 6.3 inch
/// phone: the last row of controls sat past the bottom of the screen until the
/// listener scrolled a now-playing screen, on iOS 26.0 and 27.0 alike (seen on
/// simulators, 2026-10-02). A share of the height is a guess about the height
/// of every other row, at every text size, on every release, and each row
/// added since made the guess more wrong.
///
/// So this measures. The controls are asked how tall they are at the width on
/// offer, and the cover gets what is left of `fitting`, between a floor and a
/// ceiling. One pass, no state, nothing to settle on a second frame.
///
/// Takes exactly two subviews: the cover, then the controls. The cover must be
/// willing to take the size it is proposed, which `QuietArtwork` is when it is
/// given no `edge`.
struct QuietCoverStack: Layout {
    /// The height the whole stack should fit within when it can: the visible
    /// height of the scroll view this sits in, which proposes none of its own.
    var fitting: CGFloat
    /// Between the cover and the controls.
    var spacing: CGFloat
    var minimumCover: CGFloat = QuietMetrics.Artwork.playerMinimum
    var maximumCover: CGFloat = QuietMetrics.Artwork.player

    /// The cover's edge, from what the controls leave.
    ///
    /// Static and pure so the rule can be tested without a screen: never wider
    /// than the space on offer, never taller than what is left, and never
    /// smaller than the floor, below which the stack is allowed to outgrow
    /// `fitting` and scroll.
    static func coverEdge(
        width: CGFloat,
        fitting: CGFloat,
        controlsHeight: CGFloat,
        spacing: CGFloat,
        minimum: CGFloat = QuietMetrics.Artwork.playerMinimum,
        maximum: CGFloat = QuietMetrics.Artwork.player
    ) -> CGFloat {
        let left = fitting - controlsHeight - spacing
        return max(minimum, min(maximum, min(width, left)))
    }

    private func measure(width: CGFloat, subviews: Subviews) -> (cover: CGFloat, controls: CGSize) {
        guard subviews.count == 2 else { return (minimumCover, .zero) }
        let controls = subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil))
        let cover = Self.coverEdge(
            width: width,
            fitting: fitting,
            controlsHeight: controls.height,
            spacing: spacing,
            minimum: minimumCover,
            maximum: maximumCover
        )
        return (cover, controls)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        // A scroll view proposes a width and no height. With no width either
        // there is nothing to fit to, so the controls say how wide they are.
        let width = proposal.width ?? subviews[1].sizeThatFits(.unspecified).width
        let measured = measure(width: width, subviews: subviews)
        return CGSize(width: width, height: measured.cover + spacing + measured.controls.height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard subviews.count == 2 else { return }
        let measured = measure(width: bounds.width, subviews: subviews)
        subviews[0].place(
            at: CGPoint(x: bounds.midX, y: bounds.minY),
            anchor: .top,
            proposal: ProposedViewSize(width: measured.cover, height: measured.cover)
        )
        subviews[1].place(
            at: CGPoint(x: bounds.midX, y: bounds.minY + measured.cover + spacing),
            anchor: .top,
            proposal: ProposedViewSize(width: bounds.width, height: measured.controls.height)
        )
    }
}
