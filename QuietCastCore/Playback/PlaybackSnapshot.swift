import Foundation

/// What was playing, well enough to start it again.
///
/// This exists because **music has no position to come back to.** For books and
/// podcasts the server remembers where you were — `ProgressCoordinator` already
/// pulls that, and `resumesPosition` is true for both. For music it is false and
/// `record(_:position:duration:)` returns early, by design: nobody wants to
/// rejoin a song 40 seconds in three days later.
///
/// But "carry on with the album" is a real thing to want in a car, and no
/// server-side position can express it, because the thing being resumed is the
/// *queue*, not a moment. So the queue is what gets saved.
///
/// Kept small deliberately: entries only, capped. A playlist of two thousand
/// tracks would otherwise write a megabyte of JSON on every track change.
public struct PlaybackSnapshot: Equatable, Codable, Sendable {

    /// Enough for any album and any sane playlist; beyond this the tail is
    /// dropped and the queue simply ends earlier than it did.
    public static let maximumEntries = 300

    /// **In play order.** `PlaybackQueue.position` indexes `order`, not
    /// `entries`, and shuffle lives in that indirection — so a snapshot storing
    /// the raw entries plus an index would resume a shuffled queue at the wrong
    /// track. Flattening to play order here means restoring is just "play these,
    /// starting at this one", and there is no second copy of the shuffle rule to
    /// disagree with the first.
    ///
    /// The shuffle itself is kept beside this, in `unshuffledPositions`, so a
    /// resumed shuffled queue keeps the order it had *and* still unshuffles
    /// back to the album's.
    public private(set) var entries: [MediaEntry]
    public private(set) var index: Int
    /// Where the current item was, in item time.
    ///
    /// Recorded for every kind — `PlaybackController.snapshot` reads its live
    /// `itemTime` and does not care what is playing. An earlier comment here
    /// claimed this was "zero for music", which was never true of the value; it
    /// described what the *restore* paths then did with it, which was throw it
    /// away. See ``resumeOffset``.
    public let itemTime: TimeInterval
    public let updatedAt: Date
    /// The collection the queue was started from, for the player's "Playing
    /// from", which a relaunch used to lose because only the queue was saved
    /// (tracker P3.3c). `nil` for a queue with no one collection behind it,
    /// and in every file saved before this existed, which decode as before.
    ///
    /// A `var` set after construction, like `MediaEntry.album`, so none of the
    /// places that build a snapshot gains a defaulted parameter it could drop.
    public var origin: MediaEntry?

    /// What the queue did at its end, as it was when saved.
    ///
    /// **Shuffle and repeat were lost on every relaunch** (developer,
    /// 2026-10-04): neither was saved, and the restore built its queue with
    /// shuffle off and repeat from a player that had only just started, which
    /// is off. `nil` in every file saved before then, which restore as they
    /// did.
    public var repeatMode: RepeatMode?

    /// For a shuffled queue, where each entry sits in the queue's own order:
    /// `entries[k]` is the `unshuffledPositions[k]`th of the album. What lets a
    /// restored queue still be shuffled, and still unshuffle back to the
    /// album's order rather than to the shuffle it was saved in. `nil` for a
    /// queue that was not shuffled, and in every file saved before 2026-10-04.
    public var unshuffledPositions: [Int]?

    public init(
        entries: [MediaEntry],
        index: Int,
        itemTime: TimeInterval,
        updatedAt: Date
    ) {
        let window = Self.window(count: entries.count, index: index)
        self.entries = Array(entries[window])
        self.index = index - window.lowerBound
        self.itemTime = itemTime
        self.updatedAt = updatedAt
    }

