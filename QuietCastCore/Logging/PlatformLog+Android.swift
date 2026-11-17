#if os(Android)
import Foundation

/// The log port on Android: logcat, tagged with the category. A release build
/// writes errors and faults only (docs/android/shared-code.md §3). The text
/// arrives redacted (`QuietLog`).
public enum PlatformLog {
    public static let writer: any LogWriting = LogcatWriter()
}

// From liblog (`<android/log.h>`), which the Android build links.
@_silgen_name("__android_log_write")
private func androidLogWrite(_ priority: Int32, _ tag: UnsafePointer<CChar>, _ text: UnsafePointer<CChar>) -> Int32

struct LogcatWriter: LogWriting {
    func isEnabled(_ level: QuietLog.Level, category: String) -> Bool {
        #if DEBUG
        true
        #else
        level >= .error
        #endif
    }

    func write(_ level: QuietLog.Level, category: String, text: String) {
        _ = androidLogWrite(Self.priority(level), category, text)
    }

    // android_LogPriority: DEBUG 3, INFO 4, WARN 5, ERROR 6, FATAL 7.
    static func priority(_ level: QuietLog.Level) -> Int32 {
        switch level {
        case .debug: 3
        case .info, .notice: 4
        case .error: 6
        case .fault: 7
        }
    }
}
#endif
