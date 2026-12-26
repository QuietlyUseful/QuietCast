import SwiftUI
import QuietCastCore

/// The controls both players share.
///
/// Speed, the sleep timer and download were built for spoken audio and never
/// offered to music, which left the app's most-used player as its least capable:
/// no way to slow a podcast-length live set down, no way to fall asleep to an
/// album, and no way to take one on a plane from the screen that is playing it.
/// There was no reason behind the asymmetry — the controller supports all three
/// for every kind — so the pieces live here and both players draw them.
///
/// One file rather than two copies, because the last time this app had two of
/// something that should have been one, they drifted: the music player kept a
/// stock `Slider` while the book player had `QuietScrubber`, and the same gesture
/// behaved differently depending on what was playing.
@MainActor
enum PlayerAction {

    /// A glass control with a symbol and a label that reports state.
    ///
    /// Lifted verbatim from the spoken player so the two cannot diverge in
    /// height, corner radius or how an active control is tinted.
    struct Button: View {
        let symbol: String
        let title: String
        let isActive: Bool
        let accent: Color
        let action: () -> Void

        var body: some View {
            SwiftUI.Button(action: action) {
                HStack(spacing: 8) {
                    Image(systemName: symbol)
                        .font(.system(size: 15, weight: .medium))
                    Text(title)
                        .font(QuietTypography.itemTitle)
                        .lineLimit(1)
                        // A paired row cannot fit "Downloaded" at every text
                        // size; shrinking a little beats truncating a word that
                        // is reporting state.
                        .minimumScaleFactor(0.75)
                }
                .frame(maxWidth: .infinity, minHeight: 48)
                .foregroundStyle(isActive ? accent : QuietColours.textPrimary)
            }
            .buttonStyle(.quietPress)
            .quietGlassControl(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    static func button(
        _ symbol: String,
        title: String,
        isActive: Bool,
        accent: Color,
        action: @escaping () -> Void
    ) -> Button {
        Button(symbol: symbol, title: title, isActive: isActive, accent: accent, action: action)
    }

    /// A symbol-only control for a player's secondary row.
    ///
    /// The labelled `Button` above is right where a control *reports* something
    /// — "Downloaded", "42%", "1.5x" — and wrong where it merely offers an
    /// action. Six of those stacked in a grid is what made both players read as
    /// a settings form rather than a player: seven identical white rounded
    /// rectangles on the spoken side, three on the music side, all of them
    /// competing with the transport for weight.
    ///
    /// This is what the apps this one is measured against use for the same job —
    /// a row of small circular glass controls under the transport — and it is
    /// also what freed the vertical space the music player needed to show its
    /// cover at all.
    ///
    /// `value` is drawn under the glyph when there is something worth reporting,
    /// so speed and a running sleep timer keep the state the labelled version
    /// carried.
    struct IconButton: View {
        let symbol: String
        /// Spoken aloud, and shown as a tooltip-free accessibility label. The
        /// glyph alone is not a label.
        ///
        /// A `LocalizedStringResource`, not a `String`: `.accessibilityLabel`
        /// with a `String` is verbatim, so every control on both players spoke
        /// English to VoiceOver whatever language the phone was in, and none of
        /// these labels reached the catalogue.
        let label: LocalizedStringResource
        var value: String?
        var isActive: Bool = false
        let accent: Color
        let action: () -> Void

        /// Grows with the text size, from the project's 44pt floor.
        ///
        /// Not a fixed 44: a control row of fixed-size buttons always fits, so
        /// the `ViewThatFits` fallback the spoken player wraps this in would
        /// have been a branch that could never be taken — the same
        /// built-but-unreachable shape this project keeps finding. Scaling also
        /// gives the buttons the same size relationship to the labels beside
        /// them at every text size, which is the actual point.
        @ScaledMetric(relativeTo: .body) private var diameter: CGFloat = QuietGlass.minimumHitTarget

        var body: some View {
            SwiftUI.Button(action: action) {
                VStack(spacing: 2) {
                    Image(systemName: symbol)
                        .font(.system(size: 17, weight: .medium))
                        .contentTransition(.symbolEffect(.replace))
                    if let value {
                        Text(value)
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                }
                .foregroundStyle(isActive ? accent : QuietColours.textPrimary)
                .frame(width: diameter, height: diameter)
                .contentShape(Circle())
            }
            .buttonStyle(.quietPress)
            .quietGlassControl(in: Circle())
            .accessibilityLabel(Text(label))
            .accessibilityValue(value ?? "")
        }
    }

    static func icon(
        _ symbol: String,
        label: LocalizedStringResource,
        value: String? = nil,
        isActive: Bool = false,
        accent: Color,
        action: @escaping () -> Void
    ) -> IconButton {
        IconButton(
            symbol: symbol,
            label: label,
            value: value,
            isActive: isActive,
            accent: accent,
            action: action
        )
    }
}

// MARK: - Source

/// Where this audio is actually coming from.
///
/// On a self-hosted client this is not decoration: the whole promise is that the
/// audio comes from *your* machine, and "playing from downloads" is the answer to
/// the only question worth asking before a flight.
///
/// A shared view rather than a method on one player, because the music player had
/// it and the spoken one did not — the same asymmetry that left the two screens
/// looking like different apps.
struct PlayerSourceLabel: View {
    @Environment(ServerStore.self) private var servers
    @Environment(DownloadManager.self) private var downloads
    let item: PlaybackItem

    /// Whether the host is showing. It hides again by itself, so a screenshot
    /// taken later does not carry it. Owned by `PlayerInfoLine`, which gives
    /// the line to the host while it is up.
    @Binding var revealsHost: Bool

    /// Where the audio is coming from, as a small indicator: "Streaming" or
    /// "Downloaded". Tapping it shows the server's address for a few seconds.
    ///
    /// It used to read "Streaming from music.example.com" as the most
    /// prominent line under the title, which put a listener's home server in
    /// every screenshot they shared (decided with the developer, 2026-09-26:
    /// demote it, keep it one tap away).
    var body: some View {
        let isOffline = downloads.manifest(for: item.id)?.state.isPlayableOffline ?? false
        let host = servers.connections
            .first { $0.descriptor.id == item.id.serverID }?
            .descriptor.baseURL.host()

        if isOffline {
            Label(PlayerDisplay.source(isDownloaded: true), systemImage: "arrow.down.circle.fill")
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
                .accessibilityLabel("Playing from a downloaded file on this device")
        } else if let host {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { revealsHost.toggle() }
            } label: {
                Label {
                    if revealsHost {
                        Text(PlayerDisplay.streaming(from: host))
                    } else {
                        Text(PlayerDisplay.source(isDownloaded: false))
                    }
                } icon: {
                    Image(systemName: "dot.radiowaves.left.and.right")
                }
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
                .lineLimit(1)
                .contentTransition(.opacity)
                // **Drawn at the height of its text, tappable at 44pt.** This
                // was `frame(minHeight: 44)`, which made a caption-sized line
                // take a transport button's worth of the player's height: one
                // of the rows that pushed the last controls off the bottom of
                // a 6.3 inch screen. A content shape reaches past the frame
                // without the layout paying for it, the same arrangement the
                // mini player's buttons use.
                .contentShape(Rectangle().inset(by: -14))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(PlayerDisplay.streaming(from: host)))
            .accessibilityHint("Shows the server's address.")
            .task(id: revealsHost) {
                guard revealsHost else { return }
                try? await Task.sleep(for: .seconds(4))
                withAnimation(.easeInOut(duration: 0.2)) { revealsHost = false }
            }
        }
    }
}

/// Where the audio is coming from and what the file is, on one line:
/// "Streaming · MP3 · 192 kbps".
///
/// These were two rows a row's spacing apart, 104pt of a now-playing screen
/// for two captions, and with the volume slider added underneath the player
/// no longer fitted a 6.3 inch phone (the last row of controls sat under the
/// home indicator until the listener scrolled, 2026-10-02). They answer one
/// question between them, so they share a line. At a text size where they
/// will not fit side by side they stack, and while the server's address is
/// showing it has the line to itself, so a tap never reflows the screen.
struct PlayerInfoLine: View {
    let item: PlaybackItem
    @State private var revealsHost = false
    /// Optional, so a line rendered on its own needs neither to exist.
    @Environment(PlaybackController.self) private var player: PlaybackController?
    @Environment(AppRouter.self) private var router: AppRouter?

    var body: some View {
        if let player, let reason = player.status.failureReason {
            failure(reason, player: player)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { pieces(separated: true) }
                VStack(spacing: 6) { pieces(separated: false) }
            }
        }
    }

    /// Why it will not play, and the one thing that can help (§3.99). In
    /// place of where the audio comes from: there is none.
    private func failure(_ reason: String, player: PlaybackController) -> some View {
        VStack(spacing: 8) {
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textPrimary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Group {
                if let kind = player.signInNeeded {
                    Button("Sign in") { router?.route(to: .signIn(kind)) }
                } else {
                    Button("Retry") { player.resume() }
                }
            }
            .buttonStyle(.glass)
            .font(QuietTypography.itemSubtitle.weight(.semibold))
        }
    }

    @ViewBuilder
    private func pieces(separated: Bool) -> some View {
        PlayerSourceLabel(item: item, revealsHost: $revealsHost)
        if !revealsHost, item.quality?.detailLine != nil {
            if separated {
                Text(verbatim: "·")
                    .font(QuietTypography.caption)
                    .foregroundStyle(QuietColours.textSecondary)
                    .accessibilityHidden(true)
            }
            PlayerQualityLabel(item: item)
        }
    }
}

/// What the file is, under "Streaming from …".
///
/// The badge stays selective — lossless and up only — but the line beside it is
/// spelled out for **every** format, lossy included. The two are answering
/// different questions: a badge in a list is a recommendation and has to earn
/// its place, whereas someone who has opened the player and looked at this line
/// asked a direct question, and "MP3 · 128 kbps" is exactly the answer they came
/// for.
///
/// Draws nothing for an audiobook or a podcast: Audiobookshelf's play session
/// reports a MIME type and nothing else, so there are no numbers to show and
/// spoken-word bitrate is not a thing anyone is auditing.
struct PlayerQualityLabel: View {
    let item: PlaybackItem

