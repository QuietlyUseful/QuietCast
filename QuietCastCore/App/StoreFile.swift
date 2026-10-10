import Foundation
import os

/// Reading the files that hold the listener's own data: downloads, positions
/// and saved queues (pre-submission hardening CC9).
///
/// All three read with `try?` and started empty when the read or the decode
/// failed, and the next save wrote the empty state over the file. A file a
/// newer build wrote, one field this build cannot decode, a file the system
/// would not yet let it read: each became the loss of every download record,
/// every unsent position, or `last-played.json`, which is the only copy of
/// where a listener was in an album. Now a file that is there and cannot be
/// used is moved aside, bytes untouched, before anything is written.
enum StoreFile {
    enum Contents {
        /// No file: a first launch, or nothing saved yet.
        case missing
        case data(Data)
    }

    private static let log = Logger(subsystem: "uk.co.quietlyuseful.quietcast", category: "storage")

    /// What is at `url`. A file that exists and cannot be read is moved aside
    /// and reported as missing, so the caller starts empty without writing
    /// over it.
    static func read(_ url: URL) -> Contents {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return .missing }
        do {
            return .data(try Data(contentsOf: url))
        } catch {
            setAside(url, because: "could not be read")
            return .missing
        }
    }

    /// Moves `url` to a name beside it that nothing writes to, and returns
    /// that name. For a file that was read and could not be understood.
    @discardableResult
    static func setAside(_ url: URL, because reason: String) -> URL? {
        let stamp = ISO8601DateFormatter.string(
            from: Date(), timeZone: .gmt, formatOptions: [.withYear, .withMonth, .withDay, .withTime]
        )
        let aside = url.deletingLastPathComponent()
            .appending(path: "\(url.lastPathComponent).unreadable-\(stamp)-\(UUID().uuidString.prefix(4))")
        do {
            try FileManager.default.moveItem(at: url, to: aside)
            log.error("\(url.lastPathComponent, privacy: .public) \(reason, privacy: .public); kept as \(aside.lastPathComponent, privacy: .public)")
            return aside
        } catch {
            log.error("\(url.lastPathComponent, privacy: .public) \(reason, privacy: .public) and could not be moved aside: \(LogSafe.describe(error), privacy: .public)")
            return nil
        }
    }
}
