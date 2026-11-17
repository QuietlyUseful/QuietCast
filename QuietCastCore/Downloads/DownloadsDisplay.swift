import Foundation

/// What the Downloads tab says, moved from iOS's `OfflineDownloadsView` so
/// Android's tab says the same. Which section a download is in, and how
/// downloads group, were Core's already (`DownloadSections`, `DownloadGroup`).
@MainActor
public enum DownloadsDisplay {

    /// The line at the top: how many, how much, and of what limit. Two whole
    /// sentences from the catalogue, each with its plural forms, not an
    /// English noun, an `s` and " of " joined by hand.
    public static func summary(count: Int, bytes: Int64, limit: DownloadStorageLimit) -> String {
        let size = SettingsSummary.bytes(bytes)
        if let limitBytes = limit.bytes {
            return CoreStrings.text("\(count) items · \(size) of \(SettingsSummary.bytes(limitBytes))")
        }
        return CoreStrings.text("\(count) items · \(size)")
    }

    /// How full the limit is, 0 to 1, or nil with no limit set.
    public static func fractionOfLimit(bytes: Int64, limit: DownloadStorageLimit) -> Double? {
        guard let limitBytes = limit.bytes, limitBytes > 0 else { return nil }
        return min(1, Double(bytes) / Double(limitBytes))
    }

    /// Past nine tenths of the limit, the bar warns.
    public static func isNearingLimit(bytes: Int64, limit: DownloadStorageLimit) -> Bool {
        (fractionOfLimit(bytes: bytes, limit: limit) ?? 0) > 0.9
    }

    /// A group's second line: how far through while it is still arriving or
    /// has a problem, its size once it is all here. Whole sentences, one per
    /// shape, so a translation can inflect them.
    ///
    /// **While it arrives, the bytes so far as well.** Counting finished
    /// files alone, a 78-track playlist of lossless files over a slow uplink
    /// read "0 of 78 tracks downloaded" for two minutes, and its bar, where
    /// each track is a 78th, barely moved: reported as stuck when three
    /// transfers were running (2026-10-21). The in-flight bytes are in
    /// `downloadedBytes` already, so the line moves with every progress tick.
    public static func subtitle(for group: DownloadGroup) -> String {
        let count = group.manifests.count
        if group.isTransferring || group.needsAttention {
            let done = group.completedCount
            if group.isTransferring, group.downloadedBytes > 0 {
                let size = SettingsSummary.bytes(group.downloadedBytes)
                return group.kind == .music
                    ? CoreStrings.text("\(done) of \(count) tracks · \(size) so far")
                    : CoreStrings.text("\(done) of \(count) episodes · \(size) so far")
            }
            return group.kind == .music
                ? CoreStrings.text("\(done) of \(count) tracks downloaded")
                : CoreStrings.text("\(done) of \(count) episodes downloaded")
        }
        let size = SettingsSummary.bytes(group.downloadedBytes)
        return group.kind == .music
            ? CoreStrings.text("\(count) tracks · \(size)")
            : CoreStrings.text("\(count) episodes · \(size)")
    }

    /// Only while a kind filter narrows the list: unfiltered it repeated the
    /// summary word for word (forensic audit V6).
    public static func footer(kind: MediaKind?, manifests: [DownloadManifest]) -> String? {
        guard let kind else { return nil }
        let size = SettingsSummary.bytes(manifests.reduce(Int64(0)) { $0 + $1.downloadedBytes })
        return CoreStrings.text("\(manifests.count) items in \(kind.collectionTitle) · \(size) · kept on this device only")
    }

    /// Every kind actually on this device, in the Library's reading order, so
    /// the filter never offers a kind with nothing behind it.
    public static func availableKinds(_ manifests: [DownloadManifest]) -> [MediaKind] {
        let present = Set(manifests.map(\.id.kind))
        return MediaKind.allCases.filter(present.contains)
    }