    var body: some View {
        if let quality = item.quality, let detail = quality.detailLine {
            HStack(spacing: 6) {
                // `.summary`, so the badge says "Hi-Res" and the line beside it
                // carries the numbers, rather than "24/96" appearing twice a
                // few pixels apart.
                QuietQualityBadge(quality: quality, accent: QuietAccent(item.kind), style: .summary)
                Text(detail)
                    .font(QuietTypography.caption)
                    .foregroundStyle(QuietColours.textSecondary)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

// MARK: - Artwork

extension ServerStore {

    /// A concrete cover URL for whatever is playing.
    ///
    /// Both players resolved this with the same local switch, and both had the
    /// same hole in it: `.remote` — an opaque cover token the server has to be
    /// asked about — fell into the `nil` case alongside "there is no artwork".
    /// Anything reaching the player with an unresolved token therefore drew the
    /// initial placeholder forever, even though the cover was sitting on the
    /// server waiting to be asked for. The adapters usually resolve it when
    /// they build the item, which is why this was invisible for music; a
    /// podcast episode arriving from a browse list is the case that was not.
    ///
    /// Shared rather than copied, so the next branch added to `ArtworkRef`
    /// cannot be handled in one player and forgotten in the other.
    func artworkURL(for item: PlaybackItem, size: Int = 600) async -> URL? {
        await artworkURL(for: item.artwork, size: size)
    }

    // The same resolution for a bare reference is Core's own
    // `ServerStore.artworkURL(for: ArtworkRef, size:)`: one copy, both apps.
}

// MARK: - Download

/// The glyph for Core's `PlayerDownloadState`, which says everything else.
extension PlayerDownloadState {
    var symbol: String {
        switch phase {
        case .downloaded: "arrow.down.circle.fill"
        case .arriving: "arrow.down.circle.dotted"
        case .needsAttention: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90"
        case .notDownloaded: "arrow.down.circle"
        }
    }
}

// MARK: - Sheets

/// The speed picker: the current value, fine control, and the presets.
///
/// This was a checkmark list of eight fixed speeds, and it closed on every tap
/// — so finding the speed that suits a narrator meant opening the sheet, trying
/// one, opening it again. It now stays open while you adjust, because adjusting
/// is a thing you do *by ear* against audio that is still playing, and it can
/// reach 1.05× and 1.1×, which is where the difference actually is.
struct PlaybackSpeedSheet: View {
    let controller: PlaybackController
    let accent: Color
    var onPick: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                readout
                slider
                presetRow
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .background(QuietColours.background.ignoresSafeArea())
            .navigationTitle("Speed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onPick)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Reset") {
                        QuietHaptics.toggle.play()
                        controller.setSpeed(.x1)
                    }
                    .disabled(controller.speed == .x1)
                }
            }
        }
        .presentationDetents([.height(320)])
    }

