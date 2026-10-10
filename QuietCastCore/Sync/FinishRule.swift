import Foundation

/// When a server considers an item played to the end.
///
/// Audiobookshelf makes this a **per-library** setting — *Mark media item as
/// finished when* — with two forms: seconds of time remaining (default 10), or a
/// percent complete which wins whenever it is set. The app used to hardcode five
/// seconds, so a listener who had set thirty saw an episode sit unfinished on
/// this device while the web player had already retired it.
///
/// Worse, the setting was not reaching the server either. Audiobookshelf applies
/// the rule from the *request payload*, not from the library, and only its
/// play-session endpoints fill those fields in
/// (`PlaybackSessionManager.syncSession`). `PATCH /api/me/progress/…`, which is
/// what this app uses, falls back to the hardcoded ten seconds when they are
/// absent — so the server disagreed with its own configured library. Both halves
/// are fixed by carrying this value: it decides `isFinished` locally *and* rides
/// along on every push.
///
/// The arithmetic below deliberately mirrors `MediaProgress.applyProgressUpdate`
/// in the Audiobookshelf server, comparison operators included. A `<` written as
/// a `<=` here would put the two sides one frame apart, which is exactly the
/// class of disagreement this type exists to remove.
public struct FinishRule: Hashable, Codable, Sendable {

    /// Seconds left below which the item counts as finished.
    public var timeRemaining: TimeInterval

    /// Percent complete (0–100) above which it counts as finished.
    ///
    /// `nil` — and, matching the server, zero — means the rule falls back to
    /// `timeRemaining`.
    public var percentComplete: Double?

    public init(timeRemaining: TimeInterval = 10, percentComplete: Double? = nil) {
        self.timeRemaining = timeRemaining
        self.percentComplete = percentComplete
    }

    /// What Audiobookshelf itself falls back to when a library has no setting,
    /// and therefore what this app must fall back to as well.
    public static let audiobookshelfDefault = FinishRule(timeRemaining: 10, percentComplete: nil)

    /// Whether a position counts as the end.
    ///
    /// Unknown or zero duration is never finished: the server guards the whole
    /// block with `if (this.duration)`, and guessing here would mark a book
    /// complete on the strength of a number we do not have.
    public func isFinished(position: TimeInterval, duration: TimeInterval?) -> Bool {
        guard let duration, duration > 0 else { return false }

        if let percentComplete, percentComplete > 0 {
            // The server clamps `progress` to 0...1 before comparing, so 100%
            // is unreachable — deliberately kept, rather than "fixed".
            let progress = min(1, max(0, position / duration))
            return percentComplete / 100 < progress
        }

        return duration - position < timeRemaining
    }
}
