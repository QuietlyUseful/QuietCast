import Foundation

/// The listener's playback preferences: how far the skip buttons move, and what
/// speed a new item starts at.
///
/// In Core rather than the app target for the reason everything else is: it has
/// rules — a default when nothing is stored, a clamp on what is accepted — and
/// `swift test` cannot reach the app target.
///
/// It is also a correctness fix. These settings existed under
/// Settings → Listening Controls and drove **only the RSS-era engine and the
/// lock-screen command centre**; the players people actually used hard-coded
/// their own intervals (−10/+30 in the book player, −15 in the mini player), so
/// changing the setting appeared to do nothing. `PlaybackController` reads this
/// now, and the transport asks it rather than deciding for itself. The lock
/// screen half was lost with the RSS engine and restored on 2026-09-26: see
/// `RemoteCommandBridge.configure`.
@Observable
@MainActor
public final class ListeningSettings {

    /// Bounds, so a stored value from an older build — or a bad write — cannot
    /// produce a skip button that moves by a millisecond or an hour.
    public static let forwardRange: ClosedRange<TimeInterval> = 10...90
    public static let backRange: ClosedRange<TimeInterval> = 5...45

    // Computed over private storage rather than stored with a `didSet` that
    // clamps by reassigning. Under the `@Observable` macro a stored property is
    // rewritten as a computed one, so assigning to it inside its own observer
    // re-enters the generated setter and recurses until the stack goes — which
    // it did, as a signal 11 with no message.

    public var skipForwardSeconds: TimeInterval {
        get { storedForward }
        set {
            let clamped = Self.forwardRange.clamping(newValue)
            guard clamped != storedForward else { return }
            storedForward = clamped
            defaults.set(clamped, forKey: Keys.skipForward)
            onSkipIntervalsChanged?()
        }
    }

    public var skipBackSeconds: TimeInterval {
        get { storedBack }
        set {
            let clamped = Self.backRange.clamping(newValue)
            guard clamped != storedBack else { return }
            storedBack = clamped
            defaults.set(clamped, forKey: Keys.skipBack)
            onSkipIntervalsChanged?()
        }
    }

    /// Told when either skip interval changes. `AppServices` points it at the
    /// player, whose lock-screen commands were configured with the old value.
    @ObservationIgnored public var onSkipIntervalsChanged: (@MainActor () -> Void)?

    public var defaultSpeed: PlaybackSpeed {
        get { storedSpeed }
        set {
            guard newValue != storedSpeed else { return }
            storedSpeed = newValue
            defaults.set(newValue.rawValue, forKey: Keys.defaultSpeed)
        }
    }

    /// Whether connecting to car audio picks up where you left off.
    ///
    /// On by default. The feature is only worth having if it happens without
    /// being asked for — a resume you have to enable per drive is just a play
    /// button in a worse place — and it is bounded on both sides: it never
    /// interrupts audio that is already playing, and `ResumeTrigger.maximumAge`
    /// stops it starting something you had finished with days ago.
    public var resumesInCar: Bool {
        get { storedResumesInCar }
        set {
            guard newValue != storedResumesInCar else { return }
            storedResumesInCar = newValue
            defaults.set(newValue, forKey: Keys.resumesInCar)
        }
    }

    /// Whether to raise a notification when a podcast publishes something new.
    ///
    /// Off by default, unlike the resume above, because it costs the listener a
    /// system permission prompt. Asking for notification access on first launch
    /// for a feature nobody has expressed an interest in is how apps get their
    /// notifications turned off wholesale.
    public var announcesNewEpisodes: Bool {
        get { storedAnnouncesNewEpisodes }
        set {
            guard newValue != storedAnnouncesNewEpisodes else { return }
            storedAnnouncesNewEpisodes = newValue
            defaults.set(newValue, forKey: Keys.announcesNewEpisodes)
        }
    }

    /// Whether shaking the phone while the sleep timer fades gives ten more
    /// minutes (1.3 F5). On by default: it only ever acts in the timer's last
    /// thirty seconds, and a feature for someone half asleep is no use behind
    /// a switch they have to find first.
    public var shakeExtendsSleep: Bool {
        get { storedShakeExtendsSleep }
        set {
            guard newValue != storedShakeExtendsSleep else { return }
            storedShakeExtendsSleep = newValue
            defaults.set(newValue, forKey: Keys.shakeExtendsSleep)
        }
    }