    private var readout: some View {
        Text(controller.speed.label)
            .font(.system(size: 44, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(accent)
            .contentTransition(.numericText())
            .animation(.easeOut(duration: 0.15), value: controller.speed)
            .accessibilityHidden(true)
    }

    /// Bound through `PlaybackSpeed`, so the slider cannot produce a value the
    /// presets below would then fail to match.
    private var slider: some View {
        Slider(
            value: Binding(
                get: { controller.speed.rawValue },
                set: { controller.setSpeed(PlaybackSpeed($0)) }
            ),
            in: PlaybackSpeed.range,
            step: PlaybackSpeed.step
        ) {
            Text("Playback speed")
        } minimumValueLabel: {
            Text(PlaybackSpeed(PlaybackSpeed.range.lowerBound).label)
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
        } maximumValueLabel: {
            Text(PlaybackSpeed(PlaybackSpeed.range.upperBound).label)
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
        }
        .tint(accent)
        .accessibilityValue(controller.speed.label)
    }

    /// The presets stay, because most of the time the answer is 1× or 1.5× and
    /// a slider is a worse way to say so.
    private var presetRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(PlaybackSpeed.presets, id: \.self) { speed in
                    let isCurrent = speed == controller.speed
                    Button {
                        QuietHaptics.selection.play()
                        controller.setSpeed(speed)
                    } label: {
                        Text(speed.label)
                            .font(QuietTypography.itemSubtitle.weight(isCurrent ? .semibold : .regular))
                            .monospacedDigit()
                            .foregroundStyle(isCurrent ? Color.white : QuietColours.textPrimary)
                            .padding(.horizontal, 14)
                            .frame(height: QuietGlass.minimumHitTarget)
                            .background(
                                Capsule().fill(isCurrent ? accent : QuietColours.surface)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(speed.label) speed")
                    .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
                }
            }
            .padding(.horizontal, 2)
        }
        .scrollIndicators(.hidden)
    }
}

/// The sleep timer picker.
struct SleepTimerSheet: View {
    let controller: PlaybackController
    let accent: Color
    var onPick: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(SleepTimer.supported, id: \.self) { option in
                        Button {
                            controller.startSleepTimer(option)
                            onPick()
                        } label: {
                            HStack {
                                Text(option.label(for: controller.item))
                                    .foregroundStyle(QuietColours.textPrimary)
                                Spacer()
                                if controller.sleepTimer == option {
                                    Image(systemName: "checkmark").foregroundStyle(accent)
                                }
                            }
                            .quietTappableRow()
                        }
                        .buttonStyle(.plain)
                    }
                }

