import Foundation
import Testing
@testable import QuietCastCore

/// One saved queue per kind, and why that is not a nicety.
///
/// **For music this file is the only record that exists.**
/// `MediaKind.resumesPosition` is false for it, so `ProgressCoordinator.record`
/// returns before storing anything, and Navidrome keeps no position of its own
/// and never will. A single-slot store therefore did not merely forget which
/// album you were on when you played a podcast — it destroyed the position and
/// the queue together, with nothing anywhere else to rebuild them from.
/// Reported as "I've just switched from playing an album, to playing a podcast
/// and now I can't switch back to my album and I've lost my progress with the
/// album."
@Suite("Last-played snapshots")
@MainActor
struct PlaybackSnapshotStoreTests {

    private let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-000000000004")!

    /// A directory of its own per test, so nothing leaks between them or onto
    /// the machine's real Application Support.
    private func makeStore() -> (PlaybackSnapshotStore, URL) {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "quietcast-snapshot-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (PlaybackSnapshotStore(directory: directory), directory)
    }

    private func entry(_ remoteID: String, kind: MediaKind) -> MediaEntry {
        MediaEntry(
            id: MediaID(serverID: server, kind: kind, remoteID: remoteID),
            role: kind == .music ? .track : .episode,
            title: "Item \(remoteID)"
        )
    }

    private func album(at index: Int, itemTime: TimeInterval, at date: Date) -> PlaybackSnapshot {
        PlaybackSnapshot(
            entries: (1...12).map { entry("tr-\($0)", kind: .music) },
            index: index,
            itemTime: itemTime,
            updatedAt: date
        )
    }

    private func episode(at date: Date, itemTime: TimeInterval = 994) -> PlaybackSnapshot {
        PlaybackSnapshot(
            entries: [entry("ep-1", kind: .podcast)],
            index: 0,
            itemTime: itemTime,
            updatedAt: date
        )
    }

    // MARK: - Shuffle and repeat (2026-10-04)

    private func shuffledAlbum(_ count: Int = 12, at index: Int = 3, repeating repeatMode: RepeatMode) -> PlaybackQueue {
        var queue = PlaybackQueue(
            entries: (1...count).map { entry("tr-\($0)", kind: .music) },
            startingAt: index,
            repeatMode: repeatMode
        )
        queue.setShuffled(true)
        return queue
    }

    @Test("Shuffle and repeat survive a relaunch, and the album's own order with them")
    func shuffleAndRepeatSurviveRelaunch() throws {
        let (store, directory) = makeStore()
        let queue = shuffledAlbum(repeating: .all)
        store.save(PlaybackSnapshot(queue: queue, itemTime: 42, updatedAt: Date()))

        let saved = try #require(PlaybackSnapshotStore(directory: directory).snapshot(for: .music))
        let restored = saved.restoredQueue(repeating: .off)

        #expect(restored.isShuffled)
        #expect(restored.repeatMode == .all)
        #expect(restored.playOrder.map(\.id) == queue.playOrder.map(\.id), "the same shuffle, not a new one")
        #expect(restored.current?.id == queue.current?.id)
        var unshuffled = restored
        unshuffled.setShuffled(false)
        #expect(unshuffled.playOrder.map(\.title) == (1...12).map { "Item tr-\($0)" })
        #expect(unshuffled.current?.id == queue.current?.id, "the track playing stays put")
    }

    @Test("A queue saved before shuffle and repeat were kept restores as it always did")
    func olderQueueRestoresAsBefore() {
        let old = album(at: 4, itemTime: 30, at: Date())
        let restored = old.restoredQueue(repeating: .one)
        #expect(!restored.isShuffled)
        #expect(restored.repeatMode == .one, "the repeat of whatever was playing, as before")
        #expect(restored.playOrder.map(\.id) == old.entries.map(\.id))
        #expect(restored.current?.id == old.current?.id)
    }

    @Test("A long shuffled queue keeps its window's shuffle, and the window still unshuffles")
    func longShuffledQueue() {
        var queue = shuffledAlbum(700, at: 500, repeating: .off)
        for _ in 0..<350 { queue.advance() }
        let snapshot = PlaybackSnapshot(queue: queue, itemTime: 0, updatedAt: Date())
        #expect(snapshot.entries.count == PlaybackSnapshot.maximumEntries)

        let restored = snapshot.restoredQueue(repeating: .off)
        #expect(restored.isShuffled)
        #expect(restored.current?.id == queue.current?.id)
        #expect(restored.playOrder.map(\.id) == snapshot.entries.map(\.id))
        var unshuffled = restored
        unshuffled.setShuffled(false)
        let numbers = unshuffled.playOrder.compactMap { Int($0.id.remoteID.dropFirst(3)) }
        #expect(numbers == numbers.sorted(), "the kept tracks, in their album order")
    }

