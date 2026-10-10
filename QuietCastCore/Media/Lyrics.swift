import Foundation

/// A song's words, as the server has them.
///
/// Navidrome serves these through OpenSubsonic's `songLyrics` extension
/// (`getLyricsBySongId`), from tags or `.lrc` files beside the audio. A set is
/// either **synced**, every line carrying the moment it is sung, or plain text.
/// Audiobookshelf has no lyrics, and CarPlay must never show them (Apple's
/// CarPlay guidelines forbid text like this on the car screen).
public struct Lyrics: Equatable, Sendable {
    public struct Line: Equatable, Sendable {
        /// When the line starts, in seconds into the track; nil for plain text.
        public let start: TimeInterval?
        public let text: String

        public init(start: TimeInterval?, text: String) {
            self.start = start
            self.text = text
        }
    }

    public let lines: [Line]
    public let isSynced: Bool

    public init(lines: [Line], isSynced: Bool) {
        self.lines = lines
        self.isSynced = isSynced
    }

    /// The line being sung at `time`: the last one that has started. Nil
    /// before the first, and always nil for plain text, which has no times.
    public func currentLineIndex(at time: TimeInterval) -> Int? {
        guard isSynced else { return nil }
        var current: Int?
        for (index, line) in lines.enumerated() {
            guard let start = line.start else { continue }
            if start <= time { current = index } else { break }
        }
        return current
    }

    /// Picks what to show from everything a server offered: a synced set
    /// first, since it can follow the song, then the first with any words.
    /// Nil when nothing has a line of text, which is what a song with no
    /// lyrics answers, so the control can stay hidden.
    static func best(of candidates: [Lyrics]) -> Lyrics? {
        let usable = candidates.filter { $0.lines.contains { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty } }
        return usable.first(where: \.isSynced) ?? usable.first
    }
}
