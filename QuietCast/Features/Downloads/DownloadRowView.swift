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
                    .disabled(!manifest.state.isPlayableOffline)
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

    private var isActive: Bool {
        switch manifest.state {
        case .queued, .downloading: true
        case .completed, .partial, .failed: false
        }
    }

    /// A part-finished download is worth retrying too — it is the case where
    /// the user already has most of the bytes and only the tail is missing.
    private var canRetry: Bool {
        switch manifest.state {
        case .failed, .partial: true
        case .queued, .downloading, .completed: false
        }
    }

    /// A download the listener stopped is resumed; one the server refused is
    /// retried. Same call, and not the same sentence.
    private var wasCancelled: Bool {
        guard case let .failed(reason) = manifest.state else { return false }
        return reason == DownloadManager.cancelledReason
    }

    private var retryTitle: String {
        wasCancelled ? String(localized: "Resume") : String(localized: "Retry")
    }

    /// How far through it the listener is, from the one shared rule. Music
    /// has no recorded position, so it always reads as its length.
    private var listening: ListeningState {
        ListeningState(progress: progress.progress(for: manifest.id), duration: manifest.offlineDuration)
    }

    private var listenedFraction: Double? {
        if case let .inProgress(fraction?, _) = listening { return fraction }
        return nil
    }

    /// What a listener wants from a finished download, in order: when an
    /// episode came out, how long it is or how much is left, then its size.
    /// It showed only the size (forensic audit V7). The date is formatted here,
    /// in `body`, because a relative date is only true when drawn (§3.57).
    private var completedText: String {
        var parts: [String] = []
        if manifest.id.kind == .podcast, let published = manifest.publishedAt {
            parts.append(published.relativeDescription)
        }
        switch listening {
        case let .notStarted(duration):
            if let duration { parts.append(duration.formattedDuration) }
        case let .inProgress(_, remaining):
            if let remaining { parts.append(remaining.formattedRemaining) }
        case .finished:
            parts.append(String(localized: "Played"))
        }
        parts.append(Self.bytes(manifest.downloadedBytes))
        return parts.joined(separator: " · ")
    }

    private var statusText: String {
        switch manifest.state {
        case .queued:
            String(localized: "Waiting")
        case let .downloading(fraction):
            String(localized: "\(Int(saturating: fraction * 100))% · \(Self.bytes(manifest.downloadedBytes))")
        case .completed:
            completedText
        case let .partial(completed, total):
            // The honest line. A part-downloaded book stops where its first
            // missing file begins, and that is what someone about to lose
            // signal needs to know.
            String(localized: "\(completed) of \(total) files · plays offline to \((manifest.offlineLimit ?? 0).formattedDuration)")
        case let .failed(reason):
            // The cancelled reason is a constant compared elsewhere, so it is
            // stored untranslated and translated here, for display only.
            reason == DownloadManager.cancelledReason ? String(localized: "Cancelled") : reason
        }
    }

    private var statusColour: Color {
        // A download the listener stopped is not a failure, and colouring it
        // in the same red as an expired sign-in would report their own
        // decision back to them as something that went wrong.
        if wasCancelled { return QuietColours.textSecondary }
        switch manifest.state {
        case .failed: return QuietColours.destructive
        case .partial: return QuietColours.warning
        default: return QuietColours.textSecondary
        }
    }

    private static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}
