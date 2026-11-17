import Foundation

/// How fast to play, as a continuous value.
///
/// This was an eight-case enum, on the reasoning that "a speed picker that can
/// express 1.37× is answering a question nobody asks". That is true of 1.37×
/// and false of **1.05× and 1.1×**, which is the range people actually live in:
/// the jump from 1× to 1.25× is large enough that an audiobook narrator who is
/// slightly too slow has no setting that fits, and every app in this category —
/// Overcast, Audible, Apple Podcasts — offers fine control for exactly that
/// reason.
///
/// A struct rather than an enum, but **not** a bare `Double`:
///
/// - Every value is clamped to `range` and quantised to `step`, so nothing can
///   store a speed the transport cannot honour, and the "same" speed always
///   compares equal however it was arrived at — a slider and a preset button
///   both landing on 1.5 must produce one value, or the checkmark beside the
///   preset flickers off.
/// - The presets survive as `presets`. They are how the value is *usually*
///   chosen, and CarPlay steps through them because a driver cannot use a
///   slider.
public struct PlaybackSpeed: Hashable, Codable, Sendable, Comparable {

    /// Below 0.5 speech is unintelligible; above 3 it is a chipmunk and
    /// `AVPlayer`'s time pitch algorithm stops being usable.
    public static let range: ClosedRange<Double> = 0.5...3.0
    /// Fine enough that 1.05 and 1.1 are both reachable, coarse enough that a
    /// slider lands on a value someone would name.
    public static let step: Double = 0.05

    public let rawValue: Double

    /// Clamps and quantises. Non-failable on purpose: every caller has a
    /// sensible answer for an out-of-range number, and none of them has a
    /// sensible answer for `nil`.
    public init(_ value: Double) {
        guard value.isFinite else {
            rawValue = 1
            return
        }
        let clamped = Swift.min(Swift.max(value, Self.range.lowerBound), Self.range.upperBound)
        // Rounded through an integer number of steps, then back — so 1.5000001
        // and 1.4999999 are the same speed and the preset row does not lose its
        // checkmark to floating-point noise.
        rawValue = (clamped / Self.step).rounded() * Self.step
    }

    public static func < (lhs: PlaybackSpeed, rhs: PlaybackSpeed) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    // MARK: - Presets

    public static let x05 = PlaybackSpeed(0.5)
    public static let x075 = PlaybackSpeed(0.75)
    public static let x1 = PlaybackSpeed(1.0)
    public static let x11 = PlaybackSpeed(1.1)
    public static let x125 = PlaybackSpeed(1.25)
    public static let x15 = PlaybackSpeed(1.5)
    public static let x175 = PlaybackSpeed(1.75)
    public static let x2 = PlaybackSpeed(2.0)
    public static let x25 = PlaybackSpeed(2.5)
    public static let x3 = PlaybackSpeed(3.0)

    /// The quick targets, in order. CarPlay steps through exactly this list, and
    /// the phone's sheet draws it as a row, so the two cannot disagree about
    /// what comes after 1.5×.
    public static let presets: [PlaybackSpeed] = [
        .x075, .x1, .x11, .x125, .x15, .x175, .x2, .x25, .x3
    ]

    // MARK: - Display

    /// `1x`, `1.1x`, `1.35x` — never `1.0x` or `1.35000000000000009x`.
    public var label: String {
        Self.formatter.string(from: rawValue as NSNumber).map { "\($0)x" } ?? "\(rawValue)x"
    }