    /// A queue as it stands, shuffle and repeat included: what
    /// `PlaybackController.snapshot` saves.
    public init(queue: PlaybackQueue, itemTime: TimeInterval, updatedAt: Date) {
        self.init(entries: queue.playOrder, index: queue.position, itemTime: itemTime, updatedAt: updatedAt)
        repeatMode = queue.repeatMode
        guard queue.isShuffled else { return }
        // The same window as the entries, ranked, so the part of a long queue
        // that is kept still unshuffles into its own tracks' album order.
        let kept = Array(queue.order[Self.window(count: queue.order.count, index: queue.position)])
        let rank = Dictionary(kept.sorted().enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        unshuffledPositions = kept.map { rank[$0] ?? 0 }
    }

    /// Which part of a long queue is kept: trimmed around the current item
    /// rather than from the front, so a snapshot taken deep into a long
    /// playlist keeps what is about to play instead of the two hundred tracks
    /// already behind it. One rule, for the entries and their shuffle alike.
    static func window(count: Int, index: Int) -> Range<Int> {
        guard count > maximumEntries else { return 0..<count }
        let start = min(max(0, index), count - maximumEntries)
        return start..<(start + maximumEntries)
    }

    /// The queue this describes, shuffled and repeating as it was saved.
    ///
    /// - Parameter fallback: the repeat to use for a file saved before repeat
    ///   was, which is what such a restore always used.
    public func restoredQueue(repeating fallback: RepeatMode) -> PlaybackQueue {
        let repeatMode = self.repeatMode ?? fallback
        guard let positions = unshuffledPositions,
              positions.count == entries.count,
              Set(positions) == Set(entries.indices)
        else {
            return PlaybackQueue(entries: entries, startingAt: index, repeatMode: repeatMode)
        }
        // Back into the album's order; the play order is the positions.
        var albumOrder = entries
        for (slot, position) in positions.enumerated() {
            albumOrder[position] = entries[slot]
        }
        return .restoring(entries: albumOrder, order: positions, position: index, isShuffled: true, repeatMode: repeatMode)
    }

    /// The same queue, at another of its entries. Copied whole, as `refiled` is.
    func moved(to slot: Int) -> PlaybackSnapshot {
        guard entries.indices.contains(slot) else { return self }
        var moved = self
        moved.index = slot
        return moved
    }

    /// The same queue, addressed through a server whose local id has changed.
    ///
    /// **Copied whole, with one field changed.** It was rebuilt through
    /// `init`, which drops every field added after it was written, and the
    /// shuffle and repeat fields would have been the first: a server's id
    /// changing would have quietly unshuffled a saved queue.
    public func refiled(onto serverID: UUID) -> PlaybackSnapshot {
        var refiled = self
        refiled.entries = entries.map { $0.refiled(onto: serverID) }
        refiled.origin = origin?.refiled(onto: serverID)
        return refiled
    }

    /// Whether any cover in this queue carries a credential an older build
    /// signed into it.
    var carriesCredentials: Bool {
        entries.contains { $0.artwork.carriesCredentials } || origin?.artwork.carriesCredentials == true
    }

    /// The same queue with every cover's credential taken out. Copied whole,
    /// like `refiled(onto:)`, with entries copied whole and one field changed.
    func redactingCredentials() -> PlaybackSnapshot {
        var clean = self
        clean.entries = entries.map { entry in
            var copy = entry
            copy.artwork = entry.artwork.redacted
            return copy
        }
        if var origin {
            origin.artwork = origin.artwork.redacted
            clean.origin = origin
        }
        return clean
    }

    /// The item the snapshot would start with, if it is still addressable.
    public var current: MediaEntry? {
        entries.indices.contains(index) ? entries[index] : nil
    }

    public var isUsable: Bool { current != nil }

    /// Whether the queue goes on after the current item: what "Next" would
    /// reach. Repeat is not counted; a book that would only come round to
    /// itself has nothing after it.
    public var hasEntryAfterCurrent: Bool { entries.indices.contains(index + 1) }

    /// Where restoring this snapshot should start the current item, or `nil` for
    /// "ask `ProgressCoordinator`".
    ///
    /// The two kinds want opposite things, and getting this backwards is a
    /// regression either way.
    ///
    /// **Music: this snapshot's own `itemTime`.** Navidrome stores no position,
    /// so `ProgressCoordinator.startPosition` returns 0 for `.music` and always
    /// will — this file is the only record that exists of where an album got to.
    /// Every restore path used to discard it and restart the track.
    ///
    /// **Books and podcasts: `nil`, deliberately.** Their position is on the
    /// server, `resumesPosition` is true, and the coordinator pulls the remote
    /// value before deciding. Forcing this snapshot's `itemTime` on them would
    /// override a newer position set on another device with whatever this phone
    /// last saw locally — turning a working cross-device resume into a rewind.
    public var resumeOffset: TimeInterval? {
        guard let current else { return nil }
        guard !current.id.kind.resumesPosition else { return nil }
        // **A position longer than the thing it is a position in is not a
        // position.** `PlaybackController.snapshot` could write one queue's
        // entries against another item's clock, and a real device cued an
        // album at `29426s` into a 270-second track — the audiobook's place,
        // in the music slot. That is fixed at the source, but **the bad number
        // is already on disk** and nothing re-downloads a snapshot: the fix
        // cannot reach it, the same way a manifest's captured metadata cannot
        // be reached (§3.57).
        //
        // So it is also rejected here. `TimelineCursor` would clamp it to the
        // end of the track, which restores the album to the last second of its
        // first song — indistinguishable from a finished queue and impossible
        // to tell from a real ending. Starting over is the honest answer when
        // the only record left is nonsense.
        //
        // Guarded on the server having stated a duration at all: `nil` means
        // unknown, and refusing an unknown would throw away good positions.
        if let duration = current.duration, duration > 0, itemTime > duration {
            return nil
        }
        return itemTime
    }

    /// Where the current item sits in the queue, 1-based — `nil` when the queue
    /// is a single item and "track 1 of 1" would be noise.
    ///
    /// Counted against `entries`, which for a queue longer than
    /// ``maximumEntries`` is the trimmed window rather than the original. An
    /// album or any ordinary playlist is well inside the cap and reads exactly
    /// right; a four-thousand-track shuffle of everything would say "track 150
    /// of 300", which is honest about what can actually be restored.
    public var trackNumber: Int? {
        entries.count > 1 ? index + 1 : nil
    }

    public var trackCount: Int { entries.count }

    /// Whether the saved position is far enough in to be worth telling the
    /// listener about.
    ///
    /// Below this it is the top of the track in all but name, and "0:04 in" on a
    /// card is clutter that reads as precision about nothing.
    public static let significantResumeOffset: TimeInterval = 30

    public var hasSignificantOffset: Bool {
        (resumeOffset ?? 0) >= Self.significantResumeOffset
    }
}

/// Persists the snapshot across launches, **one slot per kind**.
///
/// A file rather than `UserDefaults`: this can be a few hundred entries, and
/// `UserDefaults` is loaded whole on every launch by everything that reads it.
///
/// ### Why per kind, and not one slot
///
/// It was one slot, and that lost a listener's album. Playing a podcast
/// overwrote the music snapshot, and **for music that snapshot is the only
/// record that exists**: `MediaKind.resumesPosition` is false for it, so
/// `ProgressCoordinator.record` returns before storing anything and no server
/// is asked to remember either. Navidrome does not keep positions and never
/// will. So one tap on a podcast permanently destroyed both where the album had
/// got to and the queue it was playing — reported as "I've just switched from
/// playing an album, to playing a podcast and now I can't switch back to my
/// album and I've lost my progress with the album."
///
/// Books and podcasts were never at risk in the same way — their positions come
/// back from the server — but they were evicting each other's *queues* for the
/// same reason, so the fix is the same fix and is applied to all three rather
/// than special-cased to the one kind that noticed.
/// ### Why `@Observable`
///
/// Home's Continue listening shelf is drawn from these snapshots, so it has to
/// track them or it shows a card for something that is no longer saved. It did
/// exactly that: dismissing the mini player forgot the queue on disk and the
/// card sat there anyway, because `HomeView.body` reads no observable property
/// of the player either — nothing told it to look again until the tab was
/// rebuilt for some unrelated reason.
///
/// Loaded in `init` rather than lazily, which the laziness cost nothing to
/// give up: one small JSON file, and `AppServices` reads it during launch
/// anyway. It also removes the hazard the lazy version would have acquired the
/// moment this became observable — a first read from inside a view's `body`
/// would have written to tracked state during the update it was part of.
@Observable
@MainActor
public final class PlaybackSnapshotStore {

