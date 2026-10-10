import Foundation

/// Whether the phone should send a fresh `WatchNowPlayingPayload` right now.
///
/// Pulled out as a pure function, unlike the `WCSession` calls around it,
/// specifically so `swift test` can reach it — pushing on every position tick
/// would work but would hammer WatchConnectivity for no visible benefit, since
/// `WatchNowPlayingPayload.extrapolatedItemTime` already lets the Watch track
/// elapsed time on its own between updates.
public enum WatchPushDecision {
    /// While playing, a payload is still sent periodically so extrapolation
    /// error — clock drift between the two devices, a missed update — cannot
    /// compound forever.
    public static let periodicRefreshInterval: TimeInterval = 15

    public static func shouldPush(
        previous: WatchNowPlayingPayload?,
        current: WatchNowPlayingPayload,
        now: Date,
        lastPushedAt: Date?
    ) -> Bool {
        guard let previous else { return true }
        if previous.title != current.title { return true }
        if previous.subtitle != current.subtitle { return true }
        if previous.chapterTitle != current.chapterTitle { return true }
        if previous.isPlaying != current.isPlaying { return true }
        if previous.artworkJPEG != current.artworkJPEG { return true }
        // A seek moves `itemTime` by more than playback alone would explain.
        //
        // **Compared against where the Watch already thinks it is**, not
        // against the raw position last sent. `previous` is the last payload
        // *pushed*, not the last one considered, so a raw comparison grows by
        // one second per tick and crosses this threshold four seconds after
        // every push — during ordinary playback, forever. That made the
        // 15-second keepalive below unreachable dead code and turned a
        // deliberately quiet link into a push every four seconds, which is most
        // of what `extrapolatedItemTime` exists to avoid. Extrapolating first
        // means steady playback compares as no change at all, and only a real
        // seek — the thing this line is for — still trips it.
        if abs(current.itemTime - previous.extrapolatedItemTime(now: now)) > 3 { return true }

        guard current.isPlaying, let lastPushedAt else { return false }
        return now.timeIntervalSince(lastPushedAt) >= periodicRefreshInterval
    }
}
