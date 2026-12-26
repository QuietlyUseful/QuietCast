import Foundation

/// Durable local playback positions, plus the outbox of positions still owed to
/// a server.
///
/// Local storage is the source of truth while listening. A remote value must
/// never rewind something currently playing, and a position recorded offline
/// must survive until it can be sent — losing where someone was in a twelve-hour
/// book is the single most damaging bug this app can have, so positions are
/// written to disk on every durable tick rather than held in memory and flushed.
public actor ProgressStore {

    private static let formatVersion = 1

    private struct Snapshot: Codable {
        var version: Int
        var positions: [String: Entry]
        /// Keys awaiting a successful push.
        var pending: Set<String>
        /// The server's finish rule per `MediaKind.rawValue`.
        ///
        /// Kept here, rather than fetched when needed, because the moment it
        /// matters most is the one with no server: an episode downloaded for a
        /// flight has to reach the same "finished" verdict on the plane that it
        /// would at home.
        ///
        /// **Optional, and the version stays 1, on purpose.** A new
        /// non-optional field would fail to decode a file written by an earlier
        /// build, and this file's decode failure path throws every position
        /// away — losing exactly the data the whole type exists to protect.
        var finishRules: [String: FinishRule]?
    }

    private struct Entry: Codable {
        var position: TimeInterval
        var duration: TimeInterval?
        var isFinished: Bool
        var updatedAt: Date
    }

    private var snapshot: Snapshot
    private let fileURL: URL
    /// The file was there at launch and could not be read yet
    /// (`StoreFile.Contents.locked`). Nothing is written until it has been.
    private var isLocked = false

    /// Reads the file a locked launch could not, keeping what was recorded
    /// since. Returns whether the store may now be written.
    private func unlockIfPossible() -> Bool {
        guard isLocked else { return true }
        switch StoreFile.read(fileURL) {
        case .locked:
            return false
        case .missing:
            isLocked = false
        case let .data(data):
            isLocked = false
            guard var loaded = try? JSONDecoder().decode(Snapshot.self, from: data),
                  loaded.version == Self.formatVersion
            else {
                StoreFile.setAside(fileURL, because: "is not a position list this version can read")
                return true
            }
            for (key, entry) in snapshot.positions { loaded.positions[key] = entry }
            loaded.pending.formUnion(snapshot.pending)
            if let rules = snapshot.finishRules { loaded.finishRules = rules }
            snapshot = loaded
        }
        return true
    }

    public init(directory: URL? = nil) {
        let base = directory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        fileURL = base.appending(path: "quietcast-progress.json")

        // Moved aside rather than written over when it cannot be used (CC9):
        // it holds positions not yet sent to the server.
        var decoded: Snapshot?
        let contents = StoreFile.read(fileURL)
        if case .locked = contents { isLocked = true }
        if case let .data(data) = contents {
            decoded = (try? JSONDecoder().decode(Snapshot.self, from: data)).flatMap {
                $0.version == Self.formatVersion ? $0 : nil
            }
            if decoded == nil {
                StoreFile.setAside(fileURL, because: "is not a position list this version can read")
            }
        }
        if let loaded = decoded {
            snapshot = loaded
        } else {
            snapshot = Snapshot(version: Self.formatVersion, positions: [:], pending: [])
        }
    }

    // MARK: - Reading

    /// Every position on disk.
    ///
    /// Costs nothing: `init` decodes the whole snapshot into memory, so this is
    /// a map over a dictionary rather than a read. That matters because it is
    /// what lets the car show *Resume* before a single network request — the
    /// coordinator's own note says the fallback is "what keeps Resume working
    /// with no signal", and it could not, because the only thing that ever
    /// filled `knownProgress` was a server pull.
    public func all() -> [LocalProgress] {
        _ = unlockIfPossible()
        return snapshot.positions.compactMap { key, entry in
            guard let id = MediaID(key) else { return nil }
            return LocalProgress(
                id: id,
                position: entry.position,
                duration: entry.duration,
                isFinished: entry.isFinished,
                updatedAt: entry.updatedAt
            )
        }
    }

    public func progress(for id: MediaID) -> LocalProgress? {
        _ = unlockIfPossible()
        guard let entry = snapshot.positions[id.description] else { return nil }
        return LocalProgress(
            id: id,
            position: entry.position,
            duration: entry.duration,
            isFinished: entry.isFinished,
            updatedAt: entry.updatedAt
        )
    }

    /// Everything still owed to a server.
    public func pending() -> [LocalProgress] {
        snapshot.pending.compactMap { key in
            guard let id = MediaID(key), let entry = snapshot.positions[key] else { return nil }
            return LocalProgress(
                id: id,
                position: entry.position,
                duration: entry.duration,
                isFinished: entry.isFinished,
                updatedAt: entry.updatedAt
            )
        }
    }

    // MARK: - Re-filing

    /// Re-keys positions whose server identity no longer exists.
    ///
    /// The same migration as `DownloadStore.adoptOrphanedServerIdentities`, on
    /// the other half of what a `MediaID` keys, and it exists for the same
    /// reason: a `serverID` matching no saved descriptor cannot be reached
    /// again by any route, because these ids never leave the app. See §3.53.
    ///
    /// Smaller stakes than the downloads — a book's position comes back from
    /// Audiobookshelf on the next pull, so what is actually being saved here is
    /// the offline record and anything still sitting in the outbox. Worth
    /// keeping anyway: the outbox is the only copy of a position recorded on a
    /// plane, and a key nothing can address is a push that can never be made.
    ///
    /// Two rules, both matching the download version: only where the kind has
    /// exactly one server, and **never over a live entry**. If a position
    /// already exists under the current identity it is the one being kept
    /// current, and the orphan is older by definition.
    @discardableResult
    public func adoptOrphanedServerIdentities(
        knownServerIDs: Set<UUID>,
        currentByKind: [MediaKind: UUID]
    ) -> Int {
        guard !currentByKind.isEmpty else { return 0 }

        var adopted = 0
        for (key, entry) in Array(snapshot.positions) {
            guard let old = MediaID(key),
                  !knownServerIDs.contains(old.serverID),
                  let replacement = currentByKind[old.kind],
                  replacement != old.serverID
            else { continue }

            let adoptedKey = old.onServer(replacement).description
            guard snapshot.positions[adoptedKey] == nil else { continue }

            snapshot.positions.removeValue(forKey: key)
            snapshot.positions[adoptedKey] = entry
            // The outbox holds keys, so it moves with them or the push is owed
            // for something that no longer exists.
            if snapshot.pending.remove(key) != nil {
                snapshot.pending.insert(adoptedKey)
            }
            adopted += 1
        }

        if adopted > 0 {
            ServerLog.library.info(
                "Re-filed \(adopted, privacy: .public) position(s) onto their server's current identity"
            )
            persist()
        }
        return adopted
    }

    // MARK: - Writing

    /// Records a position and marks it as owed to the server.
    ///
    /// - Parameter needsPush: `false` for kinds the server cannot store — music
    ///   on Subsonic has no resume position, so queueing one would build an
    ///   outbox that can never drain.
    public func record(
        _ id: MediaID,
        position: TimeInterval,
        duration: TimeInterval?,
        isFinished: Bool = false,
        needsPush: Bool = true,
        now: Date = Date()
    ) {
        let key = id.description
        snapshot.positions[key] = Entry(
            position: position,
            duration: duration,
            // **The rule is applied here and nowhere else.** It used to be a
            // hardcoded five seconds in this file, with the server separately
            // applying whatever its library said — two rules for one fact, and
            // an episode that was finished on one device and not the other.
            // Every write of a position goes through this method, so this is
            // the choke point; a caller computing it for itself would put the
            // second rule straight back.
            isFinished: isFinished || finishRule(for: id.kind).isFinished(
                position: position,
                duration: duration
            ),
            updatedAt: now
        )
        if needsPush {
            snapshot.pending.insert(key)
        }
        persist()
    }

    /// Accepts a position the server reported, if it is newer than what we hold.
    ///
    /// Last-write-wins by timestamp, matching Audiobookshelf's own model. A
    /// remote value is refused when local is newer, which is what stops another
    /// device's stale position rewinding this one.
    @discardableResult
    public func merge(_ remote: RemoteProgress) -> Bool {
        let key = remote.id.description

        // **An unsent decision outranks last-write-wins; an unsent position
        // does not.**
        //
        // `merge` overwrites the entry *and clears its outbox flag*, so a remote
        // value with a newer timestamp discards whatever local held — including
        // a mark-as-played the server has never been told about. That is the
        // downloaded-episode case: marked played on a plane, and gone by the
        // time it landed, because `refreshAll` flushes before it pulls but
        // `startPosition`'s pull does not — so merely playing something else was
        // enough to lose it, silently and with the outbox flag cleared behind
        // it.
        //
        // Only "finished" is protected, and only while it is still owed. A
        // position is a byproduct of listening and the newest one should win,
        // which is Audiobookshelf's own model and rule 3 above. Being finished
        // is something a person chose, and a choice the server has not heard yet
        // cannot be stale. The window closes as soon as the push lands:
        // `markPushed` clears the flag and the server is authoritative again.
        if snapshot.pending.contains(key),
           snapshot.positions[key]?.isFinished == true,
           !remote.isFinished {
            return false
        }

        if let existing = snapshot.positions[key], existing.updatedAt >= remote.updatedAt {
            return false
        }

        snapshot.positions[key] = Entry(
            position: remote.position,
            duration: remote.duration,
            isFinished: remote.isFinished,
            updatedAt: remote.updatedAt
        )
        // The server already knows this one.
        snapshot.pending.remove(key)
        persist()
        return true
    }

    /// Clears the outbox flag for what a push delivered.
    ///
    /// **Only where the record is still the one that was sent**
    /// (pre-submission hardening CC11). A push can take two minutes offline;
    /// a position recorded, or a "mark as unplayed", in that time had its flag
    /// cleared by the push of the older one, so the newer decision was never
    /// sent, and the next merge adopted the server's older state over it.
    public func markPushed(_ pushed: [LocalProgress]) {
        for sent in pushed {
            let key = sent.id.description
            guard snapshot.positions[key]?.updatedAt == sent.updatedAt else { continue }
            snapshot.pending.remove(key)
        }
        persist()
    }

    public func clear() {
        snapshot = Snapshot(version: Self.formatVersion, positions: [:], pending: [])
        persist()
    }

    private func persist() {
        guard unlockIfPossible() else { return }
        do {
            try JSONEncoder().encode(snapshot).write(to: fileURL, options: .atomic)
        } catch {
            ServerLog.library.error(
                "Progress write failed: \(LogSafe.describe(error), privacy: .public)"
            )
        }
    }

    // MARK: - Finish rules

    /// Adopts the servers' *Mark media item as finished when* settings.
    ///
    /// Written through to disk so the rule outlives the connection that
    /// supplied it. Unchanged rules do not rewrite the file — this is called on
    /// every `attach`, and `persist()` writes the whole snapshot.
    public func setFinishRules(_ rules: [MediaKind: FinishRule]) {
        let stored = Dictionary(uniqueKeysWithValues: rules.map { ($0.key.rawValue, $0.value) })
        guard stored != snapshot.finishRules else { return }
        snapshot.finishRules = stored
        persist()
        ServerLog.library.info("Finish rules updated for \(stored.count, privacy: .public) kind(s)")
    }

    /// What counts as finished for this kind.
    ///
    /// Falls back to Audiobookshelf's own default rather than to something of
    /// this app's invention: before a server has been asked, agreeing with what
    /// the server would do unconfigured is the closest we can get to right.
    public func finishRule(for kind: MediaKind) -> FinishRule {
        snapshot.finishRules?[kind.rawValue] ?? .audiobookshelfDefault
    }
}