                if controller.sleepTimer != nil {
                    Section {
                        Button("Turn off timer", role: .destructive) {
                            controller.cancelSleepTimer()
                            onPick()
                        }
                    }
                }
            }
            .quietSheetGround()
            .navigationTitle("Sleep timer")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium])
    }
}

/// "Jump back to 1:02:14" — the way out of a scrub nobody meant to make.
///
/// The Lock Screen, Control Centre, Notification Centre and the Dynamic Island
/// all draw a Now Playing scrubber, and all of them move playback through
/// `changePlaybackPositionCommand`. A listener reaching past one of them —
/// swiping down for notifications over a paused episode — went from an hour in
/// to nearly finished, and because a position is pushed to Audiobookshelf the
/// moment it changes, the real one was gone from the server too.
///
/// **The input cannot be prevented.** It lands on Apple's own controls, whose
/// hit area is not this app's to change. So the answer is that it can be taken
/// back: `PlaybackController` remembers where a scrub started and this offers
/// it back, in the one place the listener will look when they notice.
///
/// Deliberately not on a timer — see `PlaybackController.undoableSeek`. The
/// scrub usually happens on a locked phone, and the app may not be opened for
/// minutes.
struct SeekUndoBar: View {
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        if let undo = controller.offeredSeekUndo {
            Button {
                QuietHaptics.selection.play()
                controller.undoSeek()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.uturn.backward")
                    Text(undo.title)
                }
                .font(QuietTypography.caption.weight(.semibold))
                .foregroundStyle(QuietColours.accent)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .contentShape(Capsule())
            }
            .buttonStyle(.quietPressRow)
            .glassEffect(.regular, in: .capsule)
            .transition(.opacity.combined(with: .scale(scale: 0.94)))
            .accessibilityLabel(undo.accessibilityLabel)
            .accessibilityHint(PlaybackController.SeekUndo.accessibilityHint)
        }
    }
}
