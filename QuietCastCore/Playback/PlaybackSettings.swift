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
    /// Stops at the end of the current chapter for a book, or the episode for a
    /// podcast — the player decides which, because only it knows what is loaded.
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
}