/// Decides where to start playing.
public enum ResumePolicy {

    /// How far to rewind when picking a book back up.
    ///
    /// Proportional to time away, because the amount of context you have lost
    /// scales with it: a few seconds after a brief pause, up to half a minute
    /// after a night's sleep. Fixed rewinds are either useless or annoying at
    /// one end of that range.
    public static func backStep(sinceLastPlayed interval: TimeInterval) -> TimeInterval {
        switch interval {
        case ..<60: 0
        case ..<600: 5
        case ..<3_600: 10
        case ..<86_400: 20
        default: 30
        }
    }

    /// The position to start at, given what is known locally.
    ///
    /// Returns zero for a finished item so that replaying starts from the
    /// beginning rather than the last frame, and for kinds that do not resume.
    public static func startPosition(
        for progress: LocalProgress?,
        kind: MediaKind,
        now: Date = Date()
    ) -> TimeInterval {
        guard kind.resumesPosition, let progress, !progress.isFinished else { return 0 }
        // At the very end without the mark: a server whose rule is a
        // percentage never gives it at 100, and another app can take it off.
        // It opened at its last second, paused, with nothing to play (§3.100).
        if let duration = progress.duration, duration > 0, progress.position >= duration - 1 { return 0 }

        let rewind = backStep(sinceLastPlayed: now.timeIntervalSince(progress.updatedAt))
        return max(0, progress.position - rewind)
    }
}