    @Test("Moving a saved queue onto a server's new id keeps its shuffle and repeat")
    func refilingKeepsModes() {
        let snapshot = PlaybackSnapshot(queue: shuffledAlbum(repeating: .one), itemTime: 0, updatedAt: Date())
        let refiled = snapshot.refiled(onto: UUID())
        #expect(refiled.repeatMode == .one)
        #expect(refiled.unshuffledPositions == snapshot.unshuffledPositions)
        #expect(refiled.unshuffledPositions != nil)
    }

    // MARK: - The reported fault

    @Test("Playing a podcast does not destroy the album you were part way through")
    func podcastDoesNotEvictMusic() {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let start = Date()
        store.save(album(at: 6, itemTime: 91, at: start))
        store.save(episode(at: start.addingTimeInterval(60)))

        let music = store.snapshot(for: .music)
        #expect(music != nil, "the album has to survive a podcast being played")
        #expect(music?.index == 6, "and at the track it was on")
        #expect(music?.itemTime == 91, "and at the position it was at")
        #expect(store.snapshot(for: .podcast) != nil)
    }

    @Test("Both saved queues are offered back, most recent first")
    func offersEveryKindBack() {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let start = Date()
        store.save(album(at: 6, itemTime: 91, at: start))
        store.save(episode(at: start.addingTimeInterval(60)))

        let resumables = store.resumables
        #expect(resumables.count == 2)
        #expect(resumables.first?.current?.id.kind == .podcast, "newest first")
        #expect(resumables.last?.current?.id.kind == .music)
    }

    /// CarPlay, the Siri intent and launch-time cueing all ask for "the thing I
    /// was last doing" and must keep getting exactly that.
    @Test("The newest queue is still what a bare snapshot request returns")
    func newestWinsForTheBareRequest() {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let start = Date()
        store.save(episode(at: start))
        store.save(album(at: 2, itemTime: 15, at: start.addingTimeInterval(60)))
        #expect(store.snapshot?.current?.id.kind == .music)

        store.save(episode(at: start.addingTimeInterval(120)))
        #expect(store.snapshot?.current?.id.kind == .podcast)
    }

    @Test("Saving the same kind twice replaces rather than accumulates")
    func sameKindReplaces() {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let start = Date()
        store.save(album(at: 1, itemTime: 10, at: start))
        store.save(album(at: 9, itemTime: 200, at: start.addingTimeInterval(30)))

        #expect(store.resumables.count == 1)
        #expect(store.snapshot(for: .music)?.index == 9)
    }

    // MARK: - Persistence

    @Test("Every kind survives a relaunch")
    func survivesRelaunch() {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let start = Date()
        store.save(album(at: 6, itemTime: 91, at: start))
        store.save(episode(at: start.addingTimeInterval(60)))

        let reopened = PlaybackSnapshotStore(directory: directory)
        #expect(reopened.resumables.count == 2)
        #expect(reopened.snapshot(for: .music)?.index == 6)
        #expect(reopened.snapshot(for: .music)?.itemTime == 91)
    }

    /// Anyone upgrading has a `last-played.json` holding one bare snapshot —
    /// very likely the album they were in the middle of. Dropping it on upgrade
    /// would be this bug one last time.
    @Test("A file written before this change is kept, not discarded")
    func migratesTheOldSingleSnapshotFormat() throws {
        let (_, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let old = album(at: 4, itemTime: 55, at: Date())
        try JSONEncoder().encode(old).write(to: directory.appending(path: "last-played.json"))

        let store = PlaybackSnapshotStore(directory: directory)
        #expect(store.snapshot(for: .music)?.index == 4)
        #expect(store.snapshot(for: .music)?.itemTime == 55)
        #expect(store.snapshot?.current?.id.kind == .music)

        // And the rewrite is in the new shape, so a podcast saved next to it no
        // longer evicts it.
        store.save(episode(at: Date()))
        let reopened = PlaybackSnapshotStore(directory: directory)
        #expect(reopened.resumables.count == 2)
    }

    /// "Playing from" at the top of the player was lost on every relaunch:
    /// the queue was saved, the collection it came from was not (P3.3c).
    @Test("Where a queue came from survives a relaunch, and follows a server's new id")
    func originSurvivesRelaunch() throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        var saved = album(at: 2, itemTime: 30, at: Date())
        saved.origin = MediaEntry(
            id: MediaID(serverID: server, kind: .music, remoteID: "al-1"),
            role: .album,
            title: "Harbour Lights"
        )
        store.save(saved)

        let reopened = PlaybackSnapshotStore(directory: directory)
        let restored = try #require(reopened.snapshot(for: .music))
        #expect(restored.origin == saved.origin)

        let moved = UUID()
        #expect(restored.refiled(onto: moved).origin?.id.serverID == moved)
    }

