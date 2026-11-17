import Foundation

/// Builds what the widgets draw from what the app already knows (1.3 F6).
///
/// **The same list as Home's Continue listening cards**, by the same rule
/// (`HomeStore.ContinueListening.resumables`): the saved queues, one per
/// kind, with anything finished left out. A widget that offered something
/// Home did not, or the other way round, would be two answers to "what was
/// I listening to".
public enum WidgetPublisher {

    /// - Parameters:
    ///   - snapshots: the saved queues (`PlaybackSnapshotStore.resumables`).
    ///   - progress: recorded positions, for how far through and for
    ///     leaving out what is finished.
    ///   - loaded: what the player holds, and where it is, when it holds
    ///     anything.
    ///   - coverFile: the file name a cover was written under, when it was.
    public static func snapshot(
        snapshots: [PlaybackSnapshot],
        progress: (MediaID) -> LocalProgress?,
        loaded: (item: PlaybackItem, time: TimeInterval, duration: TimeInterval)?,
        isPlaying: Bool,
        coverFile: (MediaID) -> String? = { _ in nil }
    ) -> WidgetSnapshot {
        let resumable = HomeStore.ContinueListening
            .resumables(snapshots) { progress($0)?.isFinished ?? false }
            .sorted { $0.updatedAt > $1.updatedAt }

        let continuing = resumable.compactMap { saved -> WidgetSnapshot.Item? in
            guard let entry = saved.current else { return nil }
            // The player's own clock for what is loaded: the saved file is
            // written at pauses and boundaries, and is behind while it plays.
            if let loaded, loaded.item.id == entry.id {
                return item(for: loaded, coverFile: coverFile(entry.id))
            }
            let kind = entry.id.kind
            let place = kind.resumesPosition ? progress(entry.id) : nil
            return WidgetSnapshot.Item(
                kind: kind.rawValue,
                title: entry.title,
                subtitle: entry.subtitle,
                elapsed: place?.position ?? (kind.resumesPosition ? saved.itemTime : nil),
                duration: kind.resumesPosition ? (place?.duration ?? entry.duration) : nil,
                coverFile: coverFile(entry.id)
            )
        }

        return WidgetSnapshot(
            continueListening: continuing,
            nowPlaying: loaded.map { item(for: $0, coverFile: coverFile($0.item.id)) },
            isPlaying: isPlaying && loaded != nil
        )
    }

    private static func item(
        for loaded: (item: PlaybackItem, time: TimeInterval, duration: TimeInterval),
        coverFile: String?
    ) -> WidgetSnapshot.Item {
        let keepsPlace = loaded.item.id.kind.resumesPosition
        return WidgetSnapshot.Item(
            kind: loaded.item.id.kind.rawValue,
            title: loaded.item.title,
            subtitle: loaded.item.subtitle,
            elapsed: keepsPlace ? loaded.time : nil,
            duration: keepsPlace && loaded.duration > 0 ? loaded.duration : nil,
            coverFile: coverFile
        )
    }

    /// A cover's file name in the shared folder. From the id's hash rather
    /// than the id: a name is on disk for anyone with the phone's backup to
    /// read, and an id embeds the server's own identifiers.
    public static func coverFileName(for id: MediaID) -> String {
        "cover-\(String(StableHash.of(id.description), radix: 16)).jpg"
    }
}
