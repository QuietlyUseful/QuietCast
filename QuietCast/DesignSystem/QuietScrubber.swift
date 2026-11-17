import QuietCastCore
import SwiftUI

/// The one scrubber.
///
/// The two players had two unrelated ones: music used a stock SwiftUI `Slider`,
/// spoken audio a hand-rolled 38pt drag target with the chapter name inside the
/// track. They behaved differently under the finger, committed at different
/// moments, and neither gave any feedback that a seek had landed — so the same
/// gesture meant two things depending on what was playing.
///
/// This keeps the better half of each: the tall, chapter-titled bar from the
/// spoken player, because it is genuinely nicer to hit while walking, and the
/// commit-on-release behaviour from both, because seeking on every frame of a
/// drag hammers a streaming server.
struct QuietScrubber: View {
    /// Current position within the window, in seconds.
    let position: TimeInterval
    /// The window being scrubbed: a chapter for a book, the whole item for
    /// music. The caller decides which, because only it knows.
    let span: TimeInterval
    let accent: Color
    /// Drawn inside the track when there is one — a chapter name.
    var label: String?
    /// Called once, on release.
    let onSeek: (TimeInterval) -> Void

    @State private var dragFraction: Double?
    /// Where the playhead was when the finger went down, so the drag moves it
    /// from there rather than teleporting it to the touch.
    @State private var dragOrigin: Double?
    @GestureState private var isDragging = false

    /// The track, at rest and while being held.
    ///
    /// It grows under the finger, which is both the confirmation the gesture
    /// landed and the reason the thumb has somewhere to sit. Apple Music,
    /// Spotify and Amazon Music all do this; the previous version did not
    /// change at all while being dragged.
    private var trackHeight: CGFloat { isDragging ? 14 : 8 }

    /// A labelled scrubber keeps the old bar, because a chapter name has to go
    /// somewhere and there is no room for a second row.
    private var isLabelled: Bool { label != nil }

    private var fraction: Double {
        if let dragFraction { return dragFraction }
        guard span > 0 else { return 0 }
        return min(max(position / span, 0), 1)
    }

    var body: some View {
        VStack(spacing: QuietMetrics.Spacing.tight) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    if isLabelled {
                        labelledTrack(width: proxy.size.width)
                    } else {
                        plainTrack(width: proxy.size.width)
                    }
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                // A minimum distance, and only once the drag is clearly
                // horizontal. With `minimumDistance: 0` the scrubber claimed
                // every touch that started on it, so scrolling the player
                // scrubbed the book instead.
                .gesture(
                    DragGesture(minimumDistance: 8)
                        .updating($isDragging) { _, state, _ in state = true }
                        .onChanged { value in
                            guard abs(value.translation.width) > abs(value.translation.height) else { return }
                            // **Relative.** This used to be
                            // `value.location.x / width`, an absolute position —
                            // so touching the middle of a three-hour chapter and
                            // moving eight points threw playback into the middle
                            // of it. A scrubber drags the playhead it already
                            // has; it does not jump to the finger.
                            let origin = dragOrigin ?? fraction
                            if dragOrigin == nil { dragOrigin = origin }
                            let delta = value.translation.width / max(proxy.size.width, 1)
                            dragFraction = min(max(0, origin + delta), 1)
                        }
                        .onEnded { _ in
                            if let dragFraction {
                                onSeek(dragFraction * span)
                            }
                            dragFraction = nil
                            dragOrigin = nil
                        }
                )
            }
            .frame(height: isLabelled ? 38 : 24)
            // Neither scrubber confirmed a seek in any way. The lift is the
            // moment the position actually moves, so that is where the tick is.
            .sensoryFeedback(.selection, trigger: isDragging)
            .animation(.easeOut(duration: 0.15), value: fraction)
            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: isDragging)

            HStack {
                Text(Timecode.short(fraction * span))
                Spacer(minLength: 8)
                Text("-\(Timecode.short(max(0, span - fraction * span)))")
            }
            .font(QuietTypography.timecode)
            .monospacedDigit()
            .foregroundStyle(QuietColours.textSecondary)
        }
        .accessibilityElement()
        .accessibilityLabel(
            label.map { String(localized: "Position, \($0)") } ?? String(localized: "Position")
        )
        .accessibilityValue(Timecode.short(fraction * span))
        // Symmetric on purpose: matching the transport's 30-forward/10-back
        // meant a VoiceOver user who overshot could not get back with the same
        // number of swipes.
        //
        // **Proportional**, because a fixed 15s step is two different controls
        // depending on what is loaded: 8 % of a three-minute track, and 0.1 %
        // of a three-hour chapter — 1,200 swipes to cross the second one. A
        // twentieth of the span, floored at five seconds so a short track stays
        // seekable and capped so a long one does not become unusable in the
        // other direction.
        .accessibilityAdjustableAction { direction in
            let step = min(max(span / 20, 5), 300)
            let delta: TimeInterval = direction == .increment ? step : -step
            onSeek(min(max(0, fraction * span + delta), span))
        }
    }

    /// The music form: a slim bar with a thumb, the shape everyone recognises.
    @ViewBuilder
    private func plainTrack(width: CGFloat) -> some View {
        Capsule()
            .fill(QuietColours.textPrimary.opacity(0.16))
            .frame(height: trackHeight)

        Capsule()
            .fill(accent)
            .frame(width: max(trackHeight, width * fraction), height: trackHeight)

        // The thumb. There was none — nothing on the control said it could be
        // dragged, which is why it photographed as a progress bar.
        Circle()
            .fill(.white)
            .frame(width: isDragging ? 20 : 14, height: isDragging ? 20 : 14)
            .shadow(color: .black.opacity(0.22), radius: 4, y: 1)
            .offset(x: (width - (isDragging ? 20 : 14)) * fraction)
    }

    /// The spoken form: a tall bar with the chapter name inside it, kept because
    /// it is genuinely easier to hit while walking and the name has nowhere else
    /// to live. It gains the thumb too.
    @ViewBuilder
    private func labelledTrack(width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(QuietColours.surface)

        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(accent.opacity(0.35))
            .frame(width: width * fraction)

        Capsule()
            .fill(accent)
            .frame(width: 4, height: 30)
            .shadow(color: .black.opacity(0.2), radius: 3)
            .offset(x: min(max(0, width * fraction - 2), width - 4))

        if let label {
            Text(label)
                .font(QuietTypography.itemTitle)
                .foregroundStyle(QuietColours.textPrimary)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12)
                .lineLimit(1)
                // At an accessibility text size the chapter name used to
                // overflow the track at both ends and collide with the fill.
                .minimumScaleFactor(0.7)
        }
    }
}
