import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct NowPlayingView: View {
    var coordinator: WatchSessionCoordinator

    var body: some View {
        Group {
            if let payload = coordinator.payload {
                PlayingView(payload: payload, isReachable: coordinator.isReachable) { command in
                    coordinator.send(command)
                }
            } else {
                EmptyStateView(isReachable: coordinator.isReachable)
            }
        }
        .task { coordinator.start() }
    }
}

/// Redraws once a second so the progress bar advances between payloads —
/// `WatchNowPlayingPayload.extrapolatedItemTime` is what makes that honest
/// without asking the phone for a fresh number every second.
private struct PlayingView: View {
    let payload: WatchNowPlayingPayload
    let isReachable: Bool
    let send: (WatchCommand) -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let elapsed = payload.extrapolatedItemTime(now: context.date)
            VStack(spacing: 6) {
                artwork
                    .frame(width: 70, height: 70)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)

                Text(payload.chapterTitle ?? payload.title)
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)

                if let subtitle = payload.subtitle {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if payload.duration > 0 {
                    ProgressView(value: min(elapsed, payload.duration), total: payload.duration)
                }

                HStack(spacing: 18) {
                    // The listener's own intervals, carried on the payload.
                    // These were hard-coded 15 and 30 — verbatim the bug
                    // `ListeningSettings` exists to fix, reintroduced in the one
                    // target that cannot import it. `WatchSkip` is compiled into
                    // both, so the glyph and the number cannot disagree.
                    //
                    // Each named for VoiceOver, in words the phone's player
                    // already uses: a bare symbol was read as its glyph, or
                    // not at all (pre-submission hardening R6).
                    transportButton(
                        WatchSkip.backSymbol(payload.skipBackSeconds),
                        label: Text("Skip back \(Int(payload.skipBackSeconds.rounded())) seconds")
                    ) {
                        send(.skip(-payload.skipBackSeconds))
                    }
                    transportButton(
                        payload.isPlaying ? "pause.fill" : "play.fill",
                        label: payload.isPlaying ? Text("Pause") : Text("Play"),
                        large: true
                    ) {
                        send(.playPause)
                    }
                    transportButton(
                        WatchSkip.forwardSymbol(payload.skipForwardSeconds),
                        label: Text("Skip forward \(Int(payload.skipForwardSeconds.rounded())) seconds")
                    ) {
                        send(.skip(payload.skipForwardSeconds))
                    }
                }
                .disabled(!isReachable)
                .opacity(isReachable ? 1 : 0.4)

                if !isReachable {
                    Text("iPhone not reachable")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)
        }
    }

    @ViewBuilder
    private var artwork: some View {
        if let data = payload.artworkJPEG, let image = Self.decodeImage(data) {
            image.resizable().aspectRatio(contentMode: .fill)
        } else {
            RoundedRectangle(cornerRadius: 8)
                .fill(.gray.opacity(0.3))
                .overlay(Image(systemName: "waveform").foregroundStyle(.secondary))
        }
    }

    private static func decodeImage(_ data: Data) -> Image? {
        #if canImport(UIKit)
        guard let uiImage = UIImage(data: data) else { return nil }
        return Image(uiImage: uiImage)
        #else
        return nil
        #endif
    }

    private func transportButton(
        _ systemImage: String, label: Text, large: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(large ? .title2 : .body)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Shown before anything has ever arrived, or once the phone reports nothing
/// playing — the same "say which of these it is" honesty
/// `state-of-the-app.md` §3.11 already established for the phone app losing
/// its server, applied here to losing the phone itself.
private struct EmptyStateView: View {
    let isReachable: Bool

    var body: some View {
        VStack(spacing: 8) {
            // A phone out of reach, or one with nothing playing: this was a
            // no-Wi-Fi symbol for both, which said the wrong thing about the
            // second (R6).
            Image(systemName: isReachable ? "music.note" : "iphone.slash")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(isReachable ? "Nothing playing" : "Open QuietCast on your iPhone")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
    }
}