    /// Whether music is played at a similar loudness from track to track
    /// (1.3 F8), and how. Off until the listener asks.
    public var volumeLevelling: VolumeLevelling.Mode {
        get { storedLevelling }
        set {
            guard newValue != storedLevelling else { return }
            storedLevelling = newValue
            defaults.set(newValue.rawValue, forKey: Keys.volumeLevelling)
            onVolumeLevellingChanged?()
        }
    }

    /// Told when levelling changes, so the track playing is levelled, or let
    /// go, at once rather than at the next one.
    @ObservationIgnored public var onVolumeLevellingChanged: (@MainActor () -> Void)?

    private var storedShakeExtendsSleep: Bool
    private var storedLevelling: VolumeLevelling.Mode
    private var storedForward: TimeInterval
    private var storedBack: TimeInterval
    private var storedSpeed: PlaybackSpeed
    private var storedResumesInCar: Bool
    private var storedAnnouncesNewEpisodes: Bool

    @ObservationIgnored private let defaults: any KeyValueStore

    public init(defaults: any KeyValueStore = PlatformDefaults.standard) {
        self.defaults = defaults
        // `object(forKey:)` first: `double(forKey:)` returns 0 for a missing key,
        // which would silently become a zero-second skip button rather than the
        // default.
        let forward = (defaults.object(forKey: Keys.skipForward) as? Double) ?? WatchSkip.defaultForward
        let back = (defaults.object(forKey: Keys.skipBack) as? Double) ?? WatchSkip.defaultBack
        storedForward = Self.forwardRange.clamping(forward)
        storedBack = Self.backRange.clamping(back)
        // `PlaybackSpeed` clamps, so a stored value from any build — including
        // one written before the speed became continuous — is usable rather
        // than discarded.
        storedSpeed = (defaults.object(forKey: Keys.defaultSpeed) as? Double)
            .map(PlaybackSpeed.init) ?? .x1
        // `object(forKey:)` again rather than `bool(forKey:)`, for the same
        // reason: a missing key reads as `false`, which would turn car resume
        // off for everyone who has never opened the setting.
        storedResumesInCar = (defaults.object(forKey: Keys.resumesInCar) as? Bool) ?? true
        storedAnnouncesNewEpisodes =
            (defaults.object(forKey: Keys.announcesNewEpisodes) as? Bool) ?? false
        storedShakeExtendsSleep = (defaults.object(forKey: Keys.shakeExtendsSleep) as? Bool) ?? true
        storedLevelling = (defaults.object(forKey: Keys.volumeLevelling) as? String)
            .flatMap(VolumeLevelling.Mode.init(rawValue:)) ?? .off
    }

    /// The symbol for a skip button of this size.
    ///
    /// Forwarded to `WatchSkip`, which lives in the one file compiled into both
    /// this framework and the Watch target — so the Watch's two buttons draw
    /// the same glyphs from the same rule rather than a second copy of it.
    public static func forwardSymbol(_ seconds: TimeInterval) -> String {
        WatchSkip.forwardSymbol(seconds)
    }

    public static func backSymbol(_ seconds: TimeInterval) -> String {
        WatchSkip.backSymbol(seconds)
    }

    /// Same keys the RSS-era `AppSettingsStore` used, so an existing install
    /// keeps the intervals it was set to rather than silently reverting.
    private enum Keys {
        static let skipForward = "quietcast.skipForwardSeconds"
        static let skipBack = "quietcast.skipBackSeconds"
        static let defaultSpeed = "quietcast.defaultSpeed"
        static let resumesInCar = "quietcast.resumesInCar"
        static let announcesNewEpisodes = "quietcast.podcasts.announceNewEpisodes"
        static let shakeExtendsSleep = "quietcast.sleep.shakeExtends"
        static let volumeLevelling = "quietcast.music.volumeLevelling"
    }

}

extension ClosedRange where Bound == TimeInterval {
    func clamping(_ value: Bound) -> Bound {
        Swift.min(Swift.max(value, lowerBound), upperBound)
    }
}
