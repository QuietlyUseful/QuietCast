import SwiftUI

/// A title that scrolls itself when it does not fit, and truncates when it does.
///
/// SwiftUI has no primitive for this, which is why the app truncated
/// everywhere — the mini player, both players, Up Next. "I'm Glad My Mom D…" is
/// a real title in the test library and it is unreadable in every one of those
/// places.
///
/// Four things make a marquee correct rather than merely animated, and each of
/// them is a bug if it is missed:
///
/// 1. **It only moves when the text actually overflows.** A short title that
///    slides is a distraction with nothing to show. The width is measured, not
///    guessed from a character count — the same string is a different width in
///    every Dynamic Type size.
/// 2. **Reduce Motion turns it off entirely**, back to truncation. A looping
///    horizontal slide on a screen someone is looking at for hours is exactly
///    the motion that setting exists to stop. It does not become a slower
///    marquee; it stops being one.
/// 3. **VoiceOver reads the whole string once.** The animation is decoration
///    over a label that was always complete, so the accessibility value is the
///    text and the moving copies are hidden. Two visible copies of a title
///    would otherwise be read twice.
/// 4. **It restarts when the text changes.** These sit in reused cells and in a
///    player whose title changes under it, and a marquee that kept its old
///    phase would scroll a new title in from halfway through.
///
/// It also pauses when the view is not on screen: `.task` is cancelled on
/// disappear, so a marquee behind a sheet is not animating a view nobody can
/// see.
struct QuietMarquee: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let text: String
    var font: Font = QuietTypography.itemTitle
    var colour: Color = QuietColours.textPrimary
    /// Gap between the end of the text and the start of its repeat, so the loop
    /// reads as a gap rather than as the title running into itself.
    var spacing: CGFloat = 44
    /// Points per second. Slow enough to read at a glance, which is the only
    /// speed worth having — a marquee you have to watch is worse than
    /// truncation.
    var speed: Double = 26
    /// How long the start of the title is held still before the scroll begins,
    /// and again at each loop. Without it the first word is already moving
    /// before anyone has looked at it.
    var settleDelay: Duration = .seconds(1.6)
    /// Where the text sits when it *does* fit. A player title is centred under
    /// its cover; a row title is not. Ignored once it is scrolling, which can
    /// only begin from the leading edge.
    var alignment: Alignment = .leading
    /// A hard ceiling on how wide this can ever report itself to whatever
    /// contains it. `nil` — the default — leaves it free to take whatever an
    /// ancestor proposes, which is correct wherever this is the *only*
    /// flexible content competing for space, such as a title stacked above a
    /// scrubber.
    ///
    /// Pass one wherever this sits inside an `HStack` next to fixed-size
    /// siblings instead, such as a cover and transport buttons. The label
    /// behind the scrolling animation is deliberately measured at its own
    /// full, untruncated width — it has to be, both to know how far to
    /// scroll and to reveal the whole string as it slides — and *no*
    /// wrapping `.frame` can shrink that reported width back down once a
    /// title is long enough to be scrolling at all; it can only choose where
    /// the resulting overflow lands. Left to negotiate on its own, an
    /// `HStack` gave it that space anyway, at its siblings' total expense —
    /// not shrunk, absent entirely, on any title long enough to scroll.
    /// The caller is the only one who actually knows how much is left once
    /// its own fixed content is accounted for, so the caller has to say so.
    var maxWidth: CGFloat? = nil

    @State private var textWidth: CGFloat = 0
    @State private var containerWidth: CGFloat = 0
    @State private var offset: CGFloat = 0
    /// Which cycle `offset` belongs to — see `phase`.
    @State private var offsetOwner: String = ""

    private var overflows: Bool {
        // A point of slack: a title that overflows by less than that gains
        // nothing from scrolling and would jitter between the two states as the
        // layout settles.
        textWidth > containerWidth + 1
    }

    private var isAnimated: Bool { overflows && !reduceMotion }

    var body: some View {
        content
            // The whole thing is one element carrying the complete string.
            // Without this VoiceOver reads the title twice, once per copy.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
    }

    @ViewBuilder
    private var content: some View {
        if isAnimated {
            scrolling
        } else {
            // The measured, non-scrolling case — and the Reduce Motion case,
            // which is deliberately identical to it.
            label
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: maxWidth ?? .infinity, alignment: alignment)
                .background(widthReader)
        }
    }

    /// The offset actually drawn, which is the stored one **only while it still
    /// belongs to what is on screen**.
    ///
    /// `offset` is `@State`, so it survives a new `text` arriving: SwiftUI
    /// reuses the view. `.task(id: cycleKey)` resets it, but a task runs
    /// *after* the render that changed the text, so the new title got at least
    /// one frame at the old title's phase — and the old phase can be most of a
    /// cycle to the left. A long title scrolled near its end, replaced by a
    /// short one, puts the whole of the short one off the leading edge: the
    /// mini player's title is simply **not there**, and then a frame later it
    /// is. Reported as "I still got the blank name for the title but then it
    /// came up as normal", with the title's whole line empty between the cover
    /// and the play button.
    ///
    /// Gating on the cycle rather than resetting after it closes the frame
    /// entirely: a phase from another cycle is never drawn, whatever order the
    /// measurement, the task and the render happen to arrive in.
    static func phase(offset: CGFloat, owner: String, current: String, distance: CGFloat) -> CGFloat {
        guard owner == current, offset.isFinite, distance > 0 else { return 0 }
        // Belt and braces, and cheap: an animation that is still running from a
        // cancelled cycle keeps driving `offset`, and task cancellation does
        // not stop it. Outside one cycle there is nothing to draw.
        return min(0, max(offset, -distance))
    }

    private var scrolling: some View {
        MarqueeTrack(
            text: text,
            font: font,
            colour: colour,
            spacing: spacing,
            offset: Self.phase(
                offset: offset,
                owner: offsetOwner,
                current: cycleKey,
                distance: textWidth + spacing
            ),
            maxWidth: maxWidth,
            cycle: textWidth + spacing
        )
        // Not `.animation(...)`, which would also animate the jump back to
        // zero — the reset has to be instantaneous or the title visibly slides
        // backwards at the end of every loop.
        .task(id: cycleKey) { await run() }
        .background(widthReader)
    }

    private var label: some View {
        Text(text)
            .font(font)
            .foregroundStyle(colour)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    /// Caps a measured container width at the real screen width, as a floor
    /// under `maxWidth` above rather than a replacement for it: a caller
    /// that has not measured its own siblings yet, or has none, still gets
    /// *some* bound before the ancestor's real proposal has necessarily
    /// been observed. This only ever adjusts a `@State` number this view
    /// reads back from itself — never a size SwiftUI negotiates with a
    /// sibling — so, unlike `maxWidth`, it is always safe on its own.
    private static func clampedWidth(_ measured: CGFloat) -> CGFloat {
        min(measured, QuietMetrics.screenWidth)
    }

    /// Restarts the animation whenever anything that changes its geometry
    /// changes. Cell reuse hands this view a new `text` with the old `offset`
    /// still applied, and a Dynamic Type change alters the width without
    /// touching the string.
    private var cycleKey: String {
        "\(text)|\(Int(textWidth))|\(Int(containerWidth))|\(reduceMotion)"
    }

    /// Measures both the container and the text.
    ///
    /// In a `background`, so measuring cannot influence what is being measured
    /// — the mistake that makes a self-sizing marquee grow its parent until the
    /// row is as wide as the longest title in the list.
    private var widthReader: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear { containerWidth = Self.clampedWidth(proxy.size.width) }
                .onChange(of: proxy.size.width) { _, new in containerWidth = Self.clampedWidth(new) }
                .background(
                    Text(text)
                        .font(font)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { textWidth = $0 }
                )
        }
        .accessibilityHidden(true)
    }

    /// The moving part, with its phase passed in rather than held.
    ///
    /// Split out of `scrolling` so a test can render the thing that was
    /// actually wrong at a chosen point in the cycle. The phase lives in
    /// `@State` driven by an animation, which no renderer can step, so as long
    /// as the layout and the offset were one expression there was no way to
    /// look at the frame anybody was complaining about.
    struct MarqueeTrack: View {
        let text: String
        let font: Font
        let colour: Color
        let spacing: CGFloat
        let offset: CGFloat
        let maxWidth: CGFloat?
        /// How far the text travels before it is back where it began, when
        /// the caller knows: the leading fade lifts again over the last of
        /// it, so the loop point does not show as a letter brightening.
        var cycle: CGFloat? = nil

        var body: some View {
            HStack(spacing: spacing) {
                label
                // The second copy is what makes the loop seamless: by the time
                // the first has left, the second is where it started.
                label.accessibilityHidden(true)
            }
            .offset(x: offset)
            .frame(maxWidth: maxWidth ?? .infinity, alignment: .leading)
            .clipped()
            .mask { EdgeFade(offset: offset, cycle: cycle) }
        }

        /// How much of each end fades out.
        static let fadeWidth: CGFloat = 14

        /// How far the leading edge has faded, from none to all, for a phase.
        ///
        /// **None at rest.** A title holds still at its start before it
        /// moves, and that is when it is read: its first letter is whole
        /// then, and fades only once the text has begun to leave. And none
        /// again as the cycle closes, when the second copy's first letter is
        /// arriving where the first one began.
        static func leadingFade(offset: CGFloat, cycle: CGFloat? = nil) -> Double {
            var travelled = -offset
            if let cycle, cycle > 0 { travelled = min(travelled, cycle + offset) }
            return Double(min(1, max(0, travelled / fadeWidth)))
        }

        /// Text that slides out of sight fades at the edge it leaves by and
        /// the edge it arrives at. Clipped square, a letter was cut in half
        /// down a hard line in the middle of the player (2026-12-27).
        ///
        /// **`Animatable`, so the fade follows the text.** The phase is set
        /// once, inside `withAnimation`, to the end of the cycle. A colour
        /// worked out from it in `body` is worked out for the end, and
        /// SwiftUI then blends towards that colour over the whole scroll,
        /// half a minute for a long title: the first version left the edge
        /// as hard as before for the seconds anyone looks at it, and only
        /// the picture said so. Animatable data is the phase on each frame.
        private struct EdgeFade: View, Animatable {
            var offset: CGFloat
            let cycle: CGFloat?

            // `nonisolated`, as the protocol asks: SwiftUI reads and writes
            // this where it pleases, and it is one number.
            nonisolated var animatableData: CGFloat {
                get { offset }
                set { offset = newValue }
            }

            var body: some View {
                HStack(spacing: 0) {
                    LinearGradient(
                        colors: [
                            .black.opacity(1 - MarqueeTrack.leadingFade(offset: offset, cycle: cycle)),
                            .black,
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: MarqueeTrack.fadeWidth)
                    Rectangle().fill(.black)
                    LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .leading, endPoint: .trailing)
                        .frame(width: MarqueeTrack.fadeWidth)
                }
            }
        }

        private var label: some View {
            Text(text)
                .font(font)
                .foregroundStyle(colour)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func run() async {
        // Unanimated, and before anything else. An animation started by the
        // previous cycle is still running — cancelling the task that started it
        // does not stop it — so a plain assignment here would be blended into
        // whatever that one is still driving towards.
        var reset = Transaction()
        reset.disablesAnimations = true
        withTransaction(reset) {
            offset = 0
            offsetOwner = cycleKey
        }
        guard isAnimated else { return }

        let distance = textWidth + spacing
        let duration = Double(distance) / speed

        while !Task.isCancelled {
            try? await Task.sleep(for: settleDelay)
            guard !Task.isCancelled else { return }

            withAnimation(.linear(duration: duration)) {
                offset = -distance
            }
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }

            // Unanimated, so the second copy — now exactly where the first
            // began — becomes the first without anything appearing to move.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { offset = 0 }
        }
    }
}
