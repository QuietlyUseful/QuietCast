import Foundation

/// What the phone tells the Watch about what is playing.
///
/// Deliberately pure Foundation, with no platform-specific import: this file
/// is compiled directly into both `QuietCastCore` (the phone side) and the
/// `QuietCastWatch` target (which does not link Core at all — see that
/// target's own doc comment in `tools/generate_xcode_project.rb`), so it is
/// the one piece of code that genuinely has to agree on both ends of the
/// WatchConnectivity link.
public struct WatchNowPlayingPayload: Codable, Equatable, Sendable {
    public let title: String
    public let subtitle: String?
    /// Only set when it says something `subtitle` does not — see the same
    /// rule in `NowPlayingPresenter.update`, which this mirrors.
    public let chapterTitle: String?
    /// Small and pre-downsized by the phone before it is ever sent — a
    /// WatchConnectivity `applicationContext` update is not the place to
    /// discover a 2000px cover.
    public let artworkJPEG: Data?
    public let itemTime: TimeInterval
    public let duration: TimeInterval
    public let rate: Double
    /// When this snapshot was taken, so the Watch can extrapolate elapsed
    /// time between updates instead of needing a fresh one every second —
    /// the same trick `MPNowPlayingInfoPropertyElapsedPlaybackTime` already
    /// relies on for the Lock Screen.
    public let updatedAt: Date
    /// The listener's own skip intervals, so the Watch's two buttons agree with
    /// the phone's, the lock screen's and the car's.
    ///
    /// **Carried rather than hard-coded, because hard-coding them here is
    /// verbatim the bug `ListeningSettings` was created to fix** — the phone
    /// stopped baking 15 and 30 into its transport, and the Watch, written
    /// afterwards, baked them in again. The Watch target does not link
    /// `QuietCastCore`, so this file is the only channel the two numbers have.
    public let skipBackSeconds: TimeInterval
    public let skipForwardSeconds: TimeInterval

    public var isPlaying: Bool { rate > 0 }

    public init(
        title: String,
        subtitle: String?,
        chapterTitle: String?,
        artworkJPEG: Data?,
        itemTime: TimeInterval,
        duration: TimeInterval,
        rate: Double,
        updatedAt: Date,
        skipBackSeconds: TimeInterval = WatchSkip.defaultBack,
        skipForwardSeconds: TimeInterval = WatchSkip.defaultForward
    ) {
        self.title = title
        self.subtitle = subtitle
        self.chapterTitle = chapterTitle
        self.artworkJPEG = artworkJPEG
        self.itemTime = itemTime
        self.duration = duration
        self.rate = rate
        self.updatedAt = updatedAt
        self.skipBackSeconds = skipBackSeconds
        self.skipForwardSeconds = skipForwardSeconds
    }

    /// **Decoded with a fallback, not synthesised.** A Watch app is installed
    /// and updated separately from its phone app, so a build of one can be
    /// talking to an older build of the other in either direction. Synthesised
    /// `Codable` would make a payload from before these fields existed fail to
    /// decode outright — the whole screen blank rather than two buttons with
    /// the old defaults.
    enum CodingKeys: String, CodingKey {
        case title, subtitle, chapterTitle, artworkJPEG
        case itemTime, duration, rate, updatedAt
        case skipBackSeconds, skipForwardSeconds
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decode(String.self, forKey: .title)
        subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        chapterTitle = try container.decodeIfPresent(String.self, forKey: .chapterTitle)
        artworkJPEG = try container.decodeIfPresent(Data.self, forKey: .artworkJPEG)
        itemTime = try container.decode(TimeInterval.self, forKey: .itemTime)
        duration = try container.decode(TimeInterval.self, forKey: .duration)
        rate = try container.decode(Double.self, forKey: .rate)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        skipBackSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .skipBackSeconds)
            ?? WatchSkip.defaultBack
        skipForwardSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .skipForwardSeconds)
            ?? WatchSkip.defaultForward
    }

    /// Elapsed item time, projected forward from `updatedAt` at `rate`.
    ///
    /// Clamped to `[0, duration]`: a payload that arrives slightly stale
    /// should read as "at the end", not run past it and confuse a progress
    /// bar with a number bigger than its own width implies.
    public func extrapolatedItemTime(now: Date = Date()) -> TimeInterval {
        guard rate > 0 else { return itemTime }
        let projected = itemTime + now.timeIntervalSince(updatedAt) * rate
        return min(max(0, duration), max(0, projected))
    }
}

/// The skip intervals' defaults and their SF Symbol names, in the one file both
/// the phone and the Watch compile.
///
/// `ListeningSettings` owns the *values* a listener has chosen and forwards to
/// this for the naming, so there is a single implementation rather than one per
/// target — which is the whole point, given the bug being fixed is a second
/// copy of two numbers.
public enum WatchSkip {
    public static let defaultBack: TimeInterval = 15
    public static let defaultForward: TimeInterval = 30

    /// SF Symbols ships numbered `goforward.N` / `gobackward.N` glyphs for only
    /// a few values. Anything else falls back to the plain arrow rather than
    /// rendering as a missing-glyph box.
    public static let numbered: Set<Int> = [5, 10, 15, 30, 45, 60, 75, 90]

    public static func forwardSymbol(_ seconds: TimeInterval) -> String {
        number(seconds).map { "goforward.\($0)" } ?? "goforward"
    }

    public static func backSymbol(_ seconds: TimeInterval) -> String {
        number(seconds).map { "gobackward.\($0)" } ?? "gobackward"
    }

    private static func number(_ seconds: TimeInterval) -> Int? {
        let value = Int(seconds.rounded())
        return numbered.contains(value) ? value : nil
    }
}