    @ObservationIgnored private let url: URL
    private var cached: [MediaKind: PlaybackSnapshot] = [:]

    public init(directory: URL? = nil) {
        let base = directory ?? FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        self.url = base.appendingPathComponent("last-played.json")
        load()
    }

    /// The most recently played queue of any kind.
    ///
    /// "The thing I was last doing", regardless of what kind it was. Unchanged
    /// in meaning from when this class held exactly one snapshot.
    ///
    /// **Nothing in the app decides what to resume from this any more.** Three
    /// call sites used to — a car, a launch and a Siri intent — and two of them
    /// asked a subtly different question, which is how a car came to start an
    /// album over a paused audiobook. `ResumeRule` is the one place that
    /// decides now, and it reads ``resumables``. This stays for anything that
    /// wants to *describe* the last thing played rather than act on it.
    public var snapshot: PlaybackSnapshot? {
        cached.values.filter(\.isUsable).max { $0.updatedAt < $1.updatedAt }
    }

    /// The saved queue for one kind, if there is one.
    public func snapshot(for kind: MediaKind) -> PlaybackSnapshot? {
        guard let snapshot = cached[kind], snapshot.isUsable else { return nil }
        return snapshot
    }

    /// Every saved queue, most recently played first.
    ///
    /// Home offers these back. An album and a podcast are two separate things to
    /// carry on with, and which one a listener wants next is not for this app to
    /// guess by throwing the other away.
    public var resumables: [PlaybackSnapshot] {
        _ = unlockIfPossible()
        return cached.values.filter(\.isUsable).sorted { $0.updatedAt > $1.updatedAt }
    }

