import QuietCastCore
import SwiftUI

/// In the mini player's place while a speaker has what the phone was playing:
/// what it is, where, and the way to bring it back (§3.101).
struct SpeakerBar: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @Environment(SpeakerStore.self) private var speakers
    /// Opens the speaker's controls.
    let open: () -> Void
    let refresh: () async -> Void
    let carryOnHere: () async -> Void

    var body: some View {
        if let handover = speakers.handover {
            HStack(spacing: QuietMetrics.Spacing.row) {
                // The name and the speaker are the way in to its controls, as
                // the mini player's are to the player. Combined inside the
                // button's label, which keeps the action.
                Button(action: open) {
                    HStack(spacing: QuietMetrics.Spacing.row) {
                        Image(systemName: "hifispeaker.fill")
                            .foregroundStyle(QuietColours.accent)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(handover.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(QuietColours.textPrimary)
                            Text("On \(handover.speakerName)")
                                .font(placement == .inline ? .caption2 : QuietTypography.caption)
                                .foregroundStyle(QuietColours.textSecondary)
                        }
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: QuietGlass.minimumHitTarget)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .combine)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows the speaker's controls")
                .accessibilityIdentifier("speakerControls")

                if placement != .inline {
                    Button {
                        QuietHaptics.toggle.play()
                        Task { await speakers.toggleSpeaker() }
                    } label: {
                        Image(systemName: handover.isPlaying ? "pause.fill" : "play.fill")
                            .foregroundStyle(QuietColours.textPrimary)
                            .quietHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(handover.isPlaying ? "Pause" : "Play")
                }
                Button {
                    QuietHaptics.selection.play()
                    Task { await carryOnHere() }
                } label: {
                    if speakers.isReturning {
                        ProgressView()
                    } else {
                        Text("Play here").font(.subheadline.weight(.semibold))
                            .foregroundStyle(QuietColours.accent)
                            // One line, at its own width: the title gives way.
                            .lineLimit(1)
                            .fixedSize()
                            .frame(minHeight: QuietGlass.minimumHitTarget)
                            .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("playHere")
                .disabled(speakers.isReturning)
            }
            // The capsule does not grow with its text; see `MiniPlayerBar`.
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .padding(.horizontal, QuietMetrics.Spacing.row)
            .contentShape(Rectangle())
            .contextMenu {
                Button("Speaker controls", systemImage: "slider.horizontal.3", action: open)
                Button("Play here", systemImage: "iphone") { Task { await carryOnHere() } }
                Button("Stop on \(handover.speakerName)", systemImage: "stop.fill", role: .destructive) {
                    Task { await speakers.stopSpeaker() }
                }
            }
            .task(id: handover.speakerID) {
                while !Task.isCancelled {
                    await refresh()
                    try? await Task.sleep(for: .seconds(10))
                }
            }
        }
    }
}
