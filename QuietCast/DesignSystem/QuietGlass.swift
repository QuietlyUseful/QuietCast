import SwiftUI

/// Liquid Glass surfaces.
///
/// The Claude Design project predates the material: it drew chrome as flat fills
/// with hairline borders (`#12141a` tab bar, `#181b21` mini player, `#1e2229`
/// controls). On iOS 26 those are glass, so the flat values are overridden here.
///
/// The distinction that matters, and the reason this file exists rather than a
/// `.glassEffect` sprinkled at each call site:
///
/// - **Control layer** — tab bar, mini player, player transport, floating
///   buttons, toolbar items. These float *above* content and take glass. They
///   have no fixed colour; they refract whatever scrolls beneath them.
/// - **Content layer** — cards, rows, grid cells, artwork tiles. These *are* the
///   content. They stay opaque (`QuietColours.surface`). Glass on content reads
///   as noise, hurts text contrast, and is explicitly not what the material is
///   for.
///
/// Use `quietGlassControl` for the first and `quietCard` for the second.
enum QuietGlass {

    /// Corner radius for a glass container that is not a capsule.
    static let containerRadius: CGFloat = 22

    /// Minimum hit target. The mock has several 24pt icon buttons; iOS requires
    /// 44pt, so controls built here are floored at this size.
    static let minimumHitTarget: CGFloat = 44
}

extension View {

    /// Glass for something in the control layer.
    ///
    /// - Parameters:
    ///   - shape: defaults to a capsule, the iOS 26 house style for controls.
    ///   - tint: an accent to push through the material. Pass `nil` for neutral
    ///     glass, which is the right default — tint is for controls that carry
    ///     the accent of what is playing.
    ///   - interactive: `true` makes the material respond to touch with the
    ///     system's own scale-and-shimmer. Use it for anything tappable.
    func quietGlassControl(
        in shape: some Shape = Capsule(),
        tint: Color? = nil,
        interactive: Bool = true
    ) -> some View {
        glassEffect(
            Glass.regular
                .tint(tint)
                .interactive(interactive),
            in: shape
        )
    }

    /// The one action of an empty state: prominent, and a full-size target.
    ///
    /// `.glassProminent` alone is about 29 points high at the usual text
    /// size, under an explanation whose whole point is that button. In one
    /// place, so "Connect a server" is the same button on Home, in the
    /// Library and in Search.
    func quietEmptyStateAction() -> some View {
        buttonStyle(.glassProminent)
            .controlSize(.large)
    }

    /// An opaque content card. Deliberately *not* glass — see `QuietGlass`.
    ///
    /// Replaces the mock's `background:#1e2229; border:1px solid #3a4452`. The
    /// hairline is kept, at hairline width rather than a full point, because it
    /// is what separates a card from the page ground in dark mode where the two
    /// tones are close.
    func quietCard(cornerRadius: CGFloat = 16) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return background(QuietColours.surface, in: shape)
            .overlay {
                shape.strokeBorder(QuietColours.separator, lineWidth: 1 / 3)
            }
    }

    /// The app's own ground behind a list in a sheet that covers only part of
    /// the screen.
    ///
    /// Left to the system, a half-height sheet is glass on iOS 26 and 27, and
    /// whatever is underneath shows through its rows: over a player that is
    /// the accent-coloured play button, glowing through the middle of the
    /// sleep timer's and the chapter list's text. The speed sheet beside them
    /// already drew a solid ground, so the three sheets opened from one row of
    /// controls did not match each other either.
    ///
    /// On the list, inside the sheet's `NavigationStack`.
    func quietSheetGround() -> some View {
        scrollContentBackground(.hidden)
            .background(QuietColours.background.ignoresSafeArea())
    }

    /// Makes a whole row tappable, not just the pixels its content happens to
    /// cover.
    ///
    /// `buttonStyle(.plain)` is used throughout this app to stop SwiftUI tinting
    /// row content blue, but it also stops the button claiming any area its
    /// label does not draw in. A row built as `HStack { icon; text; Spacer();
    /// chevron }` therefore had **two dead zones** — the gap the `Spacer` opens
    /// between the text and the chevron, and the row's own vertical padding —
    /// and tapping either did nothing. It looks like one target and behaves like
    /// three.
    ///
    /// Applied to the row's content rather than to the `Button`, so the shape
    /// covers the padding as well.
    func quietTappableRow(alignment: Alignment = .leading) -> some View {
        frame(maxWidth: .infinity, alignment: alignment)
            .contentShape(Rectangle())
    }

    /// The whole 44 point square round a symbol drawn smaller than it, for
    /// VoiceOver as well as for a finger.
    ///
    /// `.frame(width: 44, height: 44)` on its own already took a tap anywhere
    /// in the square (`AccessibilityAuditUITests` taps the margin to check),
    /// but VoiceOver framed the glyph alone: Apple's accessibility audit
    /// measured the player's Next track at 22 by 18 points and Close player
    /// at 16 by 9, and that is what a listener exploring the screen by touch
    /// had to find. The accessibility shape is what VoiceOver frames.
    func quietHitTarget() -> some View {
        frame(width: QuietGlass.minimumHitTarget, height: QuietGlass.minimumHitTarget)
            .contentShape([.interaction, .accessibility], Rectangle())
    }

    /// At least 44 points each way, for a finger and for VoiceOver, without
    /// changing the size the view is laid out at: for a one-line text button
    /// in a row whose height is not its own to set, such as "See all" beside
    /// a section's heading, which was a target 16 points tall.
    func quietMinimumTarget() -> some View {
        contentShape([.interaction, .accessibility], MinimumTargetShape())
    }
}

/// A view's own rectangle, grown about its middle to the minimum hit target
/// where it is smaller.
///
/// It reaches past the view's frame, so it takes taps from whatever is there:
/// keep what it wraps clear of neighbours with taps of their own. One version
/// of the player's titles grew its lower line into the "Streaming" line, and
/// lost the tap to it (state-of-the-app §3.72).
private struct MinimumTargetShape: Shape {
    func path(in rect: CGRect) -> Path {
        let width = max(rect.width, QuietGlass.minimumHitTarget)
        let height = max(rect.height, QuietGlass.minimumHitTarget)
        return Path(CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height))
    }
}
