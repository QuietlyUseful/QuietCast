import SwiftUI
import QuietCastCore

struct ListeningControlsSettingsView: View {
    @Environment(ListeningSettings.self) private var listening

    var body: some View {
        @Bindable var listening = listening
        return List {
            Section("Skip controls") {
                Stepper("Skip forward: \(Int(listening.skipForwardSeconds))s", value: $listening.skipForwardSeconds, in: ListeningSettings.forwardRange, step: 5)
                Stepper("Skip back: \(Int(listening.skipBackSeconds))s", value: $listening.skipBackSeconds, in: ListeningSettings.backRange, step: 5)
                skipPreviewStrip
            }
            Section {
                // A `Picker` cannot express a continuous value, and a wheel of
                // fifty-one speeds would be worse than the eight-item list this
                // replaced. A stepper reads the number out and moves by one
                // step, which is the whole interaction here.
                Stepper(value: defaultSpeedSteps, in: speedStepRange) {
                    LabeledContent("Default speed", value: listening.defaultSpeed.label)
                }
                .accessibilityValue(listening.defaultSpeed.label)
            } header: {
                Text("Playback")
            } footer: {
                // Says which things keep a speed of their own, because music
                // does not (`SpeedMemory`): "set it just for that item" was
                // false for an album, which starts at this one every time.
                Text("What everything starts at. Change the speed while a book or an episode is playing and it is kept for that book, or for that show.")
            }

            Section {
                Toggle("Level the volume of music", isOn: levelsVolume)
            } header: {
                Text("Music")
            } footer: {
                // Says what it cannot do, because a listener who turns it on
                // for one quiet album would otherwise think it was broken.
                Text("Plays tracks at a similar loudness, using the levels your Navidrome server has read from your files. Loud tracks are turned down; a track with no level saved plays as it is. An album played in order keeps its own quiet and loud songs.")
            }

            Section {
                Toggle("Shake for more time", isOn: $listening.shakeExtendsSleep)
            } header: {
                Text("Sleep timer")
            } footer: {
                Text("As the sleep timer fades out, shake your iPhone to bring the sound back and carry on for ten more minutes.")
            }

            Section {
                Toggle("Carry on in the car", isOn: $listening.resumesInCar)
            } header: {
                Text("In the car")
            } footer: {
                // Both limits are stated because both are the difference between
                // a feature and an annoyance, and neither is visible from the
                // switch itself.
                Text("Connecting to CarPlay or a Bluetooth car stereo picks up whatever you were last listening to — a book or episode at the position you left, an album or playlist at the track. It never interrupts audio that is already playing. CarPlay carries on however long it has been; after twelve hours, a Bluetooth stereo loads what you were on without starting it.")
            }
        }
        .quietSettingsScreen(title: "Listening")
    }

    /// The speed as a whole number of steps, which is what `Stepper` can bind
    /// to. Going through `PlaybackSpeed` on the way back keeps the clamping and
    /// quantisation in one place.
    private var defaultSpeedSteps: Binding<Int> {
        Binding(
            get: { Int((listening.defaultSpeed.rawValue / PlaybackSpeed.step).rounded()) },
            set: { listening.defaultSpeed = PlaybackSpeed(Double($0) * PlaybackSpeed.step) }
        )
    }

    /// Levelling is a mode in Core, with room for more than one; the screen
    /// offers the one that is right for nearly everyone as a switch.
    private var levelsVolume: Binding<Bool> {
        Binding(
            get: { listening.volumeLevelling != .off },
            set: { listening.volumeLevelling = $0 ? .automatic : .off }
        )
    }

    private var speedStepRange: ClosedRange<Int> {
        Int((PlaybackSpeed.range.lowerBound / PlaybackSpeed.step).rounded())
            ... Int((PlaybackSpeed.range.upperBound / PlaybackSpeed.step).rounded())
    }

    private var skipPreviewStrip: some View {
        HStack(spacing: 24) {
            Spacer()
            VStack(spacing: 4) {
                Image(systemName: ListeningSettings.backSymbol(listening.skipBackSeconds))
                    .font(.title3.weight(.medium))
                Text("\(Int(listening.skipBackSeconds))s")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
            }
            .foregroundStyle(QuietColours.textSecondary)

            Circle()
                .fill(QuietColours.accent)
                .frame(width: 60, height: 60)
                .overlay(
                    Image(systemName: "play.fill")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.black)
                )
                .shadow(color: QuietColours.accent.opacity(0.35), radius: 12, y: 6)
                .accessibilityHidden(true)

            VStack(spacing: 4) {
                Image(systemName: ListeningSettings.forwardSymbol(listening.skipForwardSeconds))
                    .font(.title3.weight(.medium))
                Text("\(Int(listening.skipForwardSeconds))s")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
            }
            .foregroundStyle(QuietColours.textSecondary)
            Spacer()
        }
        .padding(.vertical, 4)
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: listening.skipBackSeconds)
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: listening.skipForwardSeconds)
        .accessibilityHidden(true)
    }
}