    public static func filtered(_ manifests: [DownloadManifest], kind: MediaKind?) -> [DownloadManifest] {
        guard let kind else { return manifests }
        return manifests.filter { $0.id.kind == kind }
    }
}

/// One download's row: what it says and in what tone, moved from iOS's
/// `DownloadRowView`.
@MainActor
public enum DownloadRowDisplay {
    public enum Tone: Sendable { case neutral, failure, warning }

    public static func isActive(_ manifest: DownloadManifest) -> Bool {
        switch manifest.state {
        case .queued, .downloading: true
        case .completed, .partial, .failed: false
        }
    }

    /// A part-finished download is worth retrying too: most of the bytes are
    /// already here.
    public static func canRetry(_ manifest: DownloadManifest) -> Bool {
        switch manifest.state {
        case .failed, .partial: true
        case .queued, .downloading, .completed: false
        }
    }

    /// A download the listener stopped is resumed; one the server refused is
    /// retried. Same call, and not the same sentence.
    public static func wasCancelled(_ manifest: DownloadManifest) -> Bool {
        guard case let .failed(reason) = manifest.state else { return false }
        return reason == DownloadManager.cancelledReason
    }

    public static func retryTitle(_ manifest: DownloadManifest) -> String {
        wasCancelled(manifest) ? CoreStrings.text("Resume") : CoreStrings.text("Retry")
    }

    /// A download the listener stopped is not a failure: colouring it like an
    /// expired sign-in would report their own decision back as a fault.
    public static func tone(_ manifest: DownloadManifest) -> Tone {
        if wasCancelled(manifest) { return .neutral }
        switch manifest.state {
        case .failed: return .failure
        case .partial: return .warning
        default: return .neutral
        }
    }

    /// The second line. For a finished download, in order: when an episode
    /// came out, how long it is or how much is left, then its size (forensic
    /// audit V7); the date formatted now, as it is drawn (§3.57).
    public static func status(_ manifest: DownloadManifest, progress: LocalProgress?) -> String {
        switch manifest.state {
        case .queued:
            return CoreStrings.text("Waiting")
        case let .downloading(fraction):
            return CoreStrings.text("\(Int(saturating: fraction * 100))% · \(SettingsSummary.bytes(manifest.downloadedBytes))")
        case .completed:
            var parts: [String] = []
            if manifest.id.kind == .podcast, let published = manifest.publishedAt {
                parts.append(published.relativeDescription)
            }
            switch ListeningState(progress: progress, duration: manifest.offlineDuration) {
            case let .notStarted(duration):
                if let duration { parts.append(duration.formattedDuration) }
            case let .inProgress(_, remaining):
                if let remaining { parts.append(remaining.formattedRemaining) }
            case .finished:
                parts.append(CoreStrings.text("Played"))
            }
            parts.append(SettingsSummary.bytes(manifest.downloadedBytes))
            return parts.joined(separator: " · ")
        case let .partial(completed, total):
            // The honest line: a part-downloaded book stops where its first
            // missing file begins.
            // With a hole in the middle there is no one point it plays to:
            // the files after the hole play too.
            guard manifest.missingPartsAreAtTheEnd else {
                return CoreStrings.text("\(completed) of \(total) files downloaded")
            }
            return CoreStrings.text("\(completed) of \(total) files · plays offline to \((manifest.offlineLimit ?? 0).formattedDuration)")
        case let .failed(reason):
            // Stored untranslated, as a constant compared elsewhere.
            return reason == DownloadManager.cancelledReason ? CoreStrings.text("Cancelled") : reason
        }
    }
}

extension AppServices {
    /// Plays a download straight from disk, so it works with no connection at
    /// all, and resolves whatever follows from disk too.
    public func playDownloaded(_ manifest: DownloadManifest) async {
        guard let item = await downloads.offlineItem(for: manifest.id) else { return }
        prepareForOfflinePlayback()
        await player.play(item, as: manifest.asMediaEntry)
    }
}
