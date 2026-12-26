import QuietCastCore
import SwiftUI

/// The speaker that has what the phone was playing: what it is on, the
/// controls a listener reaches for first, and the way back (§3.110).
///
/// Opened from `SpeakerBar`. It is not the player: the phone is playing
/// nothing, and everything here is a request to Music Assistant. So it draws
/// only what the speaker can be asked for, a volume slider only where the
/// speaker has a volume to set, and no scrubber, which would have to guess a
/// place it is told every few seconds.
struct SpeakerRemoteSheet: View {
    @Environment(SpeakerStore.self) private var speakers
    @Environment(ServerStore.self) private var servers
    @Environment(ListeningSettings.self) private var listening
    @Environment(\.dismiss) private var dismiss

    /// What the speaker is on, as the phone knows it: for its cover.
    let entry: () -> MediaEntry?
    let refresh: () async -> Void
    let carryOnHere: () async -> Void

    @State private var cover: URL?
    /// What the controls need, and what the sheet's own bars take: measured,
    /// so the sheet opens at the height that shows all of it and no taller.
    /// A fixed detent cut the last button off (the first photograph of this).
    @State private var contentHeight: CGFloat = 0
    @State private var barsHeight: CGFloat = 0

    private var detents: Set<PresentationDetent> {
        contentHeight > 0 ? [.height(contentHeight + barsHeight), .large] : [.medium, .large]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let handover = speakers.handover {
                    content(handover)
                        .padding(.horizontal, QuietMetrics.screenInset)
                        .padding(.vertical, QuietMetrics.Spacing.section)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { contentHeight = $0 }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onGeometryChange(for: CGFloat.self) { ($0.safeAreaInsets.top + $0.safeAreaInsets.bottom).rounded(.up) } action: { barsHeight = $0 }
            .quietSheetGround()
            .navigationTitle(speakers.handover?.speakerName ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents(detents)
        // The speaker went on to something else, or it came back here.
        .onChange(of: speakers.handover == nil) { _, isGone in
            if isGone { dismiss() }
        }
        .task(id: speakers.handover?.itemID) {
            guard let artwork = entry()?.artwork else { return cover = nil }
            cover = await servers.artworkURL(for: artwork, size: 300)
        }
        .task(id: speakers.handover?.speakerID) {
            while !Task.isCancelled {
                await refresh()
                await speakers.refreshVolume()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func content(_ handover: Handover) -> some View {
        let accent = QuietAccent(handover.kind).colour
        return VStack(spacing: QuietMetrics.Spacing.shelf) {
            HStack(spacing: QuietMetrics.Spacing.row) {
                QuietArtwork(
                    url: cover,
                    title: handover.title,
                    kind: handover.kind,
                    edge: Self.coverEdge,
                    cornerRadius: QuietMetrics.Radius.forArtwork(edge: Self.coverEdge)
                )
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(handover.title)
                        .font(QuietTypography.itemTitle)
                        .foregroundStyle(QuietColours.textPrimary)
                        .lineLimit(3)
                    Label {
                        Text("On \(handover.speakerName)")
                    } icon: {
                        Image(systemName: "hifispeaker.fill")
                    }
                    .font(QuietTypography.itemSubtitle)
                    .foregroundStyle(QuietColours.textSecondary)
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }

            transport(handover, accent: accent)

            if let volume = speakers.handoverVolume {
                volumeSlider(volume, accent: accent)
            }

            VStack(spacing: QuietMetrics.Spacing.row) {
                Button {
                    QuietHaptics.selection.play()
                    Task { await carryOnHere() }
                } label: {
                    ZStack {
                        if speakers.isReturning {
                            ProgressView().tint(.white)
                        } else {
                            Label("Play here", systemImage: "iphone")
                                .labelStyle(.titleAndIcon)
                                .font(QuietTypography.itemTitle)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 46)
                }
                .buttonStyle(.glassProminent)
                .tint(accent)
                .disabled(speakers.isReturning)
                .accessibilityIdentifier("remotePlayHere")

                Button(role: .destructive) {
                    QuietHaptics.selection.play()
                    Task { await speakers.stopSpeaker() }
                } label: {
                    Label("Stop on \(handover.speakerName)", systemImage: "stop.fill")
                        .labelStyle(.titleAndIcon)
                        .font(QuietTypography.itemTitle)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: 46)
                }
                .buttonStyle(.glass)
                // The kind's colour, as everything else here: the app's own
                // blue beside a book's violet read as a second, unrelated action.
                .tint(accent)
                .disabled(speakers.isReturning)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: speakers.handoverVolume == nil)
    }

    private static let coverEdge: CGFloat = 88

    /// The players' own transport, asked of the speaker: the same glyphs, the
    /// same disc, and for a book the listener's own skip lengths.
    private func transport(_ handover: Handover, accent: Color) -> some View {
        HStack(spacing: 28) {
            if handover.movesByTrack {
                moveButton("backward.end.fill", label: "Previous track", size: 24, move: .previous)
            } else {
                moveButton(
                    ListeningSettings.backSymbol(listening.skipBackSeconds),
                    label: "Skip back \(Int(listening.skipBackSeconds)) seconds",
                    size: 28,
                    move: .skip(seconds: -Int(listening.skipBackSeconds))
                )
            }

            Button {
                QuietHaptics.toggle.play()
                Task { await speakers.toggleSpeaker() }
            } label: {
                Image(systemName: handover.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 30, weight: .medium))
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(.white)
                    .frame(width: 72, height: 72)
                    .background(accent, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.quietPress)
            .shadow(color: accent.opacity(0.35), radius: 12, y: 5)
            .accessibilityLabel(handover.isPlaying ? "Pause" : "Play")
            .accessibilityIdentifier("remotePlayPause")

            if handover.movesByTrack {
                moveButton("forward.end.fill", label: "Next track", size: 24, move: .next)
            } else {
                moveButton(
                    ListeningSettings.forwardSymbol(listening.skipForwardSeconds),
                    label: "Skip forward \(Int(listening.skipForwardSeconds)) seconds",
                    size: 28,
                    move: .skip(seconds: Int(listening.skipForwardSeconds))
                )
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func moveButton(
        _ symbol: String,
        label: LocalizedStringResource,
        size: CGFloat,
        move: SpeakerMove
    ) -> some View {
        Button {
            QuietHaptics.toggle.play()
            Task {
                await speakers.moveSpeaker(move)
                // A track's name follows a moment after the command.
                guard move == .next || move == .previous else { return }
                try? await Task.sleep(for: .seconds(1))
                await refresh()
            }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: size))
                .foregroundStyle(QuietColours.textPrimary)
                .quietHitTarget()
        }
        .buttonStyle(.quietPress)
        .accessibilityLabel(Text(label))
    }

    /// The speaker's volume, not the phone's: `QuietVolumeSlider` is the
    /// system's and moves this iPhone. Drawn the same way so the two read as
    /// one control in two places.
    private func volumeSlider(_ volume: Int, accent: Color) -> some View {
        HStack(spacing: QuietMetrics.Spacing.row) {
            Image(systemName: "speaker.fill")
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
                .accessibilityHidden(true)
            Slider(
                value: Binding(
                    get: { Double(volume) },
                    set: { speakers.setSpeakerVolume(Int($0.rounded())) }
                ),
                in: 0...100,
                step: 1
            )
            .tint(accent)
            .frame(minHeight: QuietGlass.minimumHitTarget)
            .accessibilityLabel("Volume")
            .accessibilityIdentifier("remoteVolume")
            Image(systemName: "speaker.wave.3.fill")
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
                .accessibilityHidden(true)
        }
    }
}