    private static let formatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 2
        // A speed is a multiplier, not a quantity in the reader's locale — but
        // the decimal separator still is, so this stays locale-aware.
        formatter.numberStyle = .decimal
        return formatter
    }()

    /// The next preset above, wrapping — what CarPlay's one button does.
    public func nextPreset() -> PlaybackSpeed {
        // `first(where:)` rather than an index lookup, because the current speed
        // is very often *not* a preset now that a slider exists, and
        // `firstIndex(of:)` returned nil there — which made the car's speed
        // button do nothing at all for anyone who had touched the slider.
        Self.presets.first { $0 > self } ?? Self.presets[0]
    }

    /// Adjusts by whole steps, for a stepper or an accessibility increment.
    public func adjusted(bySteps steps: Int) -> PlaybackSpeed {
        PlaybackSpeed(rawValue + Double(steps) * Self.step)
    }

    // MARK: - Codable

    /// Encoded as a bare number, which is what the enum's synthesised
    /// conformance produced. A synthesised struct conformance would write
    /// `{"rawValue": 1.5}` instead, and silently fail to decode anything
    /// written by a previous build.
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(try container.decode(Double.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum SleepTimer: Hashable, Sendable {
    case minutes(Int)
    /// Stops at the end of the chapter playing, or of the whole item when it
    /// has no chapters: `stop(for:)` says which, and the label says the same.
    case endOfEpisode

    public static let supported: [SleepTimer] = [
        .minutes(5), .minutes(10), .minutes(15), .minutes(30), .minutes(45), .minutes(60), .endOfEpisode
    ]

    public var label: String {
        switch self {
        case let .minutes(value): CoreStrings.text("\(value) minutes")
        case .endOfEpisode: CoreStrings.text("End of episode")
        }
    }

    /// Where `.endOfEpisode` stops for what is loaded (1.1 B1).
    public enum Stop: Sendable, Equatable {
        case chapter
        case track
        case episode
        case book
    }

    /// One answer for the label and for the player, which stops at the end of
    /// the chapter playing whenever the item has chapters. The label used to
    /// be decided by kind alone, in the view: a podcast with chapters said
    /// "End of episode" and stopped at the end of a chapter, and a book with
    /// none said "End of chapter" and played to its end.
    public static func stop(for item: PlaybackItem?) -> Stop {
        guard let item else { return .chapter }
        if !item.chapters.isEmpty { return .chapter }
        return switch item.kind {
        case .music: .track
        case .podcast: .episode
        case .audiobook: .book
        }
    }

    /// The option's name for what is loaded. A countdown is the same
    /// whatever is playing.
    public func label(for item: PlaybackItem?) -> String {
        guard case .endOfEpisode = self else { return label }
        return switch Self.stop(for: item) {
        case .chapter: CoreStrings.text("End of chapter")
        case .track: CoreStrings.text("End of track")
        case .episode: CoreStrings.text("End of episode")
        case .book: CoreStrings.text("End of book")
        }
    }
}

/// How the sleep timer lowers the player as it ends (1.1 F1), rather than
/// stopping dead. The player's own volume, never the system's.
public enum SleepFade {
    /// How long before the stop the fade begins, in seconds heard.
    public static let duration: TimeInterval = 30

    /// The player's volume with `remaining` seconds to the stop: full until
    /// the last `duration`, then down to silence. Squared, because the ear
    /// hears amplitude on a curve: a straight line sounds like nothing
    /// happening and then a sudden drop at the end.
    public static func volume(remaining: TimeInterval) -> Float {
        guard remaining.isFinite else { return 1 }
        let fraction = min(1, max(0, remaining / duration))
        return Float(fraction * fraction)
    }

    /// Where to leave a book or podcast the timer has paused: back by the
    /// fade, which the listener was most likely asleep for, so pressing play
    /// picks up from something they heard. Nil for music, which keeps no
    /// position, and when nothing was playing at the stop, because then
    /// nothing was missed.
    public static func resumePoint(stoppedAt: TimeInterval, wasPlaying: Bool, kind: MediaKind) -> TimeInterval? {
        guard wasPlaying, kind.resumesPosition else { return nil }
        return max(0, stoppedAt - duration)
    }
}

extension SleepFade {
    /// How much longer a shake buys (1.3 F5), in seconds.
    public static let shakeExtension: TimeInterval = 10 * 60
}

/// Tells a deliberate shake of the phone from being carried (1.3 F5).
///
/// Here rather than beside the accelerometer, because it is a rule: how hard,
/// how many times and how close together. The platform only supplies the
/// numbers (CoreMotion on iPhone, `SensorManager` on Android), in units of
/// gravity, so one phone lying still reads 1.
///
/// A shake is `joltsNeeded` jolts inside `window` seconds. A step while
/// walking peaks near 1.5 g and comes about twice a second, so neither the
/// threshold nor the count is met by a phone in a pocket; a phone picked up
/// off a bedside table is one jolt, not three.
public struct ShakeRecogniser: Sendable {
    /// Acceleration, in g, that counts as a jolt.
    public static let threshold: Double = 2.2
    public static let joltsNeeded = 3
    public static let window: TimeInterval = 1.0
    /// Samples this close together are one jolt seen twice.
    public static let joltSpacing: TimeInterval = 0.08
    /// After a shake, how long before another can be told: one shake is one
    /// extension, however long the hand keeps going.
    public static let rest: TimeInterval = 2.0

    private var jolts: [TimeInterval] = []
    private var lastShake: TimeInterval?

    public init() {}

    /// One accelerometer reading, in g, at `time` seconds on any steady
    /// clock. True when this reading completes a shake.
    public mutating func feed(x: Double, y: Double, z: Double, at time: TimeInterval) -> Bool {
        if let lastShake, time - lastShake < Self.rest { return false }
        let magnitude = (x * x + y * y + z * z).squareRoot()
        guard magnitude.isFinite, magnitude >= Self.threshold else { return false }
        if let last = jolts.last, time - last < Self.joltSpacing { return false }
        jolts.append(time)
        jolts.removeAll { time - $0 > Self.window }
        guard jolts.count >= Self.joltsNeeded else { return false }
        jolts.removeAll()
        lastShake = time
        return true
    }
}
