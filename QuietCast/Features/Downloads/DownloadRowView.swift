import SwiftUI
import QuietCastCore

/// One downloaded item — a track, a whole book, or one podcast episode —
/// with its swipe actions, context menu and tap-to-play behaviour.
///
/// Used both by `OfflineDownloadsView` directly (for anything downloading,
/// failed, or its own ungrouped group of one) and by
/// `DownloadGroupDetailView` (for a show's episodes or an artist's tracks),
/// so the row behaves identically wherever it's reached from rather than two
/// screens quietly drifting apart.
struct DownloadRowView: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(ProgressCoordinator.self) private var progress

    let manifest: DownloadManifest
    /// While editing, the row is plain content and the enclosing `List` owns
    /// the tap for selection — a `Button` would swallow it.
    var isEditing: Bool = false
    /// Off inside a group's own detail screen, where the show or artist is
    /// already the page you're on and repeating it on every row would only
    /// be noise. On everywhere else, which is the whole fix for downloads
    /// that used to show only the show's name and nothing to tell two
    /// episodes of it apart.
    var showsSubtitle: Bool = true
    var onPlay: () -> Void = {}
    var onRemove: () -> Void = {}
    var onToggleKeep: () -> Void = {}
    var onCancel: () -> Void = {}
    var onRetry: () -> Void = {}

    var body: some View {
        Group {
            if isEditing {
                content
            } else {
                Button(action: onPlay) { content }
                    .buttonStyle(.quietPressRow)
                    .disabled(!manifest.hasAudioOnDevice)
            }
        }
        .tag(manifest.id)
        .listRowBackground(QuietColours.surface)
        .swipeActions(edge: .trailing) {
            Button("Remove", role: .destructive) {
                QuietHaptics.removal.play()
                onRemove()
            }
            // The way out of a storage limit deciding this one is the oldest
            // and therefore the first to go.
            Button(manifest.isKept ? "Don't keep" : "Keep") {
                QuietHaptics.toggle.play()
                onToggleKeep()
            }
            .tint(QuietColours.warning)
        }
        .swipeActions(edge: .leading) {
            if isActive {
                Button("Cancel") {
                    QuietHaptics.toggle.play()
                    onCancel()
                }
                .tint(QuietColours.warning)
            } else if canRetry {
                Button(retryTitle) {
                    QuietHaptics.toggle.play()
                    onRetry()
                }
                .tint(QuietColours.accent)
            }
        }
        .contextMenu {
            if isActive {
                Button {
                    QuietHaptics.toggle.play()
                    onCancel()
                } label: {
                    Label("Stop downloading", systemImage: "stop.circle")
                }
            } else if canRetry {
                Button {
                    QuietHaptics.toggle.play()
                    onRetry()
                } label: {
                    Label(
                        wasCancelled ? "Resume download" : "Retry download",
                        systemImage: "arrow.clockwise"
                    )
                }
            }
            Button(role: .destructive) {
                QuietHaptics.removal.play()
                onRemove()
            } label: {
                Label("Remove download", systemImage: "trash")
            }
        }
    }

    private var content: some View {
        let accent = QuietAccent(manifest.id.kind)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                QuietArtwork(
                    url: manifest.displayArtworkURL,
                    title: manifest.title,
                    kind: manifest.id.kind,
                    edge: QuietMetrics.Artwork.thumbnail(for: typeSize),
                    cornerRadius: QuietMetrics.Radius.small,
                    progress: listenedFraction
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(manifest.title)
                        .font(QuietTypography.itemTitle)
                        .foregroundStyle(QuietColours.textPrimary)
                        .lineLimit(1)
                    if showsSubtitle, let subtitle = manifest.subtitle {
                        Text(subtitle)
                            .font(QuietTypography.compactItemSubtitle)
                            .foregroundStyle(QuietColours.textSecondary)
                            .lineLimit(1)
                    }
                    Text(statusText)
                        .font(QuietTypography.caption)
                        .foregroundStyle(statusColour)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                if manifest.isKept {
                    Image(systemName: "pin.fill")
                        .font(.caption)
                        .foregroundStyle(QuietColours.warning)
                        .accessibilityLabel("Kept")
                }

                // No tick for "completed". Everything on this screen outside
                // Downloading is on the device, so it said nothing, and a green
                // tick beside an episode reads as "you have listened to this",
                // which the developer reported doing exactly (2026-09-26).
            }

            if case .downloading(let fraction) = manifest.state {
                ProgressView(value: fraction)
                    .tint(accent.colour)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(manifest.title). \(statusText)")
    }

    // MARK: - Derived state

    // Every rule here is Core's (`DownloadRowDisplay`), Android's too.
    private var isActive: Bool { DownloadRowDisplay.isActive(manifest) }

    private var canRetry: Bool { DownloadRowDisplay.canRetry(manifest) }

    private var wasCancelled: Bool { DownloadRowDisplay.wasCancelled(manifest) }

    private var retryTitle: String { DownloadRowDisplay.retryTitle(manifest) }

    /// How far through it the listener is, from the one shared rule. Music
    /// has no recorded position, so it always reads as its length.
    private var listening: ListeningState {
        ListeningState(progress: progress.progress(for: manifest.id), duration: manifest.offlineDuration)
    }

    private var listenedFraction: Double? {
        if case let .inProgress(fraction?, _) = listening { return fraction }
        return nil
    }

    private var statusText: String {
        DownloadRowDisplay.status(manifest, progress: progress.progress(for: manifest.id))
    }

    private var statusColour: Color {
        switch DownloadRowDisplay.tone(manifest) {
        case .failure: QuietColours.destructive
        case .warning: QuietColours.warning
        case .neutral: QuietColours.textSecondary
        }
    }

    private static func bytes(_ count: Int64) -> String {
        SettingsSummary.bytes(count)
    }
}
