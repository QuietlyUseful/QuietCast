import Foundation

/// Positions and lengths as numbers on a clock.
///
/// **`Timecode` for a position, a length in words for a length.** A timecode
/// counts against a scrubber and wants a clock; a length is prose ("1h 20m")
/// and each app words it, from `hoursAndMinutes`. There were seven private
/// copies of this arithmetic once, and they did not agree; moved from the iOS
/// app into Core so Android is not an eighth.
public enum Timecode {

    /// `1:02:03`, always with hours: for book-level positions, which are
    /// usually hours, and where a column of readouts should not change width as
    /// it crosses the hour.
    public static func long(_ seconds: TimeInterval) -> String {
        // Clamped: the seconds may be a server's, and `Int(1e300)` traps.
        let total = Int(saturating: ServerSeconds.clamped(seconds).rounded())
        return String(format: "%d:%02d:%02d", total / 3_600, (total % 3_600) / 60, total % 60)
    }

    /// `2:03`, growing to hours only when needed: for chapters and tracks.
    public static func short(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite else { return "--:--" }
        let total = Int(saturating: ServerSeconds.clamped(seconds).rounded())
        let hours = total / 3_600
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, (total % 3_600) / 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }

    /// A length split for wording, or nil when there is no length to give.
    public static func hoursAndMinutes(_ seconds: TimeInterval) -> (hours: Int, minutes: Int)? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        let total = Int(saturating: ServerSeconds.clamped(seconds))
        return (total / 3_600, (total % 3_600) / 60)
    }
}
