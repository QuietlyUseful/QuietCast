import Foundation

/// What the app knows about whether it has earned the right to ask for a
/// review.
///
/// A value rather than a set of loose defaults keys so ``ReviewPromptRule`` can
/// be a pure function over it, and so a test can describe a listener of six
/// months' standing without waiting six months.
public struct ReviewPromptState: Equatable, Sendable {
    /// The first day this app ever played something. `nil` before then.
    public var firstListened: Date?
    /// How many **distinct days** something has been played on.
    public var listeningDays: Int
    /// When the system prompt was last raised, and how often it ever has been.
    public var lastAsked: Date?
    public var asks: Int
    /// The `CFBundleShortVersionString` the last ask was made from.
    public var lastAskedVersion: String?

    public init(
        firstListened: Date? = nil,
        listeningDays: Int = 0,
        lastAsked: Date? = nil,
        asks: Int = 0,
        lastAskedVersion: String? = nil
    ) {
        self.firstListened = firstListened
        self.listeningDays = listeningDays
        self.lastAsked = lastAsked
        self.asks = asks
        self.lastAskedVersion = lastAskedVersion
    }
}

/// When an App Store review is worth asking for.
///
/// ### Why days listened, and not books finished
///
/// The obvious signal is "they finished something", and it is the wrong one
/// here: **music can never be finished.** `MediaKind.resumesPosition` is false
/// for it, so no position is ever recorded and nothing in a music library ever
/// enters the finished set — the same trapdoor that let a car resume an album
/// over a paused audiobook (`ResumeRule`). A rule built on finishing would
/// therefore never fire at all for someone who only plays music from Navidrome,
/// which is a whole third of what this app is for.
///
/// Distinct days with playback on them is the signal that means the same thing
/// for all three kinds: they came back.
///
/// ### Why the ceilings are lower than the system's
///
/// `SKStoreReviewController` shows at most three prompts in 365 days and
/// silently does nothing on the fourth — which the caller cannot observe. So a
/// caller that asks freely spends its allowance on prompts nobody saw, and then
/// has none left for the moment that would have been a good one. These ceilings
/// sit inside Apple's so that every ask this app makes is one that can actually
/// be shown.
public enum ReviewPromptRule {

    /// Distinct days with playback before the app has earned an ask.
    public static let daysNeeded = 5
    /// How long after the first listen an ask may be made at all, whatever the
    /// day count says. Somebody who tries the app hard for one weekend is
    /// evaluating it, not settled into it.
    public static let settlingIn: TimeInterval = 14 * 24 * 60 * 60
    /// The gap between asks. Deliberately longer than a release cycle.
    public static let betweenAsks: TimeInterval = 120 * 24 * 60 * 60
    /// Ever, on one device.
    public static let mostAsks = 3

    /// - Parameters:
    ///   - isPlaying: whether audio is sounding right now. **A prompt over
    ///     playback is the one case that is actively rude**: this app is used in
    ///     a car and in a kitchen, where a modal alert is either ignored or
    ///     dismissed blind, and a blind dismissal is the same allowance spent
    ///     as a considered one.
    ///   - version: `CFBundleShortVersionString`. One ask per version at most,
    ///     which is also all StoreKit will show.
    public static func shouldAsk(
        _ state: ReviewPromptState,
        version: String,
        isPlaying: Bool,
        now: Date = Date()
    ) -> Bool {
        guard !isPlaying else { return false }
        guard state.listeningDays >= daysNeeded else { return false }
        guard let first = state.firstListened,
              now.timeIntervalSince(first) >= settlingIn else { return false }
        guard state.asks < mostAsks else { return false }
        guard state.lastAskedVersion != version else { return false }
        if let last = state.lastAsked, now.timeIntervalSince(last) < betweenAsks {
            return false
        }
        return true
    }
}

/// The stored half of ``ReviewPromptRule``.
///
/// In Core, and separated from the rule it applies, for the reason everything
/// else here is: the decision is testable without a simulator, without a view
/// and without StoreKit. The app target's only job is to raise the system
/// prompt when this says the moment has come, and to record that it did.
@Observable
@MainActor
public final class ReviewPrompt {

    public private(set) var state: ReviewPromptState

    @ObservationIgnored private let defaults: any KeyValueStore
    @ObservationIgnored private let version: String
    /// Day boundaries in the listener's own calendar, not UTC — "a different
    /// day" has to mean what it means to them.
    @ObservationIgnored private let calendar: Calendar

    private enum Keys {
        static let firstListened = "quietcast.review.firstListened"
        static let listeningDays = "quietcast.review.listeningDays"
        static let lastListenedDay = "quietcast.review.lastListenedDay"
        static let lastAsked = "quietcast.review.lastAsked"
        static let asks = "quietcast.review.asks"
        static let lastAskedVersion = "quietcast.review.lastAskedVersion"
    }

    public init(
        defaults: any KeyValueStore = PlatformDefaults.standard,
        version: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String ?? "0",
        calendar: Calendar = .autoupdatingCurrent
    ) {
        self.defaults = defaults
        self.version = version
        self.calendar = calendar
        state = ReviewPromptState(
            firstListened: defaults.object(forKey: Keys.firstListened) as? Date,
            listeningDays: defaults.integer(forKey: Keys.listeningDays),
            lastAsked: defaults.object(forKey: Keys.lastAsked) as? Date,
            asks: defaults.integer(forKey: Keys.asks),
            lastAskedVersion: defaults.string(forKey: Keys.lastAskedVersion)
        )
    }

    /// Sound actually came out.
    ///
    /// Driven by `PlaybackController.onAudiblePlayback`, which is the only
    /// signal in the transport that means *audible* rather than *asked to
    /// play* — a distinction that matters here because the app cues an item
    /// silently on launch, and a day counted for that is a launch, not a
    /// listen.
    ///
    /// Called on every track boundary as well, so it must be cheap and
    /// idempotent within a day. It is both: the stored day is compared before
    /// anything is written, so an album of twelve tracks counts once, which is
    /// what "days" was supposed to mean.
    public func recordListening(now: Date = Date()) {
        let today = calendar.startOfDay(for: now)
        let last = defaults.object(forKey: Keys.lastListenedDay) as? Date
        guard last.map({ calendar.startOfDay(for: $0) != today }) ?? true else { return }

        defaults.set(today, forKey: Keys.lastListenedDay)
        if state.firstListened == nil {
            state.firstListened = now
            defaults.set(now, forKey: Keys.firstListened)
        }
        state.listeningDays += 1
        defaults.set(state.listeningDays, forKey: Keys.listeningDays)
    }

    public func isDue(isPlaying: Bool, now: Date = Date()) -> Bool {
        ReviewPromptRule.shouldAsk(state, version: version, isPlaying: isPlaying, now: now)
    }

    /// Records that the prompt was raised.
    ///
    /// **Called whether or not anything appeared on screen**, because there is
    /// no way to find out — `requestReview` returns nothing and reports
    /// nothing. Treating a silent no-op as "not asked" would retry it on the
    /// next launch, and the next, forever.
    public func recordAsked(now: Date = Date()) {
        state.lastAsked = now
        state.asks += 1
        state.lastAskedVersion = version
        defaults.set(now, forKey: Keys.lastAsked)
        defaults.set(state.asks, forKey: Keys.asks)
        defaults.set(version, forKey: Keys.lastAskedVersion)
    }
}
