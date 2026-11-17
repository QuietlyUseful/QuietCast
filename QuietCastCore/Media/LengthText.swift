import Foundation

/// Lengths and dates in words, for both apps: moved from iOS's
/// `QuietFormatting`. Positions are `Timecode`'s.
extension TimeInterval {

    /// `1h 20m`: a length, for metadata lines and storage summaries. Both
    /// forms through the catalogue: the hours form was built by hand once, so
    /// a German album read "49 Min." and a German podcast "12h 52m".
    public var formattedDuration: String {
        guard let (hours, minutes) = Timecode.hoursAndMinutes(self) else { return "--" }
        if hours > 0 { return CoreStrings.text("\(hours)h \(minutes)m") }
        return CoreStrings.text("\(minutes)m")
    }

    /// `1h 20m left`: what remains, the more useful of the two when deciding
    /// whether to pick something back up.
    public var formattedRemaining: String {
        CoreStrings.text("\(formattedDuration) left")
    }
}

extension Date {

    /// `2 hr ago`: when something came out, measured against *now*.
    ///
    /// **Only ever called while drawing, and never stored.** A relative date
    /// is true only at the instant it is drawn: one rendered at fetch time and
    /// kept said "2 hr ago" for as long as the download stayed (§3.57).
    public var relativeDescription: String {
        #if os(Android)
        // Android's Foundation has no `RelativeDateTimeFormatter`; the format
        // style is swift-foundation's, and says the same.
        let style = Date.RelativeFormatStyle(presentation: .numeric, unitsStyle: .abbreviated, locale: Locale(identifier: CoreStrings.language))
        return style.format(self)
        #else
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: self, relativeTo: Date())
        #endif
    }
}
