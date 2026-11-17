import Foundation
#if canImport(OSLog)
import OSLog
#endif
import Synchronization
import Testing
@testable import QuietCastCore

/// The log port (docs/android/shared-code.md §3). What reaches a log is
/// redacted by Core now, not by `os.Logger`, so these are the privacy rules
/// themselves: a regression here writes a server address to a device log.
@Suite("The log port")
struct QuietLogTests {

    final class Recorder: LogWriting {
        let lines = Mutex<[(QuietLog.Level, String, String)]>([])
        let enabled: QuietLog.Level
        init(from enabled: QuietLog.Level = .debug) { self.enabled = enabled }
        func isEnabled(_ level: QuietLog.Level, category: String) -> Bool { level >= enabled }
        func write(_ level: QuietLog.Level, category: String, text: String) {
            lines.withLock { $0.append((level, category, text)) }
        }
        var texts: [String] { lines.withLock { $0.map(\.2) } }
    }

    @Test("Public is shown, private is not, and the default hides text but shows numbers")
    func privacy() {
        let recorder = Recorder()
        let log = QuietLog(category: "test", writer: recorder)
        let host = "music.example.test"
        log.info("public \(3, privacy: .public) \("shown", privacy: .public)")
        log.info("private \(host, privacy: .private)")
        log.info("auto \(host) \(42) \(1.5) \(true)")
        #expect(recorder.texts == [
            "public 3 shown",
            "private <private>",
            "auto <private> 42 1.5 true",
        ])
    }

    @Test("A hashed value matches itself and nothing else, and never shows")
    func hashMask() throws {
        let recorder = Recorder()
        let log = QuietLog(category: "test", writer: recorder)
        log.error("\("home.example.test", privacy: .private(mask: .hash))")
        log.error("\("home.example.test", privacy: .private(mask: .hash))")
        log.error("\("away.example.test", privacy: .private(mask: .hash))")
        let texts = recorder.texts
        #expect(texts[0] == texts[1])
        #expect(texts[0] != texts[2])
        #expect(texts.allSatisfy { $0.hasPrefix("<mask.hash: ") && !$0.contains("example") })
    }

    @Test("Each level goes to the writer as itself")
    func levels() {
        let recorder = Recorder()
        let log = QuietLog(category: "levels", writer: recorder)
        log.debug("d"); log.info("i"); log.notice("n"); log.error("e"); log.fault("f")
        let lines = recorder.lines.withLock { $0 }
        #expect(lines.map(\.0) == [.debug, .info, .notice, .error, .fault])
        #expect(lines.allSatisfy { $0.1 == "levels" })
    }

    @Test("A line nobody collects is never built")
    func lazy() {
        let recorder = Recorder(from: .error)
        let log = QuietLog(category: "test", writer: recorder)
        let built = Mutex(0)
        func expensive() -> Int { built.withLock { $0 += 1 }; return 1 }
        log.debug("\(expensive(), privacy: .public)")
        log.error("\(expensive(), privacy: .public)")
        #expect(built.withLock { $0 } == 1)
        #expect(recorder.texts == ["1"])
    }

    #if canImport(OSLog)
    /// The iOS adapter, through the real unified log: the line arrives, under
    /// the subsystem Console is filtered on, at its level, and redacted.
    ///
    /// What it cannot see: a process reading its own log is shown private
    /// values, so whether the adapter marks the text public is invisible
    /// here (seen: marked `.auto`, this passed). Wrong that way, a sysdiagnose
    /// would read `<private>` for whole lines; nothing would leak.
    @Test("On iOS a line reaches the unified log, redacted")
    func unifiedLog() throws {
        let marker = UUID().uuidString
        let since = Date().addingTimeInterval(-1)
        QuietLog(category: "port-test").error("contract \(marker, privacy: .public) \("secret.example.test", privacy: .private)")

        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let entries = try store.getEntries(at: store.position(date: since))
            .compactMap { $0 as? OSLogEntryLog }
            .filter { $0.composedMessage.contains(marker) }
        let entry = try #require(entries.first, "the line never reached the log")
        #expect(entries.count == 1)
        #expect(entry.subsystem == "uk.co.quietlyuseful.quietcast")
        #expect(entry.category == "port-test")
        #expect(entry.level == .error)
        #expect(entry.composedMessage == "contract \(marker) <private>")
    }
    #endif
}
