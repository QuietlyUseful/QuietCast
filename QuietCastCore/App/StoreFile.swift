import Foundation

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
        /// There, and the system will not let it be read **yet**: a launch
        /// in the background before the phone has been unlocked since it was
        /// switched on. The file is whole and must be neither moved nor
        /// written over; the store asks again later (§3.91).
        case locked
    }

    private static let log = QuietLog(category: "storage")

    /// What is at `url`. A file that exists and cannot be read is moved aside
    /// and reported as missing, so the caller starts empty without writing
    /// over it.
    static func read(_ url: URL) -> Contents {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return .missing }
        do {
            return .data(try Data(contentsOf: url))
        } catch {
            // **Not moved aside when it is only locked.** This used to set
            // every unreadable file aside, and nothing reads one back: so a
            // background launch before the first unlock turned every
            // download record, unsent position and saved queue into a file
            // named `.unreadable-…`, for good.
            if isPermission(error) {
                log.error("\(url.lastPathComponent, privacy: .public) cannot be read yet; left where it is")
                return .locked
            }
            setAside(url, because: "could not be read")
            return .missing
        }
    }

    /// Whether a read failed because the system refused it, as against the
    /// file being damaged.
    static func isPermission(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoPermissionError { return true }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(EPERM) || error.code == Int(EACCES) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return isPermission(underlying) }
        return false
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