    /// Every saved queue on every phone predates the field. This is user
    /// data, and for music the only copy of where an album got to.
    @Test("A queue saved before origins were kept reads back exactly as before")
    func queueWithoutOriginStillReads() throws {
        let (_, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        var withOrigin = album(at: 5, itemTime: 77, at: Date())
        withOrigin.origin = MediaEntry(
            id: MediaID(serverID: server, kind: .music, remoteID: "al-1"),
            role: .album,
            title: "Harbour Lights"
        )
        var json = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(withOrigin)) as? [String: Any]
        )
        json.removeValue(forKey: "origin")
        let old = try JSONDecoder().decode(
            PlaybackSnapshot.self,
            from: JSONSerialization.data(withJSONObject: json)
        )
        #expect(old.origin == nil)
        #expect(old.index == 5)
        #expect(old.itemTime == 77)
        #expect(old.entries == withOrigin.entries)
    }

    @Test("Clearing removes every kind")
    func clearRemovesEverything() {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let start = Date()
        store.save(album(at: 1, itemTime: 5, at: start))
        store.save(episode(at: start.addingTimeInterval(10)))
        store.clear()

        #expect(store.resumables.isEmpty)
        #expect(store.snapshot == nil)
        #expect(PlaybackSnapshotStore(directory: directory).resumables.isEmpty)
    }

    // MARK: - Dismissing one kind

    /// Reported as "I had a song in the mini player and I dismissed it but it
    /// never got removed from the Continue listening section". Nothing in the
    /// app had ever removed a saved queue — `stop()` clears the *player*, and
    /// the shelf is drawn from this file.
    @Test("Forgetting one kind leaves the others exactly where they were")
    func forgetRemovesOnlyThatKind() {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let start = Date()
        store.save(album(at: 1, itemTime: 5, at: start))
        store.save(episode(at: start.addingTimeInterval(10)))

        store.forget(kind: .music)

        #expect(store.snapshot(for: .music) == nil)
        // The whole reason the slots are per kind: putting an album away must
        // not take the podcast with it, and `clear()` would have.
        #expect(store.snapshot(for: .podcast) != nil)
        #expect(store.resumables.count == 1)
        #expect(PlaybackSnapshotStore(directory: directory).snapshot(for: .music) == nil)
        #expect(PlaybackSnapshotStore(directory: directory).snapshot(for: .podcast) != nil)
    }

    @Test("Forgetting the last kind leaves nothing behind on disk")
    func forgetTheLastKindRemovesTheFile() {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        store.save(album(at: 1, itemTime: 5, at: Date()))
        store.forget(kind: .music)

        #expect(store.resumables.isEmpty)
        #expect(PlaybackSnapshotStore(directory: directory).resumables.isEmpty)
        #expect(!FileManager.default.fileExists(
            atPath: directory.appending(path: "last-played.json").path
        ))
    }

    @Test("Forgetting a kind that was never saved changes nothing")
    func forgetIsHarmlessWhenThereIsNothingToForget() {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        store.save(album(at: 1, itemTime: 5, at: Date()))
        store.forget(kind: .audiobook)

        #expect(store.snapshot(for: .music)?.itemTime == 5)
        #expect(store.resumables.count == 1)
    }

    /// A snapshot with nothing addressable is worse than none — it makes the car
    /// believe there is something to resume and then fail. So it is not stored.
    ///
    /// **It used to `clear()`, and this test used to assert that**: one bad
    /// value wiped every saved queue in the app, an album and a book and a
    /// podcast together. For music that file is the only record that exists of
    /// where a queue got to (§3.34), so the old behaviour was a listening
    /// history deleted by a guard failing — and it would have looked exactly
    /// like the car forgetting everything for no reason. Refusing the bad save
    /// is the whole of what "worse than none" justifies.
    @Test("An unusable snapshot is refused without touching the queues already saved")
    func unusableSnapshotIsRefused() {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        store.save(album(at: 1, itemTime: 5, at: Date()))
        store.save(PlaybackSnapshot(entries: [], index: 0, itemTime: 0, updatedAt: Date()))

        #expect(store.snapshot(for: .music)?.itemTime == 5, "the album must survive a bad save")
        #expect(store.resumables.count == 1)
        // And on disk, not merely in the cache in front of it.
        #expect(PlaybackSnapshotStore(directory: directory).resumables.count == 1)
    }

    /// **The repair for what is already on disk.**
    ///
    /// A real device cued an album at `29426s` into a 270-second track — the
    /// audiobook's position, written into the music slot by a snapshot that
    /// mixed one queue with another item's clock. Fixed at the source, but the
    /// bad number is on that phone already and nothing re-downloads a snapshot.
    /// `TimelineCursor` would clamp it to the end of the song, which restores
    /// the album to its final second and reads as a finished queue.
    @Test("A position longer than the track it is in is refused")
    func rejectsAPositionPastTheEndOfItsItem() {
        let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-000000000009")!
        let track = MediaEntry(
            id: MediaID(serverID: server, kind: .music, remoteID: "tr-1"),
            role: .track,
            title: "It's Quiet Uptown",
            duration: 270
        )

        let poisoned = PlaybackSnapshot(entries: [track], index: 0, itemTime: 29_426, updatedAt: Date())
        #expect(poisoned.resumeOffset == nil, "29426s into a 270s track is not a position")

        let good = PlaybackSnapshot(entries: [track], index: 0, itemTime: 42, updatedAt: Date())
        #expect(good.resumeOffset == 42, "and an ordinary one is untouched")

        // A server that states no duration must not have good positions thrown
        // away on a guess.
        let unknown = MediaEntry(
            id: MediaID(serverID: server, kind: .music, remoteID: "tr-2"),
            role: .track,
            title: "No duration given"
        )
        let unknownDuration = PlaybackSnapshot(entries: [unknown], index: 0, itemTime: 4_000, updatedAt: Date())
        #expect(unknownDuration.resumeOffset == 4_000)
    }

    // MARK: - A cover on disk, after the app moves

    // iOS only: iOS moves an app to a new container on update; Android's files directory does not move.
    #if canImport(Darwin)
    /// A queue started from the Downloads tab saves its entries with the
    /// cover as `.local(file URL)`, and a file URL is absolute: it names the
    /// app's container. Installing a build (every ⌘R, and on a phone an update
    /// or a restore) can put the app in a new container, so the saved path
    /// points at a folder that no longer exists and Home's resumable card drew
    /// a letter tile. Found as "Redshirts" showing an "R" beside a mini player
    /// showing its cover; the file on disk named container `6414DF2F…` while
    /// the app ran in `1D491723…`.
    @Test("A saved cover path follows the app to its new container")
    func localArtworkFollowsTheContainer() throws {
        let home = URL.homeDirectory.standardizedFileURL
        let components = home.pathComponents
        let marker = try #require(components.lastIndex(of: "Application"))
        try #require(marker + 1 < components.count)
        var moved = components
        moved[marker + 1] = UUID().uuidString
        let oldHome = URL(fileURLWithPath: NSString.path(withComponents: moved), isDirectory: true)
        let tail = "Library/Application Support/Downloads/abc/cover.jpg"

        var entry = entry("book-1", kind: .audiobook)
        entry.artwork = .local(oldHome.appending(path: tail))
        let snapshot = PlaybackSnapshot(entries: [entry], index: 0, itemTime: 60, updatedAt: Date())

        let decoded = try JSONDecoder().decode(
            PlaybackSnapshot.self,
            from: JSONEncoder().encode(snapshot)
        )

        guard case let .local(url) = decoded.entries.first?.artwork else {
            Issue.record("the cover stopped being a local file")
            return
        }
        #expect(url.standardizedFileURL.path == home.appending(path: tail).standardizedFileURL.path)
    }
    #endif

    /// `ArtworkRef`'s coding is written by hand now, and every saved queue on
    /// every device was written by the compiler's version. These are the
    /// shapes that version produced, read off a real `last-played.json`.
    @Test("Artwork saved before the hand-written coding still reads back")
    func artworkWireFormatIsUnchanged() throws {
        let id = MediaID(serverID: server, kind: .audiobook, remoteID: "book-1")
        let idJSON = String(decoding: try JSONEncoder().encode(id), as: UTF8.self)
        let cases: [(String, ArtworkRef)] = [
            (#"{"none":{}}"#, .none),
            (#"{"remote":{"_0":\#(idJSON)}}"#, .remote(id)),
            (#"{"url":{"_0":"https:\/\/example.test\/c.jpg"}}"#, .url(URL(string: "https://example.test/c.jpg")!)),
            (#"{"local":{"_0":"file:\/\/\/tmp\/c.jpg"}}"#, .local(URL(fileURLWithPath: "/tmp/c.jpg")))
        ]
        for (json, expected) in cases {
            let decoded = try JSONDecoder().decode(ArtworkRef.self, from: Data(json.utf8))
            #expect(decoded == expected, "\(json)")
            let again = try JSONDecoder().decode(ArtworkRef.self, from: JSONEncoder().encode(decoded))
            #expect(again == expected, "\(json) did not survive a round trip")
        }
    }
}
