import Foundation

/// Numbers a server sent, made safe to do arithmetic with
/// (pre-submission hardening HS1, HS2).
///
/// `JSONDecoder` refuses NaN and infinity but accepts any finite double,
/// `1e300` included, and any `Int` up to `Int.max`. Swift's `Int(Double)`
/// traps on a value outside `Int`'s range, and `Timecode`, a bookmark's id,
/// CarPlay's duration line and every "percent listened" converted a server's
/// seconds that way: one item with `duration: 1e300`, a chapter ending at
/// `1e300`, a Subsonic song lasting `Int.max` seconds, and the screen that
/// drew it took the app down. Two finite huge offsets also add up to infinity,
/// and `JSONSerialization` raises an Objective-C exception, which Swift
/// cannot catch, when asked to write one into a progress report.
public enum ServerSeconds {
    /// The longest span believed: ten years. Anything longer is not a
    /// recording anyone could have.
    public static let maximum: TimeInterval = 10 * 365 * 24 * 3_600

    /// `value` if it is a number of seconds a listener could have, else nil.
    public static func sanitised(_ value: TimeInterval?) -> TimeInterval? {
        guard let value, value.isFinite, value >= 0, value <= maximum else { return nil }
        return value
    }

    /// `value` pulled into `0...maximum`, NaN read as zero: for a number
    /// that has to be something, such as a position to write into a report.
    public static func clamped(_ value: TimeInterval) -> TimeInterval {
        guard value.isFinite else { return value > 0 ? maximum : 0 }
        return min(max(value, 0), maximum)
    }
}

public extension Int {
    /// `Int(value)`, saturating at the ends instead of trapping, with NaN as
    /// zero. For any conversion of a number that came from a server, or was
    /// computed from one.
    init(saturating value: Double) {
        if value.isNaN {
            self = 0
        } else if value >= Double(Int.max) {
            self = .max
        } else if value <= Double(Int.min) {
            self = .min
        } else {
            self = Int(value)
        }
    }
}

public extension Int64 {
    /// A sum that stops at `Int64.max` rather than trapping. Byte counts are
    /// added up from what servers declared, and a server can declare anything.
    static func saturatingSum<S: Sequence>(_ values: S) -> Int64 where S.Element == Int64 {
        values.reduce(0) { total, value in
            let (sum, overflow) = total.addingReportingOverflow(value)
            return overflow ? (value > 0 ? .max : .min) : sum
        }
    }
}

public extension Sequence where Element == Int64 {
    /// The sum, stopping at `Int64.max` (see `Int64.saturatingSum`).
    var saturatingTotal: Int64 { Int64.saturatingSum(self) }
}
