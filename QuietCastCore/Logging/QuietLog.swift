import Foundation

/// Where Core writes a log line, on either platform: the log port
/// (docs/android/shared-code.md §3).
///
/// Was `os.Logger`, which Android does not have. The call sites read as they
/// did, privacy and all (`\(count, privacy: .public)`), so
/// `PublicLogLintTests` still reads every public line; what changed is who
/// redacts. `os.Logger` redacted a private value when the line was read, and
/// showed it to a debugger or a logging profile; **this redacts it before
/// the line leaves Core, always**, so neither platform's log ever holds a
/// server address, Debug build or not. `SystemLogWriter` (iOS) and
/// `LogcatWriter` (Android) only carry the finished text.
///
/// A message is an autoclosure and a writer is asked first, so a line nobody
/// is collecting is never built.
public struct QuietLog: Sendable {
    public enum Level: Int, Sendable, Comparable {
        case debug, info, notice, error, fault

        public static func < (lhs: Level, rhs: Level) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public static let subsystem = "uk.co.quietlyuseful.quietcast"

    public let category: String
    private let writer: any LogWriting

    public init(category: String, writer: any LogWriting = PlatformLog.writer) {
        self.category = category
        self.writer = writer
    }

    public func debug(_ message: @autoclosure () -> QuietLogMessage) { write(.debug, message) }
    public func info(_ message: @autoclosure () -> QuietLogMessage) { write(.info, message) }
    public func notice(_ message: @autoclosure () -> QuietLogMessage) { write(.notice, message) }
    public func error(_ message: @autoclosure () -> QuietLogMessage) { write(.error, message) }
    public func fault(_ message: @autoclosure () -> QuietLogMessage) { write(.fault, message) }

    private func write(_ level: Level, _ message: () -> QuietLogMessage) {
        guard writer.isEnabled(level, category: category) else { return }
        writer.write(level, category: category, text: message().text)
    }
}

/// The port: one per platform, in `PlatformLog`. It is handed text that is
/// already redacted, and must not log anything else.
public protocol LogWriting: Sendable {
    func isEnabled(_ level: QuietLog.Level, category: String) -> Bool
    func write(_ level: QuietLog.Level, category: String, text: String)
}

/// What a value interpolated into a log line may show. The same spelling as
/// `os.Logger`'s, and the same default: a number or a Bool is shown, anything
/// else is not.
public struct QuietLogPrivacy: Sendable, Equatable {
    public enum Mask: Sendable, Equatable { case hash }

    enum Kind: Equatable { case auto, shown, hidden, hashed }
    let kind: Kind

    public static let auto = QuietLogPrivacy(kind: .auto)
    public static let `public` = QuietLogPrivacy(kind: .shown)
    public static let `private` = QuietLogPrivacy(kind: .hidden)
    public static func `private`(mask: Mask) -> QuietLogPrivacy { QuietLogPrivacy(kind: .hashed) }
}

public struct QuietLogMessage: ExpressibleByStringInterpolation, Sendable {
    public let text: String

    public init(stringLiteral value: String) { text = value }
    public init(stringInterpolation: StringInterpolation) { text = stringInterpolation.text }

    public struct StringInterpolation: StringInterpolationProtocol {
        var text = ""

        public init(literalCapacity: Int, interpolationCount: Int) {
            text.reserveCapacity(literalCapacity + interpolationCount * 8)
        }

        public mutating func appendLiteral(_ literal: String) { text += literal }

        public mutating func appendInterpolation<T>(_ value: T, privacy: QuietLogPrivacy = .auto) {
            switch privacy.kind {
            case .shown:
                text += String(describing: value)
            case .auto where value is any BinaryInteger || value is any BinaryFloatingPoint || value is Bool:
                text += String(describing: value)
            case .hashed:
                text += QuietLogMessage.mask(String(describing: value))
            case .auto, .hidden:
                text += "<private>"
            }
        }
    }

    /// The same value masks the same way for the life of the process, so two
    /// lines about one server can be matched, and a different value differently.
    /// The seed is the process's own, so a mask does not survive a relaunch and
    /// cannot be looked up.
    static func mask(_ value: String) -> String {
        var hasher = Hasher()
        hasher.combine(value)
        let hash = UInt32(truncatingIfNeeded: hasher.finalize())
        let hex = String(hash, radix: 16)
        return "<mask.hash: \(String(repeating: "0", count: 8 - hex.count))\(hex)>"
    }
}
