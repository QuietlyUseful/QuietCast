import Foundation
import QuietCastCore

/// Durations, in the two forms this app needs.
///
/// There were seven private copies of this arithmetic — one each in the two
/// players, the library row, the track row, the collection header, the downloads
/// row, and this file — and they did not agree. The same album length rendered
/// as "1:20:04", "1h 20m" and "1 hr 20 min" on three screens a tap apart.
///
/// The rule now: **`Timecode` for a position, `Duration` for a length.** A
/// timecode counts against a scrubber and wants a clock; a length is prose and
/// wants words.
enum Timecode {

    /// `1:02:03`, always with hours — for book-level positions, which are
    /// usually hours, and where a column of readouts should not change width as
    /// it crosses the hour.
    static func long(_ seconds: TimeInterval) -> String {
        // Clamped: the seconds may be a server's, and `Int(1e300)` traps.
        let total = Int(saturating: ServerSeconds.clamped(seconds).rounded())
        return String(format: "%d:%02d:%02d", total / 3_600, (total % 3_600) / 60, total % 60)
    }

    /// `2:03`, growing to hours only when needed — for chapters and tracks.
    static func short(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite else { return "--:--" }
        let total = Int(saturating: ServerSeconds.clamped(seconds).rounded())
        let hours = total / 3_600
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, (total % 3_600) / 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

extension TimeInterval {

    /// `1h 20m` — a length, for metadata lines and storage summaries.
    var formattedDuration: String {
        guard isFinite, self > 0 else { return "--" }
        let total = Int(saturating: ServerSeconds.clamped(self))
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        // Both through the catalogue. The hours form was built by hand, so
        // a German album read "49 Min." and a German podcast "12h 52m" on
        // the same screen.
        if hours > 0 { return String(localized: "\(hours)h \(minutes)m") }
        return String(localized: "\(minutes)m")
    }

    /// `1h 20m left` — what remains, which is the more useful of the two when
    /// deciding whether to pick something back up.
    var formattedRemaining: String {
        String(localized: "\(formattedDuration) left")
    }
}

extension Date {

    /// `2 hr ago` — when something came out, measured against *now*.
    ///
    /// **Only ever called from a view's `body`, and never stored.** The
    /// Audiobookshelf adapter used to render this string at fetch time and
    /// hand it over as an episode's `subtitle`, which is a value that gets
    /// cached, copied onto a download manifest and used to title that show's
    /// group on the Downloads tab. An episode downloaded two hours after it
    /// was published then said "2 hr ago" for as long as it stayed on the
    /// device. A relative date is only true at the instant it is drawn, so it
    /// has to be produced at that instant.
    ///
    /// Built per call rather than shared: `RelativeDateTimeFormatter` is not
    /// `Sendable`, and this runs once per visible row.
    var relativeDescription: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: self, relativeTo: Date())
    }
}