    public func save(_ snapshot: PlaybackSnapshot) {
        // Nothing addressable to come back to is worse than no snapshot, because
        // it makes the car think there is something to resume and then fail. So
        // it is not stored.
        //
        // **It does not clear anything either, which is what it used to do.**
        // One unusable save wiped all three slots — an album, a book and a
        // podcast, every saved queue in the app — on the strength of one bad
        // value. This file is the only record that exists of where an album got
        // to (§3.34), so `clear()` here was a whole listening history deleted by
        // a guard failing, and it would have looked exactly like the car
        // "forgetting" everything for no reason.
        guard snapshot.isUsable, let kind = snapshot.current?.id.kind else {
            PlaybackLog.engine.error("Refused to save a queue with nothing addressable in it")
            return
        }
        cached[kind] = snapshot
        write()
    }

    public func clear() {
        cached = [:]
        try? FileManager.default.removeItem(at: url)
    }

    /// Forgets one kind's saved queue, leaving the others alone.
    ///
    /// What dismissing the mini player means. `clear()` is the wrong tool for
    /// it and always was: the slots are per kind precisely so that putting a
    /// podcast away cannot take an album with it, and a dismissal that emptied
    /// the file would be §3.34 committed on purpose rather than by accident.
    ///
    /// Deliberately **only the queue**. A book or an episode also has a real
    /// position, held by `ProgressStore` and synced to Audiobookshelf, and a
    /// swipe must not touch that — "I'm done with this" already exists as Mark
    /// as played, which says so out loud and pushes it to the server. So for
    /// spoken word this drops the saved queue and the item keeps its ordinary
    /// Continue listening row; for music, where the queue is the only record
    /// there is, the card goes.
    public func forget(kind: MediaKind) {
        guard cached.removeValue(forKey: kind) != nil else { return }
        // The last one out takes the file with it, rather than leaving an empty
        // object behind for `load` to decode on every launch.
        cached.isEmpty ? try? FileManager.default.removeItem(at: url) : write()
    }

