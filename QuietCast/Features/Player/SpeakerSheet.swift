import QuietCastCore
import SwiftUI

/// Where this plays: the phone's own outputs, and the speakers Music Assistant
/// has (§3.101).
///
/// One sheet behind one button. A second button beside AirPlay would have been
/// a seventh in the book player's row, which wraps at that and takes the height
/// from the cover; and "where does this come out" is one question.
struct SpeakerSheet: View {
    @Environment(SpeakerStore.self) private var speakers: SpeakerStore?
    let controller: PlaybackController
    let accent: Color
    /// Once a speaker has taken over.
    var onHandedOver: (Speaker) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            List {
                Section("This iPhone") {
                    HStack {
                        Text("AirPlay and Bluetooth")
                            .foregroundStyle(QuietColours.textPrimary)
                            .accessibilityHidden(true)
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
            .navigationTitle("Play on")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .refreshable { await speakers?.refresh() }
            .task { await speakers?.refresh() }
        }
        .presentationDetents([.medium, .large])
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

/// The output button in both players: the system's own picker, or, with Music
/// Assistant connected, the sheet that holds it and the speakers.
struct PlayerOutputButton: View {
    @Environment(SpeakerStore.self) private var speakers: SpeakerStore?
    let accent: Color
    let choose: () -> Void

    var body: some View {
        if speakers?.isConnected == true {
            PlayerAction.icon("hifispeaker", label: "Play on a speaker", accent: accent, action: choose)
        } else {
            QuietRoutePicker.control(tint: QuietColours.textPrimary)
                .quietGlassControl(in: Circle())
        }
    }
}
