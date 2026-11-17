#if canImport(os)
import os
import Synchronization

/// The log port on Apple platforms: the unified log, under the subsystem and
/// categories Console has always been filtered on. The text arrives redacted
/// (`QuietLog`), so it goes in whole, as public.
public enum PlatformLog {
    public static let writer: any LogWriting = SystemLogWriter()
}

final class SystemLogWriter: LogWriting {
    private let logs = Mutex<[String: OSLog]>([:])

    private func log(_ category: String) -> OSLog {
        logs.withLock { logs in
            if let log = logs[category] { return log }
            let log = OSLog(subsystem: QuietLog.subsystem, category: category)
            logs[category] = log
            return log
        }
    }

    func isEnabled(_ level: QuietLog.Level, category: String) -> Bool {
        log(category).isEnabled(type: Self.type(level))
    }

    func write(_ level: QuietLog.Level, category: String, text: String) {
        Logger(log(category)).log(level: Self.type(level), "\(text, privacy: .public)")
    }

    static func type(_ level: QuietLog.Level) -> OSLogType {
        switch level {
        case .debug: .debug
        case .info: .info
        case .notice: .default
        case .error: .error
        case .fault: .fault
        }
    }
}
#endif