    /// Re-files saved queues whose server identity no longer exists.
    ///
    /// The third of the three stores keyed on a `MediaID` — see
    /// `DownloadStore.adoptOrphanedServerIdentities` and §3.53 — and the one
    /// with the most to lose. `MediaKind.resumesPosition` is false for music,
    /// so **this file holds the only record of where an album had got to**;
    /// every other copy of a position exists somewhere else as well.
    ///
    /// An orphaned snapshot does not merely resume in the wrong place, it
    /// cannot resume at all: `resolveItem` routes by kind and would ask the
    /// live server for an id under a dead identity, `resolveOffline` would find
    /// no manifest, and Home's Resume rows would fail on the tap. So this runs
    /// even for a kind whose positions come back from a server.
    ///
    /// Entries are re-filed rather than the file being cleared, because
    /// dropping it is the §3.34 bug again — the queue somebody was in the
    /// middle of, thrown away by an upgrade.
    ///
    /// Unlike the other two there is no collision to guard against: the file is
    /// keyed by `MediaKind`, so a snapshot is replaced in place rather than
    /// re-keyed, and the only question is whether its entries name a server
    /// that is still there.
    @discardableResult
    public func adoptOrphanedServerIdentities(
        knownServerIDs: Set<UUID>,
        currentByKind: [MediaKind: UUID]
    ) -> Int {
        guard !currentByKind.isEmpty else { return 0 }

        var adopted = 0
        for (kind, snapshot) in cached {
            guard let replacement = currentByKind[kind] else { continue }
            let orphaned = snapshot.entries.contains {
                !knownServerIDs.contains($0.id.serverID) && $0.id.serverID != replacement
            }
            guard orphaned else { continue }

            // Every entry in one snapshot came from one server — a queue cannot
            // mix kinds, and a kind has one server — so the whole list moves or
            // none of it does. Partial would be a queue that plays half way and
            // then cannot resolve the next track.
            cached[kind] = snapshot.refiled(onto: replacement)
            adopted += 1
        }

        if adopted > 0 {
            PlaybackLog.engine.info(
                "Re-filed \(adopted, privacy: .public) saved queue(s) onto their server's current identity"
            )
            write()
        }
        return adopted
    }

    /// The file could not be read at launch (`StoreFile.Contents.locked`).
    @ObservationIgnored private var isLocked = false

    /// Reads the file a locked launch could not. Returns whether it may now
    /// be written.
    private func unlockIfPossible() -> Bool {
        guard isLocked else { return true }
        isLocked = false
        load()
        return !isLocked
    }

    private func write() {
        guard unlockIfPossible() else { return }
        guard let data = try? JSONEncoder().encode(cached) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Reads the file, accepting either shape.
    ///
    /// The old format was a bare `PlaybackSnapshot`; the new one is keyed by
    /// kind. Tried in that order — new first — because a bare snapshot cannot
    /// decode as the dictionary (its `entries` key holds an array, not a
    /// snapshot) and so fails cleanly, whereas the reverse is not guaranteed.
    /// A file written before this change is filed under its own kind rather
    /// than discarded: it is very likely the album someone was in the middle
    /// of, and dropping it on upgrade would be this bug one last time.
    private func load() {
        // The only record music has of where a listener was (CC9): a file
        // this cannot read is moved aside, never written over.
        let contents = StoreFile.read(url)
        // There and not readable yet: nothing is written until it has been
        // read, or the only record of an album's place is written over.
        if case .locked = contents {
            isLocked = true
            return
        }
        guard case let .data(data) = contents else { return }
        let saved = cached

        if let byKind = try? JSONDecoder().decode([MediaKind: PlaybackSnapshot].self, from: data) {
            // Whatever was saved while the file was locked is newer.
            cached = byKind.merging(saved) { _, newer in newer }
            // **A file an older build wrote can hold a signed cover URL**, and
            // nothing else would ever rewrite it: a listener who never plays
            // again keeps the credential on disk, and in their backups, for
            // good. So it is cleaned here, once, on the way in (§3.73).
            if byKind.values.contains(where: \.carriesCredentials) {
                cached = byKind.mapValues { $0.redactingCredentials() }
                write()
            }
            return
        }
        if let single = try? JSONDecoder().decode(PlaybackSnapshot.self, from: data) {
            if let kind = single.current?.id.kind {
                cached = [kind: single.redactingCredentials()]
                write()
            }
            return
        }
        StoreFile.setAside(url, because: "is not a saved queue this version can read")
    }
}
