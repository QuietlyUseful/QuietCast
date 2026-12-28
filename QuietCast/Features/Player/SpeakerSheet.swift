import QuietCastCore
import SwiftUI

/// Where this plays, and how loud: the phone's volume, its own outputs, and
/// the speakers Music Assistant has (§3.101).
///
/// One sheet behind one button, in the player's bar since 1.4: "where does
/// this come out" is one question. The volume slider is here and no longer
/// on the player, where it was a row of the screen's height for something
/// the phone's own buttons do. A speaker's own volume is in its controls
/// (`SpeakerRemoteSheet`), where it can be set.
struct SpeakerSheet: View {
    @Environment(SpeakerStore.self) private var speakers: SpeakerStore?
    let controller: PlaybackController
    let accent: Color
    /// Once a speaker has taken over.
    var onHandedOver: (Speaker) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var failure: String?

    /// Half a screen holds the volume, the phone's own row and the first
    /// speakers at ordinary text sizes. At an accessibility size it held the
    /// first two and none of the speakers, with nothing but a clipped heading
    /// to say there were any (the large tour, 28 December): there the sheet
    /// opens whole.
    private var heights: Set<PresentationDetent> {
        textSize.isAccessibilitySize ? [.large] : [.medium, .large]
    }

    var body: some View {
        NavigationStack {
            List {
                // Not through CarPlay, where the car sets the volume and the
                // system slider hides itself (`PlaybackController.phoneSetsVolume`).
                if controller.phoneSetsVolume {
                    Section("Volume") {
                        QuietVolumeSlider(tint: accent)
                            .accessibilityIdentifier("output.volume")
                    }
                }
                Section("This iPhone") {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("AirPlay and Bluetooth")
                                .foregroundStyle(QuietColours.textPrimary)
                                .accessibilityHidden(true)
                            // What it is coming out of now, when that is not
                            // the phone: Core's, kept on a route change, so
                            // nothing here asks the audio session.
                            if let output = controller.outputName {
                                Text(output)
                                    .font(QuietTypography.caption)
                                    .foregroundStyle(QuietColours.textSecondary)
                                    .lineLimit(1)
                                    .accessibilityLabel(Text("Playing on \(output)"))
                            }
                        }
                        Spacer()
                        QuietRoutePicker.control(tint: accent)
                    }
                }
                if let speakers {
                    if let failure {
                        Section {
                            Label(failure, systemImage: "exclamationmark.triangle.fill")
                                .font(QuietTypography.itemSubtitle)
                                .foregroundStyle(QuietColours.textPrimary)
                        }
                    }
                    list(speakers)
                }
            }
            .quietSheetGround()
            .navigationTitle("Output")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .refreshable { await speakers?.refresh() }
            .task { await speakers?.refresh() }
        }
        .presentationDetents(heights)
        .interactiveDismissDisabled(speakers?.sendingTo != nil)
    }

    @ViewBuilder
    private func list(_ speakers: SpeakerStore) -> some View {
        Section {
            ForEach(speakers.available) { speaker in
                Button { send(to: speaker, using: speakers) } label: { row(speaker, isSending: speakers.sendingTo == speaker.id) }
                    .buttonStyle(.plain)
                    .disabled(speakers.sendingTo != nil)
            }
            if speakers.available.isEmpty {
                if speakers.isRefreshing {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Text(speakers.problem?.message ?? String(localized: "No speakers are available in Music Assistant."))
                        .font(QuietTypography.itemSubtitle)
                        .foregroundStyle(QuietColours.textSecondary)
                }
            }
        } header: {
            Text(verbatim: "Music Assistant")
        } footer: {
            if !speakers.available.isEmpty {
                Text("Playback carries on from the same place on the speaker, and stops on this iPhone.")
            }
        }
        if !speakers.offline.isEmpty {
            Section("Offline") {
                ForEach(speakers.offline) { speaker in
                    Text(speaker.name).foregroundStyle(QuietColours.textSecondary)
                }
            }
        }
    }

    private func row(_ speaker: Speaker, isSending: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "hifispeaker.fill")
                .foregroundStyle(accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(speaker.name).foregroundStyle(QuietColours.textPrimary)
                // Said before it is replaced: it may be someone else's.
                if speaker.isPlaying {
                    Text(speaker.nowPlaying.map { String(localized: "Playing \($0)") } ?? String(localized: "Playing something else"))
                        .font(QuietTypography.caption)
                        .foregroundStyle(QuietColours.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if isSending { ProgressView() }
        }
        .quietTappableRow()
    }

    private func send(to speaker: Speaker, using speakers: SpeakerStore) {
        failure = nil
        QuietHaptics.selection.play()
        Task {
            do {
                try await speakers.play(on: speaker, from: controller)
                QuietHaptics.success.play()
                onHandedOver(speaker)
            } catch {
                QuietHaptics.failure.play()
                failure = (error as? SpeakerError ?? .unreachable).message
            }
        }
    }
}
