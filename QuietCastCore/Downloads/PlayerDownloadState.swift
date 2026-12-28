import Foundation

/// What the download control should say and do for whatever is playing.
///
/// Both players ask the same questions of a manifest — is it here, how far
/// along, what does the button say — and both used to answer them with their own
/// copy of the same switch. Moved from iOS's `PlayerControls` so Android's
/// players give the same answers; each app keeps its own glyph for `phase`.
@MainActor
public struct PlayerDownloadState {
    /// What the glyph has to show; the words are below.
    public enum Phase: String, Sendable {
        case notDownloaded, arriving, downloaded, needsAttention
    }

    public let manifest: DownloadManifest?

    public init(manifest: DownloadManifest?) {
        self.manifest = manifest
    }

    public var isDownloaded: Bool { manifest?.state.isPlayableOffline ?? false }

    public var phase: Phase {
        switch manifest?.state {
        case .completed: .downloaded
        case .downloading, .queued: .arriving
        case .partial, .failed: .needsAttention
        case nil: .notDownloaded
        }
    }

    /// Says what is actually true, including the awkward middle state.
    public var title: String {
        switch manifest?.state {
        case .completed: CoreStrings.text("Downloaded")
        case let .downloading(fraction): CoreStrings.text("\(Int(saturating: fraction * 100))%")
        case .queued: CoreStrings.text("Waiting")
        case let .partial(completed, total): CoreStrings.text("\(completed)/\(total) files")
        case .failed: CoreStrings.text("Retry")
        case nil: CoreStrings.text("Download")
        }
    }

    /// The short form, for the symbol-only control row.
    ///
    /// `nil` for the two states a glyph already says on its own — nothing
    /// downloaded, and finished — so the row stays quiet until there is
    /// genuinely something to report.
    public var rowValue: String? {
        switch manifest?.state {
        case let .downloading(fraction): CoreStrings.text("\(Int(saturating: fraction * 100))%")
        case .queued: CoreStrings.text("Wait")
        case let .partial(completed, total): "\(completed)/\(total)"
        case .failed: CoreStrings.text("Retry")
        case .completed, nil: nil
        }
    }

    /// The one word under the control (1.4's captions).
    ///
    /// It read "Download" under a filled, accent-coloured glyph, with the
    /// line above the scrubber saying "Downloaded": the control offering what
    /// had been done (2026-12-27). The word says what is true; the hint says
    /// what a tap does.
    public var caption: String {
        isDownloaded ? CoreStrings.text("Downloaded") : CoreStrings.text("Download")
    }

    /// The visible label reports state, so the action has to be spelled out for
    /// anyone who cannot infer it from context.
    ///
    /// Says what happens, not which gesture causes it: VoiceOver announces the
    /// gesture itself, and it is a different one under Switch Control.
    public var accessibilityHint: String {
        isDownloaded
            ? CoreStrings.text("Removes this download.")
            : CoreStrings.text("Downloads this for offline listening.")
    }
}
