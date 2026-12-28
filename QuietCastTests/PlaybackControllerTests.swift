import AVFoundation
import Foundation
import Testing
@testable import QuietCastCore

/// Records what the controller asked of the audio session, without touching a
/// real one — activating `AVAudioSession` in a unit test either fails outright
/// or interferes with whatever else the machine is playing.
private final class SpySession: AudioSessionControlling, @unchecked Sendable {
    private(set) var activations: [Bool] = []
    private(set) var deactivateCount = 0

    func activate(forSpokenWord: Bool) throws {
        activations.append(forSpokenWord)
    }

    func deactivate() throws {
        deactivateCount += 1
    }
}

/// A session whose activation does not finish until the test says so, to
/// stand in the window that moving activation off the main thread opened
/// (forensic audit G9).
private final class GatedSession: AudioSessionControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var starts = 0

    func activate(forSpokenWord: Bool) async throws {
        await withCheckedContinuation { continuation in
            lock.withLock {
                starts += 1
                waiting.append(continuation)
            }
        }
    }

    func deactivate() throws {}

    var startCount: Int { lock.withLock { starts } }
    var hasStarted: Bool { startCount > 0 }

    /// Lets every activation waiting so far finish, oldest first.
    func release() {
        let released = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { waiting = [] }
            return waiting
        }
        released.forEach { $0.resume() }
    }
}

private final class SpyNowPlaying: NowPlayingPresenting, @unchecked Sendable {
    struct Update {
        let title: String
        let itemTime: TimeInterval
        let rate: Double
        var at = ContinuousClock.now
    }

    private(set) var updates: [Update] = []
    private(set) var clearCount = 0

    @MainActor
    func update(item: PlaybackItem, itemTime: TimeInterval, duration: TimeInterval, rate: Double) {
        updates.append(Update(title: item.title, itemTime: itemTime, rate: rate))
    }

    @MainActor
    func clear() {
        clearCount += 1
    }
}

/// Counts calls made from inside a `@Sendable` closure the test also reads.
private actor Counter {
    private(set) var value = 0
    func increment() { value += 1 }
}

/// Catches what `onChaptersResolved` reported, for the background fetch.
private actor ChapterRecorder {
    private(set) var id: MediaID?
    private(set) var chapters: [Chapter]?

    func record(id: MediaID, chapters: [Chapter]) {
        self.id = id
        self.chapters = chapters
    }
}

/// What the resolver was asked for, so a test can name what it must *not*
/// have been asked for.
@MainActor
private final class ResolvedIDs {
    private(set) var ids: [MediaID] = []
    func record(_ id: MediaID) { ids.append(id) }
    func clear() { ids.removeAll() }
}

/// Holds a resolve open so a test can look at the controller mid-flight.
private actor ResolveGate {
    private var entered: CheckedContinuation<Void, Never>?
    private var released: CheckedContinuation<Void, Never>?
    private var hasEntered = false
    private var isOpen = false

    func wait() async {
        hasEntered = true
        entered?.resume()
        entered = nil
        guard !isOpen else { return }
        await withCheckedContinuation { released = $0 }
    }

    func waitUntilEntered() async {
        guard !hasEntered else { return }
        await withCheckedContinuation { entered = $0 }
    }

    func open() {
        isOpen = true
        released?.resume()
        released = nil
    }
}

/// Records the position visible each time the active item changed. A class
/// rather than an actor so the callback — which is `@MainActor`, as is the
/// test — records synchronously and there is nothing to wait for.
@MainActor
private final class PositionLog {
    private(set) var times: [TimeInterval] = []
    func record(_ time: TimeInterval) { times.append(time) }
}

/// How often the controller said shuffle or repeat changed.
@MainActor
private final class ModeReports {
    var count = 0
}

@Suite("Playback controller")
@MainActor
struct PlaybackControllerTests {

    private let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-000000000001")!

    private func source(_ name: String) -> SourceRef {
        .remote(URL(string: "https://example.test/\(name).mp3")!)
    }

    private func track() -> PlaybackItem {
        PlaybackItem(
            id: MediaID(serverID: server, kind: .music, remoteID: "tr-1"),
            title: "Halflight",
            subtitle: "Mono Atlas",
            duration: 204,
            timeline: .single(duration: 204, source: source("track"))
        )
    }

    /// A track backed by a real local file, for any test that waits across an
    /// asynchronous gap. `track()`'s `example.test` URL fails to load after a
    /// moment, and a test that waits long enough watches that failure instead
    /// of what it meant to test (standing warning, §3.37). Moving session
    /// activation off the main thread (G9) put exactly such a wait into the
    /// interruption test.
    private func localTrack() throws -> PlaybackItem {
        let made = try TestAudio.makeFiles(count: 1, seconds: 30)
        return PlaybackItem(
            id: MediaID(serverID: server, kind: .music, remoteID: "tr-local"),
            title: "Halflight",
            subtitle: "Mono Atlas",
            duration: 30,
            timeline: .single(duration: 30, source: .local(made.urls[0]))
        )
    }

    /// A local-file book, for the same reason as `localTrack()`.
    private func localBook() throws -> PlaybackItem {
        let made = try TestAudio.makeFiles(count: 1, seconds: 30)
        return PlaybackItem(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-local"),
            title: "The Long Corridor",
            subtitle: "Wren Aldous",
            duration: 30,
            timeline: .single(duration: 30, source: .local(made.urls[0]))
        )
    }

    /// A three-part book with chapters that straddle the file boundaries.
    private func book() -> PlaybackItem {
        PlaybackItem(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-1"),
            title: "The Long Corridor",
            subtitle: "Wren Aldous",
            duration: 350,
            timeline: Timeline(sequentialDurations: [
                (100, source("p0")), (200, source("p1")), (50, source("p2"))
            ]),
            chapters: [
                Chapter(id: 0, title: "One", start: 0, end: 120),
                Chapter(id: 1, title: "Two", start: 120, end: 280),
                Chapter(id: 2, title: "Three", start: 280, end: 350)
            ]
        )
    }

    /// An end-of-item notification from an item this controller never played
    /// must be ignored.
    ///
    /// The observer used to be registered with `object: nil`, which subscribes
    /// to **every** `AVPlayerItem` in the process reaching its end. Anything
    /// else finishing ran the "the thing you were listening to is over" path:
    /// it reported a durable position at the end of the item, scrobbled it as a
    /// completed play, and advanced the queue. On a device that showed up as a
    /// podcast jumping to an audiobook seconds after starting, as a track
    /// changing while the phone was picked up, and as a playlist download
    /// skipping the song that was playing — the download swaps the streamed file
    /// for the local one, and the item it replaces posts this on its way out.
    @Test("An unrelated player item ending does not advance the queue")
    func foreignEndNotificationIsIgnored() async {
        let (controller, _, _) = makeController()
        await controller.play(track())

        let playing = controller.item?.id
        var completed: [MediaID] = []
        controller.onItemCompleted = { completed.append($0) }

        // Some other item, anywhere in the process, reaching its end.
        let foreign = AVPlayerItem(url: URL(string: "https://example.test/unrelated.mp3")!)
        NotificationCenter.default.post(
            name: AVPlayerItem.didPlayToEndTimeNotification,
            object: foreign
        )
        // The observer hops to the main actor, so let it run.
        await Task.yield()

        #expect(controller.item?.id == playing, "an unrelated item must not change what is playing")
        #expect(completed.isEmpty, "an unrelated item must not be scrobbled as a completed play")
    }

    // MARK: - Favourites

    private func musicEntry(favourite: Bool = false) -> MediaEntry {
        MediaEntry(
            id: MediaID(serverID: server, kind: .music, remoteID: "tr-1"),
            role: .track,
            title: "Halflight",
            isFavourite: favourite
        )
    }

    @Test("Nothing offers a star when the server cannot store one")
    func noFavouriteWithoutSupport() async {
        let (controller, _, _) = makeController()
        controller.resolveItem = { [self] _ in track() }
        controller.canFavourite = { _ in false }
        await controller.play(entries: [musicEntry()], startingAt: 0)

        #expect(controller.currentFavourite == nil)
    }

    @Test("Favouriting from the player writes back to the queue")
    func favouritingUpdatesTheQueue() async {
        let (controller, _, _) = makeController()
        controller.resolveItem = { [self] _ in track() }
        controller.canFavourite = { _ in true }
        var asked: [(MediaID, Bool)] = []
        controller.setFavourite = { id, favourite in asked.append((id, favourite)) }

        await controller.play(entries: [musicEntry()], startingAt: 0)
        #expect(controller.currentFavourite == false)

        let succeeded = await controller.toggleCurrentFavourite()

        #expect(succeeded)
        #expect(controller.currentFavourite == true, "the star has to stay on once the server agreed")
        #expect(asked.count == 1)
        #expect(asked.first?.1 == true)
    }

    /// The star moves before the server answers, so a tap is never a missed tap
    /// — which means a refusal has to put it back.
    @Test("A server that refuses puts the star back")
    func failedFavouriteReverts() async {
        let (controller, _, _) = makeController()
        controller.resolveItem = { [self] _ in track() }
        controller.canFavourite = { _ in true }
        controller.setFavourite = { _, _ in throw ServerError.notSupported(capability: "favourites") }

        await controller.play(entries: [musicEntry(favourite: true)], startingAt: 0)
        let succeeded = await controller.toggleCurrentFavourite()

        #expect(!succeeded)
        #expect(
            controller.currentFavourite == true,
            "a refused toggle must leave the star showing what the server actually holds"
        )
    }

    // MARK: - A file that will not open

    /// A downloaded file that the device refuses must send playback back to the
    /// stream, not stop it.
    ///
    /// Failure used to be *reported* and nothing else: the listener got a dead
    /// play button while the audio that would have played sat one request away
    /// on a server the app was already talking to. This is the case that
    /// produced it — a completed download swapped in under playback, in a
    /// container this device cannot decode.
    @Test("A downloaded part that will not play falls back to streaming")
    func unplayableLocalPartFallsBackToTheStream() async {
        let (controller, _, _) = makeController()
        let streamed = book()
        await controller.play(streamed)

        // The download lands and takes over, as `onSourcesChanged` does.
        let downloaded = streamed.timeline.replacingSource(
            atIndex: 0,
            with: .local(URL(fileURLWithPath: "/tmp/quietcast-test/p0.flac"))
        )
        controller.adoptSources(from: downloaded)
        #expect(controller.item?.timeline.parts[0].source.isLocal == true)

        var reported: [(MediaID, Int)] = []
        controller.onPartUnplayable = { reported.append(($0, $1)) }

        controller.handleFailure(reason: "the file would not open")

        #expect(
            controller.item?.timeline.parts[0].source == streamed.timeline.parts[0].source,
            "playback must go back to the stream the download replaced"
        )
        #expect(controller.status == .playing, "recovery keeps playing rather than reporting a failure")
        #expect(reported.count == 1, "the broken file must be reported so it stops being offered")
        #expect(reported.first?.1 == 0)
    }

    /// "When it's buffering the UI still shows the playback continuing."
    ///
    /// `MPNowPlayingInfoCenter` does not poll — it extrapolates from the last
    /// position it was given, at the last rate it was given. A stall that only
    /// set `status = .loading` left that rate at 1×, so the lock screen and
    /// CarPlay went on animating a scrubber forward across audio that was not
    /// arriving, while the in-app scrubber — which reads the player's own clock
    /// — sat still. That disagreement is the whole report.
    /// Uses a real file rather than `track()`: an unreachable `example.test`
    /// URL fails during the settle and lands in `handleFailure`, so the status
    /// under test is `.failed` before the stall is ever considered. Measured —
    /// the first version of this test failed exactly that way.
    @Test("A stall stops the lock screen's scrubber rather than letting it run on")
    func stallPublishesAZeroRate() async throws {
        let (controller, _, nowPlaying) = makeController()
        await controller.play(albumItem(1))
        #expect(controller.status == .playing)
        #expect(nowPlaying.updates.last?.rate != 0, "it is playing at this point")

        let stalling = try #require(controller.playingPlayerItem)
        let before = nowPlaying.updates.count
        NotificationCenter.default.post(
            name: AVPlayerItem.playbackStalledNotification,
            object: stalling
        )
        await settle()

        // **What was published, not what `status` happens to be afterwards.**
        // A local file's `isPlaybackLikelyToKeepUp` is true, so its KVO fires
        // straight back and `handleBufferRecovered` restores `.playing` within
        // the same settle — correct behaviour, and it means the end state is a
        // race. The fix is that a zero ever reaches the lock screen at all;
        // unfixed, the stall published nothing and the only rate the lock
        // screen ever saw was 1×.
        #expect(
            nowPlaying.updates.dropFirst(before).contains { $0.rate == 0 },
            "the lock screen must be told playback has stopped moving, not left to extrapolate"
        )
    }

    /// "If I've downloaded an album, it should have flawless playback no
    /// questions asked."
    ///
    /// The tap path used to ask the server first and reach disk only when that
    /// *threw*. On a weak connection it does not throw — `waitsForConnectivity`
    /// holds the request for up to two minutes — so a downloaded track sat
    /// silent with its audio already on the device.
    @Test("Tapping a downloaded track plays from disk without asking the server")
    func downloadedTracksNeverWaitOnTheServer() async {
        let (controller, _, _) = makeController()
        var serverAsks = 0
        controller.resolveItem = { entry in
            serverAsks += 1
            return self.albumItem(entry.ordinal ?? 1)
        }
        controller.resolveOffline = { entry in
            let number = entry.ordinal ?? 1
            return PlaybackItem(
                id: entry.id,
                title: "Track \(number)",
                duration: 30,
                timeline: .single(duration: 30, source: .local(Self.albumFiles.urls[number - 1]))
            )
        }

        await controller.play(entries: albumEntries(), startingAt: 0)

        #expect(controller.item?.title == "Track 1")
        #expect(controller.item?.timeline.isFullyLocal == true, "it must be playing the file on disk")
        #expect(serverAsks == 0, "a downloaded track must not wait on a round trip to start")

        controller.stop()
    }

    /// The bug this replaced was the same one `downloadedTracksNeverWaitOnTheServer`
    /// covers, hiding one enum case away.
    ///
    /// Preferring disk had a carve-out: a spoken-word item whose manifest held
    /// no chapters went to the server anyway, "because chapters are worth the
    /// round trip". Every audiobook pinned before chapters were captured is in
    /// that state, so in practice the carve-out *was* the path — and on a weak
    /// signal a round trip is not a round trip, it is `waitsForConnectivity`
    /// holding the request for up to two minutes with the audio already on the
    /// device. Reported as a downloaded book that "kept switching from trying
    /// to connect to my server, and trying to play".
    ///
    /// The server is measured by making it **slow**, not by making it fail. A
    /// resolver that throws would send the unfixed code down its `catch` and
    /// into the same disk fallback, which is exactly the case that was never
    /// broken; only a resolver that takes its time reproduces what a tunnel
    /// does.
    /// A book's own page starts it at a chapter through `play(entries:startAt:)`
    /// now, rather than resolving it itself server first (forensic audit V9).
    /// So that path has to honour the chapter's start from disk, and never ask
    /// the server for the item. This is the half the page relies on; the page's
    /// own wiring is a view and has no seam a test can reach.
    @Test("Starting a downloaded book at a chapter comes from disk, at that chapter")
    func downloadedBookStartsAtAChapterFromDisk() async throws {
        let (controller, _, _) = makeController()
        let bookEntry = MediaEntry(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-ch"),
            role: .book,
            title: "The Long Corridor"
        )
        let itemAsks = Counter()
        controller.resolveItem = { _ in
            await itemAsks.increment()
            throw ServerError.notFound(bookEntry.id)
        }
        controller.resolveOffline = { _ in
            PlaybackItem(
                id: bookEntry.id,
                title: "The Long Corridor",
                duration: 30,
                timeline: .single(duration: 30, source: .local(Self.albumFiles.urls[0])),
                chapters: [Chapter(id: 0, title: "One", start: 0, end: 12), Chapter(id: 1, title: "Two", start: 12, end: 30)]
            )
        }

        await controller.play(entries: [bookEntry], startingAt: 0, startAt: 12)

        #expect(controller.item?.id == bookEntry.id)
        #expect(abs(controller.itemTime - 12) < 0.5)
        #expect(await itemAsks.value == 0)
    }

    @Test("A downloaded book with no chapters starts from disk without waiting for the server")
    func spokenWordWithoutChaptersStartsFromDisk() async throws {
        let (controller, _, _) = makeController()
        let bookEntry = MediaEntry(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-1"),
            role: .book,
            title: "The Long Corridor"
        )
        let serverDelay = Duration.seconds(2)
        let asks = Counter()
        controller.resolveChapters = { _ in
            await asks.increment()
            try? await Task.sleep(for: serverDelay)
            return [Chapter(id: 0, title: "One", start: 0, end: 30)]
        }
        // **Never called, and that is an assertion of its own.** Enrichment
        // used to fetch chapters by resolving the whole item, and on
        // Audiobookshelf resolving an item is `POST /api/items/{id}/play` — a
        // play session, in the listener's own history, for a book playing off
        // their phone's disk. See `PlaybackController.resolveChapters`.
        let itemAsks = Counter()
        controller.resolveItem = { _ in
            await itemAsks.increment()
            throw ServerError.notFound(bookEntry.id)
        }
        // An older manifest: on disk, but with no chapters recorded.
        controller.resolveOffline = { _ in
            PlaybackItem(
                id: bookEntry.id,
                title: "The Long Corridor",
                duration: 30,
                timeline: .single(duration: 30, source: .local(Self.albumFiles.urls[0]))
            )
        }
        let recorded = ChapterRecorder()
        controller.onChaptersResolved = { id, chapters in
            Task { await recorded.record(id: id, chapters: chapters) }
        }

        let began = ContinuousClock.now
        await controller.play(entries: [bookEntry], startingAt: 0)
        let elapsed = ContinuousClock.now - began

        // Half the server's delay, not all of it. With the fix this is
        // milliseconds; unfixed it is the whole two seconds. A threshold
        // sitting exactly on the delay would be decided by scheduling noise.
        #expect(
            elapsed < serverDelay / 2,
            "a book already on the device must not wait on a server to make a sound"
        )
        #expect(controller.item?.timeline.isFullyLocal == true)
        #expect(controller.item?.chapters.isEmpty == true, "there were none to start with")

        // And the chapters still arrive, behind the audio rather than in front
        // of it — which is the half of the old behaviour worth keeping.
        try await Task.sleep(for: serverDelay + .seconds(1))
        #expect(controller.item?.chapters.count == 1, "the fetch behind playback must land")
        #expect(await asks.value == 1, "and it must be one fetch, not one per surface")
        #expect(
            await itemAsks.value == 0,
            "chapters were fetched by opening a play session on the listener's server"
        )
        #expect(await recorded.chapters?.count == 1, "the download is told, so next time there is nothing to fetch")
        #expect(await recorded.id == bookEntry.id)

        controller.stop()
    }

    /// **A music position that belongs to an audiobook.**
    ///
    /// Reported from a device log as `Cued downloaded music, 1 part(s), from
    /// 29426s` — 29426 seconds into a track 270 seconds long, and exactly the
    /// audiobook position (`29416s`, `29448s`) appearing elsewhere in the same
    /// log. `PlaybackSnapshotStore` files by the queue's kind, so the audiobook's
    /// place had been written into the **music** slot.
    ///
    /// Music has no server-side position: that number *is* the only record of
    /// where an album got to, and `TimelineCursor` clamps 29426 into a 270s
    /// track to its end. The album's place, silently destroyed.
    ///
    /// The window is `play(entries:)` assigning the queue synchronously and then
    /// awaiting the resolve — so this holds the resolve open and takes a
    /// snapshot from inside it, which is where the real tick landed.
    @Test("A snapshot taken while the queue is ahead of the player is refused")
    func snapshotNeverMixesOneItemsQueueWithAnothersPosition() async {
        let (controller, _, _) = makeController()

        let bookEntry = MediaEntry(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-1"),
            role: .book,
            title: "The Long Corridor"
        )
        let trackEntry = MediaEntry(
            id: MediaID(serverID: server, kind: .music, remoteID: "tr-1"),
            role: .track,
            title: "It's Quiet Uptown"
        )
        let files = Self.albumFiles.urls

        // Eight hours into a book, as the report was.
        controller.resolveOffline = { entry in
            guard entry.id == bookEntry.id else { return nil }
            return PlaybackItem(
                id: entry.id,
                title: "The Long Corridor",
                duration: 30_000,
                timeline: .single(duration: 30_000, source: .local(files[0])),
                chapters: [Chapter(id: 0, title: "One", start: 0, end: 30_000)]
            )
        }
        await controller.play(entries: [bookEntry], startingAt: 0, startAt: 29_426)
        controller.pause()
        #expect((controller.snapshot?.itemTime ?? 0) > 29_000)
        #expect(controller.snapshot?.current?.id.kind == .audiobook)

        // Now tap a music track. The queue becomes music immediately; the
        // resolve is held open, which is the window the real tick landed in.
        let gate = ResolveGate()
        controller.resolveItem = { entry in
            await gate.wait()
            return PlaybackItem(
                id: entry.id,
                title: "It's Quiet Uptown",
                duration: 270,
                timeline: .single(duration: 270, source: .local(files[1]))
            )
        }
        let playing = Task { await controller.play(entries: [trackEntry], startingAt: 0) }
        await gate.waitUntilEntered()

        // This is the snapshot the periodic tick would have taken.
        if let midResolve = controller.snapshot, midResolve.current?.id.kind == .music {
            #expect(
                midResolve.itemTime < 1_000,
                "a music queue must never be saved carrying the book's 29426s position"
            )
        }

        await gate.open()
        await playing.value

        // And once settled it describes the music track at the music position.
        #expect(controller.snapshot?.current?.id.kind == .music)
        #expect((controller.snapshot?.itemTime ?? .infinity) < 1_000)

        controller.stop()
    }

    /// The other half, which the guard above cannot catch: inside `play(_:)`,
    /// `item` and `queue.current` already agree and only the *number* is stale.
    /// `onActiveItemChanged` is what tells `AppServices` to save, and it used to
    /// fire eight lines before `itemTime` caught up — so the one write
    /// guaranteed to happen on every item start carried the previous item's
    /// position.
    @Test("The save triggered on starting an item sees that item's own position")
    func activeItemChangeFiresWithTheNewPosition() async {
        let (controller, _, _) = makeController()
        let seen = PositionLog()
        controller.onActiveItemChanged = { _ in
            seen.record(controller.itemTime)
        }

        let book = PlaybackItem(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-1"),
            title: "The Long Corridor",
            duration: 30_000,
            timeline: .single(duration: 30_000, source: .local(Self.albumFiles.urls[0]))
        )
        await controller.play(book, startAt: 29_426)

        let song = PlaybackItem(
            id: MediaID(serverID: server, kind: .music, remoteID: "tr-1"),
            title: "It's Quiet Uptown",
            duration: 270,
            timeline: .single(duration: 270, source: .local(Self.albumFiles.urls[1]))
        )
        await controller.play(song, startAt: 12)

        #expect(
            seen.times.last == 12,
            "the callback that saves the queue must see the position of the item it names"
        )

        controller.stop()
    }

    /// A book started from its own page, over an album that was already
    /// playing.
    ///
    /// `play(_:as:)` used to leave `queue` alone, on the reading that an
    /// already-resolved item "bypasses the queue". Nothing else in the
    /// controller believes that: `handlePartEnded` asks `queue.peekNext` what
    /// follows, `snapshot` refuses to answer while `item.id` and
    /// `queue.current?.id` disagree, and `prepareNext` resolves `peekNext`
    /// through whichever server the *entry's* kind names. So the book was never
    /// saved to Continue listening, the end of it rolled into a pop track, and
    /// a device log showed the album's next track being resolved as
    /// `POST /api/items/<navidrome-track-id>/play → 404` — a music id sent to
    /// Audiobookshelf, because `CollectionDetailView.attachResolver` had also
    /// pinned the resolver to the book's kind.
    ///
    /// Three assertions rather than one, because the three symptoms are
    /// independent and the first fix attempt could satisfy any one of them
    /// alone.
    @Test("A standalone item owns the queue it was started over")
    func standaloneItemReplacesTheQueueItStartedOver() async {
        let (controller, _, _) = makeController()
        let resolved = ResolvedIDs()
        controller.resolveItem = { [self] entry in
            resolved.record(entry.id)
            return albumItem(Int(entry.id.remoteID.dropFirst(3)) ?? 1)
        }

        await controller.play(entries: albumEntries(), startingAt: 0)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(controller.queue.peekNext != nil, "the album is the queue to begin with")
        resolved.clear()

        let book = PlaybackItem(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-1"),
            title: "The Long Corridor",
            subtitle: "Wren Aldous",
            duration: 30,
            timeline: .single(duration: 30, source: .local(albumURL(4)))
        )
        await controller.play(book)
        try? await Task.sleep(for: .milliseconds(50))

        #expect(
            controller.queue.peekNext == nil,
            "nothing follows a book started on its own — the album must not"
        )
        #expect(
            controller.snapshot?.current?.id == book.id,
            "the queue has to describe the book, or no snapshot is saved for it at all"
        )
        #expect(
            resolved.ids.contains(where: { $0.kind == .music }) == false,
            "preparation must not reach for the abandoned album's next track"
        )

        controller.stop()
    }

    /// The other half of the same call: an item that *is* the queue's current
    /// entry keeps the queue behind it. `playCurrentQueueEntry` reaches the
    /// loading half directly, but a caller handing back what it is already
    /// playing must not lose the rest of the album either.
    @Test("Replaying the queue's own current item keeps the rest of the queue")
    func replayingTheCurrentEntryKeepsTheQueue() async {
        let (controller, _, _) = makeController()
        controller.resolveItem = { [self] entry in
            albumItem(Int(entry.id.remoteID.dropFirst(3)) ?? 1)
        }

        await controller.play(entries: albumEntries(), startingAt: 0)
        try? await Task.sleep(for: .milliseconds(50))

        await controller.play(albumItem(1))

        #expect(controller.queue.playOrder.count == 4)
        #expect(controller.queue.peekNext?.id.remoteID == "tr-2")

        controller.stop()
    }

    /// Recovery is once. A stream that will not play either is a genuine
    /// failure and has to be said.
    @Test("A part with nothing to fall back to reports the failure")
    func unrecoverableFailureIsReported() async {
        let (controller, _, _) = makeController()
        await controller.play(track())

        controller.handleFailure(reason: "the file would not open")

        // A stream that never opened is the server not being reached, and is
        // said as that rather than blamed on the file (§3.91). Asserted by
        // what it names, not by the sentence, which is localised (§3.61).
        #expect(controller.status.isFailed)
        #expect(controller.status.failureReason == CoreStrings.text("Couldn't reach your server to play this."))
    }

    @Test("Falling back does not fall back a second time onto the broken file")
    func fallbackHappensOnlyOnce() async {
        let (controller, _, _) = makeController()
        let streamed = track()
        await controller.play(streamed)

        controller.adoptSources(
            from: streamed.timeline.replacingSource(
                atIndex: 0,
                with: .local(URL(fileURLWithPath: "/tmp/quietcast-test/t.flac"))
            )
        )
        controller.handleFailure(reason: "the file would not open")
        #expect(controller.status == .playing)

        // The stream will not play either.
        controller.handleFailure(reason: "the stream would not open")
        #expect(controller.status == .failed("This file couldn't be played."))
    }

    // MARK: - The speed chosen for a book (1.4)

    @Test("A book starts at the speed last chosen for it; another starts at the default; the choice is the listener's")
    func bookKeepsItsSpeed() async {
        let (controller, _, _) = makeController()
        let defaults = TestDefaults.named("quietcast.tests.speed.\(UUID().uuidString)")
        controller.speedMemory = SpeedMemory(defaults: defaults)
        let listening = ListeningSettings(defaults: defaults)
        listening.defaultSpeed = PlaybackSpeed(1.2)
        controller.listening = listening

        await controller.play(book())
        #expect(controller.speed == PlaybackSpeed(1.2), "nothing chosen yet: the default")
        controller.setSpeed(PlaybackSpeed(1.6))

        await controller.play(track())
        #expect(controller.speed == PlaybackSpeed(1.2), "music is not given a book's speed")
        controller.setSpeed(PlaybackSpeed(2))

        await controller.play(book())
        #expect(controller.speed == PlaybackSpeed(1.6), "the book comes back as it was left, not as the album was")

        // After a relaunch too.
        let (relaunched, _, _) = makeController()
        relaunched.speedMemory = SpeedMemory(defaults: defaults)
        relaunched.listening = listening
        await relaunched.play(book())
        #expect(relaunched.speed == PlaybackSpeed(1.6))
    }

    // MARK: - A server that moves between its addresses (1.4)

    /// The listener walks out of the house mid-chapter: the stream names the
    /// home address, which will not answer again until they are back.
    @Test("A stream carries on from the server's other address, at the same place, still playing")
    func streamFollowsAMovedServer() async {
        let (controller, _, _) = makeController()
        await controller.play(book())
        controller.seek(to: 150)   // part 1, fifty seconds in
        let before = controller.itemTime

        controller.serverMoved { url in
            url.host() == "example.test" ? URL(string: "http://192.168.1.10:4533" + url.path())! : nil
        }

        #expect(controller.item?.timeline.parts.map(\.source.url.absoluteString) == [
            "http://192.168.1.10:4533/p0.mp3", "http://192.168.1.10:4533/p1.mp3", "http://192.168.1.10:4533/p2.mp3"
        ])
        #expect(controller.status == .playing)
        #expect(controller.itemTime == before, "the listener's place is not the stream's to lose")
        #expect(controller.item?.chapters.count == 3, "everything else about the item is as it was")
    }

    @Test("Home again with the old address still answering: what is playing is not touched, what follows it is moved")
    func aPlayingStreamIsNotDisturbed() async {
        let (controller, _, _) = makeController()
        await controller.play(book())
        controller.seek(to: 150)   // part 1
        let playing = controller.item?.timeline.parts[1].source
        let move: (URL) -> URL? = { url in
            url.host() == "example.test" ? URL(string: "http://192.168.1.10:4533" + url.path())! : nil
        }

        controller.serverMoved(oldStillAnswers: true, move)

        let parts = controller.item?.timeline.parts ?? []
        #expect(parts.count == 3)
        guard parts.count == 3 else { return }
        #expect(parts[1].source == playing, "the part being heard is left to finish where it is")
        #expect(parts[0].source.url.host() == "192.168.1.10")
        #expect(parts[2].source.url.host() == "192.168.1.10", "the next part is asked for at home")
        #expect(controller.status == .playing)

        // Paused, nobody hears a reload: everything moves.
        controller.pause()
        controller.serverMoved(oldStillAnswers: true, move)
        #expect(controller.item?.timeline.parts.allSatisfy { $0.source.url.host() == "192.168.1.10" } == true)
        #expect(controller.status == .paused)
    }

    @Test("The app passes on that the old address still answers: a server moving home under a playing book leaves the part being heard")
    func theAppPassesOnThatTheOldAddressAnswers() async throws {
        let (controller, _, _) = makeController()
        let directory = URL.temporaryDirectory.appending(path: "quietcast-moved-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let services = AppServices(
            servers: ServerStore(credentials: InMemoryCredentialStore(), defaults: TestDefaults.named(UUID().uuidString)),
            player: controller,
            progress: ProgressCoordinator(store: ProgressStore(directory: directory)),
            downloads: DownloadManager(
                store: DownloadStore(rootDirectory: directory),
                sessionIdentifier: "uk.co.quietlyuseful.quietcast.tests.\(UUID().uuidString)"
            ),
            listening: ListeningSettings(defaults: TestDefaults.named(UUID().uuidString)),
            lastPlayed: PlaybackSnapshotStore(directory: directory),
            pro: .ownedForTesting()
        )
        let home = try #require(URL(string: "http://192.168.1.10:4533"))
        let descriptor = ServerDescriptor(
            kind: .navidrome, displayName: "Test", baseURL: try #require(URL(string: "https://example.test")),
            username: "jacob", homeURL: home
        )
        await controller.play(book())
        controller.seek(to: 150)   // part 1
        let playing = controller.item?.timeline.parts[1].source

        let moved = try #require(services.servers.onServerMoved, "the app listens for a server that moves")
        moved(descriptor, ServerRoute(descriptor), ServerRoute(descriptor, active: home), true)

        let parts = controller.item?.timeline.parts ?? []
        #expect(parts.count == 3)
        guard parts.count == 3 else { return }
        #expect(parts[1].source == playing, "a stream that is fine was reloaded because the phone came home")
        #expect(parts[2].source.url.host() == "192.168.1.10", "what follows is asked for at home")
    }

    @Test("A paused stream moves too and stays paused; a file on disk and another server's stream are left alone")
    func whatAMoveTouches() async {
        let (controller, _, _) = makeController()
        let streamed = book()
        await controller.play(streamed)
        controller.pause()

        // Part 0 is downloaded, and falls back to the stream it replaced.
        let file = URL(fileURLWithPath: "/tmp/quietcast-test/p0.m4b")
        controller.adoptSources(from: streamed.timeline.replacingSource(atIndex: 0, with: .local(file)))

        controller.serverMoved { url in
            url.host() == "example.test" ? URL(string: "https://away.example.test" + url.path())! : nil
        }
        let parts = controller.item?.timeline.parts ?? []
        #expect(parts.first?.source == .local(file), "what is on disk is not at an address")
        #expect(parts.first?.fallback == .remote(URL(string: "https://away.example.test/p0.mp3")!),
                "the stream a download falls back to has moved with the server")
        #expect(parts.last?.source.url.host() == "away.example.test")
        #expect(controller.status == .paused, "nobody asked for sound")

        // A move that is some other server's changes nothing.
        let settled = controller.item?.timeline
        controller.serverMoved { _ in nil }
        #expect(controller.item?.timeline == settled)
    }

    // MARK: - The chapter on the lock screen and in the car

    /// A real 30-second file, chaptered so that a boundary falls one second
    /// after the start: what the car's scrubber is handed has to follow it.
    private func chapteredLocalBook() throws -> PlaybackItem {
        var book = try localBook()
        book.chapters = [
            Chapter(id: 0, title: "One", start: 0, end: 1),
            Chapter(id: 1, title: "Two", start: 1, end: 30)
        ]
        return book
    }

    /// The car scrubbed a chapter it was shown, so its position is within that
    /// chapter: 2026-10-04 the car showed the whole book, while the phone
    /// showed the chapter.
    @Test("A scrub from the car is a position within the chapter it was shown")
    func carScrubIsWithinTheChapter() async throws {
        let (controller, _, _) = makeController()
        await controller.play(book(), beginPaused: true)
        controller.seek(to: 150)
        #expect(controller.currentChapter?.title == "Two")

        controller.seek(toNowPlayingPosition: 10)

        #expect(abs(controller.itemTime - 130) < 0.5)
    }

    /// The system extrapolates the car's scrubber from the last publish, so
    /// a chapter ending has to be published or the car runs past its end.
    /// The test lets a real player cross the boundary, rather than seeking
    /// over it, because a seek publishes anyway.
    @Test("A chapter ending in playback is handed to the lock screen and the car")
    func chapterEndIsPublished() async throws {
        let (controller, _, nowPlaying) = makeController()
        await controller.play(try chapteredLocalBook())
        #expect(await waitFor { controller.isPlaying })
        #expect(controller.currentChapter?.title == "One")

        let crossed = await waitFor(within: .seconds(4)) {
            nowPlaying.updates.contains { $0.itemTime >= 1 }
        }

        #expect(crossed, "nothing was published once chapter One ended")
    }

    /// What the car extrapolates from the last publish, against what the
    /// player is really playing, once a real player has rolled into the next
    /// track by itself. 2026-10-04: the car's scrubber ran on from the
    /// previous song, and settled seconds ahead of the phone.
    @Test("Rolling into the next track tells the car where that track really is")
    func boundaryIsPublishedWhereThePlayerIs() async throws {
        let made = try TestAudio.makeFiles(count: 2, seconds: 2)
        let (controller, _, nowPlaying) = makeController()
        controller.resolveItem = { entry in
            let number = entry.ordinal ?? 1
            return PlaybackItem(
                id: MediaID(serverID: self.server, kind: .music, remoteID: "tr-\(number)"),
                title: "Track \(number)",
                duration: 2,
                timeline: .single(duration: 2, source: .local(made.urls[number - 1]))
            )
        }
        await controller.play(entries: Array(albumEntries().prefix(2)), startingAt: 0)

        #expect(await waitFor(within: .seconds(5)) { controller.item?.title == "Track 2" })
        try await Task.sleep(for: .milliseconds(800))

        let last = try #require(nowPlaying.updates.last)
        let since = (ContinuousClock.now - last.at).components
        let shown = last.itemTime + last.rate * (Double(since.seconds) + Double(since.attoseconds) / 1e18)
        let playing = controller.player.currentTime().seconds
        #expect(last.title == "Track 2")
        #expect(abs(shown - playing) < 0.3, "the car shows \(shown)s, the player is at \(playing)s")
    }

    /// A skip waits for the audio session before the new song's file goes in,
    /// and the song it is leaving goes on playing meanwhile: its ticks must
    /// not be taken as positions in the new one.
    @Test("A skip starts the next song at its start, not where the last one was")
    func skipStartsAtTheStart() async throws {
        let session = GatedSession()
        let nowPlaying = SpyNowPlaying()
        let controller = PlaybackController(session: session, nowPlaying: nowPlaying)
        controller.resolveItem = { [self] entry in albumItem(entry.ordinal ?? 1) }

        let started = Task { await controller.play(entries: albumEntries(), startingAt: 0) }
        #expect(await waitFor { session.hasStarted })
        session.release()
        await started.value
        #expect(await waitFor(within: .seconds(4)) { controller.itemTime >= 1.5 })

        let skipped = Task { await controller.next() }
        #expect(await waitFor { session.startCount == 2 })
        // The outgoing song ticks on while the session is settled.
        try await Task.sleep(for: .milliseconds(700))
        session.release()
        await skipped.value

        #expect(controller.item?.title == "Track 2")
        #expect(controller.itemTime < 1, "Track 2 began at \(controller.itemTime)s")
        let published = try #require(nowPlaying.updates.last { $0.title == "Track 2" })
        #expect(published.itemTime < 1, "the car was told Track 2 is at \(published.itemTime)s")
    }

    @Test("Through CarPlay the phone has no volume to set")
    func carOwnsTheVolume() {
        #expect(PlaybackController.phoneSetsVolume(outputs: [.builtInSpeaker]))
        #expect(PlaybackController.phoneSetsVolume(outputs: [.bluetoothA2DP]))
        #expect(!PlaybackController.phoneSetsVolume(outputs: [.carAudio]))
    }

    /// The Output sheet says what the audio is coming out of when that is
    /// not the phone itself (1.4). Read on a route change and kept, never
    /// asked of the audio session from a view.
    @Test("An output is named unless it is the phone's own speaker")
    func namesTheOutput() {
        #expect(PlaybackController.outputName(of: [(type: .builtInSpeaker, name: "Speaker")]) == nil)
        #expect(PlaybackController.outputName(of: [(type: .builtInReceiver, name: "Receiver")]) == nil)
        #expect(PlaybackController.outputName(of: []) == nil)
        #expect(PlaybackController.outputName(of: [(type: .bluetoothA2DP, name: "Kitchen")]) == "Kitchen")
        #expect(PlaybackController.outputName(of: [(type: .airPlay, name: "Living Room")]) == "Living Room")
        #expect(PlaybackController.outputName(of: [(type: .carAudio, name: "CarPlay")]) == "CarPlay")
        #expect(PlaybackController.outputName(of: [(type: .headphones, name: "")]) == nil, "a name with nothing in it is not one")
        #expect(PlaybackController.outputName(of: [(type: .builtInSpeaker, name: "Speaker"), (type: .airPlay, name: "Den")]) == "Den")
    }

    private func makeController() -> (PlaybackController, SpySession, SpyNowPlaying) {
        let session = SpySession()
        let nowPlaying = SpyNowPlaying()
        return (PlaybackController(session: session, nowPlaying: nowPlaying), session, nowPlaying)
    }

    // MARK: - Loading

    @Test("Playing a track reports its duration and starts")
    func playsTrack() async {
        let (controller, _, _) = makeController()
        await controller.play(track())

        #expect(controller.status == .playing)
        #expect(controller.duration == 204)
        #expect(controller.item?.title == "Halflight")
    }

    @Test("An item with no audio fails instead of pretending to play")
    func rejectsEmptyTimeline() async {
        let (controller, _, _) = makeController()
        let empty = PlaybackItem(
            id: MediaID(serverID: server, kind: .music, remoteID: "x"),
            title: "Nothing",
            timeline: Timeline(parts: [])
        )
        await controller.play(empty)

        #expect(controller.status == .failed("That item has no playable audio."))
        #expect(controller.item == nil)
    }

    @Test("Spoken audio and music request different session modes")
    func sessionModeFollowsKind() async {
        // `.spokenAudio` changes ducking and interruption behaviour, and is what
        // CarPlay expects for books and podcasts.
        let (controller, session, _) = makeController()

        await controller.play(track())
        #expect(session.activations == [false])

        await controller.play(book())
        #expect(session.activations == [false, true])
    }

    @Test("Starting part way through resolves to the right part")
    func startsAtOffset() async {
        let (controller, _, _) = makeController()
        await controller.play(book(), startAt: 150)

        #expect(controller.itemTime == 150)
        #expect(controller.duration == 350)
    }

    @Test("An already-resolved item resumes where it was left")
    func resolvedItemResumes() async {
        // The Downloads tab and CarPlay's offline rows both hand over an item
        // they resolved themselves, and both relied on the default for where to
        // start — which was zero. So the one screen whose entire purpose is
        // playing long downloaded audio restarted every book from the beginning.
        let (controller, _, _) = makeController()
        controller.resolveStartPosition = { _ in 240 }

        await controller.play(book())

        #expect(controller.itemTime == 240)
    }

    // MARK: - Cueing

    /// Opening the app puts the last album back in the mini player. Loading it
    /// must not be audible, and must not touch the audio session.
    @Test("Cueing loads the item without playing it")
    func cueLoadsWithoutPlaying() async {
        let (controller, _, _) = makeController()
        await controller.play(track(), startAt: 90, beginPaused: true)

        #expect(controller.status == .paused)
        #expect(controller.item?.title == "Halflight")
        #expect(controller.itemTime == 90)
    }

    /// The reason `beginPaused` exists at all, rather than "play then pause".
    ///
    /// `activate` calls `setActive(true)` on a `.playback` session, which
    /// **interrupts whatever else the phone is playing**. Someone who opens
    /// QuietCast to look something up while listening to another app must not
    /// have that app silenced by a cue they never asked for.
    @Test("Cueing does not take the audio session from another app")
    func cueDoesNotActivateTheSession() async {
        let (controller, session, _) = makeController()
        await controller.play(track(), beginPaused: true)

        #expect(session.activations.isEmpty)
    }

    /// And the other half: the session has to arrive before the sound does, or a
    /// cued album resumes into a session never configured for `.playback` —
    /// silence in the background and the wrong ducking in the foreground.
    @Test("Resuming a cued item activates the session first")
    func resumingACueActivatesTheSession() async throws {
        let (controller, session, _) = makeController()
        await controller.play(try localBook(), beginPaused: true)
        #expect(session.activations.isEmpty)

        controller.resume()

        // `.playing` at once, because that is what was asked for; the session
        // is taken off the main thread and the rate follows it (G9).
        #expect(controller.status == .playing)
        #expect(await waitFor { session.activations == [true] })
        #expect(controller.player.rate > 0)
    }

    @Test("A pause during activation leaves the item paused, not playing")
    func pauseDuringActivationWins() async throws {
        let session = GatedSession()
        let controller = PlaybackController(session: session, nowPlaying: SpyNowPlaying())
        let item = try localTrack()
        let playing = Task { await controller.play(item) }

        #expect(await waitFor { session.hasStarted })
        controller.pause()
        session.release()
        await playing.value

        #expect(controller.status == .paused)
        #expect(controller.player.rate == 0)
        #expect(controller.item?.title == "Halflight")
    }

    @Test("Another item started during activation is the one that plays")
    func newerItemDuringActivationWins() async throws {
        let session = GatedSession()
        let controller = PlaybackController(session: session, nowPlaying: SpyNowPlaying())
        let firstItem = try localTrack()
        let secondItem = try localBook()
        let first = Task { await controller.play(firstItem) }
        #expect(await waitFor { session.hasStarted })

        let second = Task { await controller.play(secondItem) }
        #expect(await waitFor { session.startCount == 2 })
        // Both activations were held; the older finishes into a newer load.
        session.release()
        await first.value
        await second.value

        #expect(controller.item?.title == secondItem.title)
        #expect(controller.status == .playing)
    }

    /// "Playing from" at the top of the player (Phase 3). It must describe the
    /// queue actually playing: set by a collection page, gone the moment
    /// anything else starts, and gone on stop.
    @Test("The collection a queue came from is kept only while that queue plays")
    func originFollowsTheQueue() async throws {
        let (controller, _, _) = makeController()
        let album = MediaEntry(id: MediaID(serverID: server, kind: .music, remoteID: "al-1"), role: .album, title: "Halflight")
        let song = MediaEntry(id: MediaID(serverID: server, kind: .music, remoteID: "tr-1"), role: .track, title: "Halflight")
        let item = try localTrack()
        controller.resolveItem = { _ in item }

        await controller.play(entries: [song], startingAt: 0, from: album)
        #expect(controller.origin?.id == album.id)

        await controller.play(entries: [song], startingAt: 0)
        #expect(controller.origin == nil, "a queue started elsewhere has no album behind it")

        await controller.play(entries: [song], startingAt: 0, from: album)
        controller.stop()
        #expect(controller.origin == nil)
    }

    /// And it is saved with the queue and comes back with it: it used to be
    /// lost on every relaunch, the queue resumed under "Now Playing" (P3.3c).
    @Test("The collection a queue came from is saved with it and comes back with it")
    func originIsSavedAndRestored() async throws {
        let (controller, _, _) = makeController()
        let item = try localTrack()
        let album = MediaEntry(id: MediaID(serverID: server, kind: .music, remoteID: "al-1"), role: .album, title: "Halflight")
        let song = MediaEntry(id: item.id, role: .track, title: item.title)
        controller.resolveItem = { _ in item }

        await controller.play(entries: [song], startingAt: 0, from: album)
        let saved = try #require(controller.snapshot)
        #expect(saved.origin?.id == album.id)

        let (relaunched, _, _) = makeController()
        relaunched.resolveItem = { _ in item }
        #expect(relaunched.origin == nil)
        await relaunched.play(saved, beginPaused: true)
        #expect(relaunched.origin?.id == album.id)
        #expect(relaunched.item?.id == item.id)
    }

    /// Polls a condition for up to two seconds.
    private func waitFor(within limit: Duration = .seconds(2), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Playing normally still activates exactly once — resuming afterwards must
    /// not stack a second activation on top of the one `play` already made.
    @Test("Playing normally activates once, and resuming again does not repeat it")
    func normalPlaybackActivatesOnce() async {
        let (controller, session, _) = makeController()
        await controller.play(track())
        controller.pause()
        controller.resume()

        #expect(session.activations == [false])
    }

    /// Restoring a saved album: the queue *and* the position within its track.
    /// Every restore path used to pass the index and drop the offset.
    @Test("A restored queue starts its first item at the given offset")
    func restoredQueueKeepsItsOffset() async {
        let (controller, _, _) = makeController()
        controller.resolveItem = { [self] _ in track() }

        let entries = (1...4).map {
            MediaEntry(
                id: MediaID(serverID: server, kind: .music, remoteID: "tr-\($0)"),
                role: .track,
                title: "Track \($0)"
            )
        }
        await controller.play(entries: entries, startingAt: 2, startAt: 118, beginPaused: true)

        #expect(controller.status == .paused)
        #expect(controller.itemTime == 118)
    }

    @Test("A caller that names a position still gets it")
    func explicitStartWins() async {
        // Resuming must not override a deliberate choice — a chapter tapped from
        // the list, or a queue advancing to its next entry at zero.
        let (controller, _, _) = makeController()
        controller.resolveStartPosition = { _ in 240 }

        await controller.play(book(), startAt: 0)

        #expect(controller.itemTime == 0)
    }

    @Test("Duration comes from the timeline when the server disagrees")
    func timelineWinsOnDuration() async {
        // Servers report book durations that disagree with the sum of their
        // files often enough to matter; the scrubber must match what will play.
        let (controller, _, _) = makeController()
        let item = PlaybackItem(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-2"),
            title: "Mismatched",
            duration: 9_999,
            timeline: Timeline(sequentialDurations: [(100, source("p0")), (50, source("p1"))])
        )
        await controller.play(item)

        #expect(controller.duration == 150)
    }

    // MARK: - Transport

    @Test("Pause and resume move between states")
    func pauseResume() async {
        let (controller, _, _) = makeController()
        await controller.play(track())

        controller.pause()
        #expect(controller.status == .paused)
        #expect(!controller.isPlaying)

        controller.resume()
        #expect(controller.status == .playing)

        controller.togglePlayPause()
        #expect(controller.status == .paused)
    }

    @Test("Seeking moves item time")
    func seek() async {
        let (controller, _, _) = makeController()
        await controller.play(book())

        controller.seek(to: 220)
        #expect(controller.itemTime == 220)
    }

    @Test("Seeking past either end clamps")
    func seekClamps() async {
        let (controller, _, _) = makeController()
        await controller.play(book())

        controller.seek(to: -50)
        #expect(controller.itemTime == 0)

        controller.seek(to: 10_000)
        #expect(controller.itemTime == 350)
    }

    @Test("Skipping back across a file boundary lands in the previous part")
    func skipCrossesParts() async {
        // The behaviour multi-file audiobooks live or die on.
        let (controller, _, _) = makeController()
        await controller.play(book(), startAt: 110)

        controller.skip(by: -30)
        #expect(controller.itemTime == 80)
    }

    @Test("Stopping clears the item and releases the session")
    func stop() async {
        let (controller, session, nowPlaying) = makeController()
        await controller.play(track())

        controller.stop()

        #expect(controller.status == .idle)
        #expect(controller.item == nil)
        #expect(controller.itemTime == 0)
        #expect(session.deactivateCount == 1)
        #expect(nowPlaying.clearCount == 1)
    }

    // MARK: - Interruptions and route changes

    // `AVAudioSession` does not exist on macOS, and this test target is built
    // there too — `Package.swift` declares both platforms so `swift test` has
    // a fast path that needs no simulator. `PlaybackController` itself guards
    // every reference to it the same way; these tests exercise exactly that
    // code, so they need the same guard.
    #if os(iOS)

    /// The bug this pins: an interruption silences the player at the system
    /// level whether or not this app hears about it, but nothing here ever
    /// did — `status` stayed `.playing` through the whole interruption, so a
    /// call ending with the system's own "you may resume" flag had no handler
    /// to act on it at all. The symptom was audio that simply never came back.
    @Test("Playback pauses when interrupted and resumes when the system allows it")
    func interruptionPausesAndResumes() async throws {
        let (controller, session, _) = makeController()
        await controller.play(try localTrack())
        let activationsBeforeInterruption = session.activations.count

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        await Task.yield()
        #expect(controller.status == .paused)

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
            ]
        )
        // The reactivation runs off the main thread now (G9), so the resume
        // follows it rather than landing on the next turn of the run loop.
        #expect(await waitFor { controller.status == .playing })
        // The session is reactivated before resuming, not merely re-rated —
        // asking `AVQueuePlayer` to play again is not documented to reclaim
        // audio focus on its own.
        #expect(session.activations.count > activationsBeforeInterruption)
    }

    @Test("An interruption ending with no permission to resume leaves playback paused")
    func interruptionWithoutResumePermissionStaysPaused() async {
        let (controller, _, _) = makeController()
        await controller.play(track())

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        await Task.yield()

        // No `AVAudioSessionInterruptionOptionKey` at all — the system is not
        // offering to resume, e.g. because something else has since started.
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue]
        )
        await Task.yield()

        #expect(controller.status == .paused)
    }

    @Test("An interruption while already paused does not start playback back up")
    func interruptionWhilePausedStaysPaused() async {
        // Otherwise a call arriving after the listener paused themselves would
        // resume something they had deliberately stopped, the moment it ends.
        let (controller, _, _) = makeController()
        await controller.play(track())
        controller.pause()

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        await Task.yield()
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
            ]
        )
        await Task.yield()

        #expect(controller.status == .paused)
    }

    /// The bug this pins is one step removed from the interruption case, and
    /// harder to notice: the current output disappearing — a car's Bluetooth
    /// going out of range — silences the route without ever posting an
    /// interruption at all. Nothing told `status` that had happened, so it
    /// kept reporting `.playing` into a route that no longer existed — and
    /// that stale `true` is exactly what `AutoResume` reads as "already
    /// playing" the next time the car reappears, so the feature that exists to
    /// handle this declines to do anything.
    @Test("Losing the current audio route pauses, so AutoResume is not told playback is still going")
    func routeLossPauses() async {
        let (controller, _, _) = makeController()
        await controller.play(book())

        NotificationCenter.default.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            ]
        )
        await Task.yield()

        #expect(controller.status == .paused)
        #expect(!controller.isPlaying)
    }

    @Test("A route change for any other reason is left alone")
    func routeChangeForOtherReasonsIsIgnored() async {
        // `.categoryChange` fires constantly as this app configures its own
        // session; reacting to it would pause playback every time an item
        // started.
        let (controller, _, _) = makeController()
        await controller.play(track())

        NotificationCenter.default.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.categoryChange.rawValue
            ]
        )
        await Task.yield()

        #expect(controller.status == .playing)
    }

    #endif

    // MARK: - Speed

    @Test("Speed is remembered and defaults per item")
    func speed() async {
        let (controller, _, _) = makeController()
        await controller.play(track())
        #expect(controller.speed == .x1)

        controller.setSpeed(.x15)
        #expect(controller.speed == .x15)

        // A new item resets to its own default rather than inheriting.
        await controller.play(track())
        #expect(controller.speed == .x1)
    }

    @Test("An item's own default speed is honoured")
    func itemDefaultSpeed() async {
        let (controller, _, _) = makeController()
        let item = PlaybackItem(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-3"),
            title: "Fast",
            timeline: .single(duration: 100, source: source("p0")),
            defaultSpeed: .x125
        )
        await controller.play(item)

        #expect(controller.speed == .x125)
    }

    // MARK: - Chapters

    @Test("Chapter skips move to chapter boundaries")
    func chapterSkips() async {
        let (controller, _, _) = makeController()
        await controller.play(book(), startAt: 130)

        #expect(controller.currentChapter?.title == "Two")

        controller.skipToNextChapter()
        #expect(controller.itemTime == 280)
        #expect(controller.currentChapter?.title == "Three")
    }

    @Test("Previous chapter restarts the current one before stepping back")
    func previousChapterRestarts() async {
        // Every audiobook player behaves this way; without it the button looks
        // broken when pressed mid-chapter.
        let (controller, _, _) = makeController()
        await controller.play(book(), startAt: 200)

        controller.skipToPreviousChapter()
        #expect(controller.itemTime == 120)

        // Now near the chapter start, so it steps to the one before.
        controller.skipToPreviousChapter()
        #expect(controller.itemTime == 0)
    }

    @Test("Chapter skips do nothing on music, which has no chapters")
    func chapterSkipsNoOpWithoutChapters() async {
        let (controller, _, _) = makeController()
        await controller.play(track())
        controller.seek(to: 60)

        controller.skipToNextChapter()
        #expect(controller.itemTime == 60)
    }

    // MARK: - Durable position

    @Test("Durable position is reported on pause, seek and stop")
    func reportsDurablePosition() async {
        // Phase 6's sync outbox hangs off this callback, so it has to fire at
        // the moments a position actually changes meaningfully.
        let (controller, _, _) = makeController()
        var reports: [(MediaID, TimeInterval)] = []
        controller.onDurablePosition = { id, position, _ in
            reports.append((id, position))
        }

        await controller.play(book())
        controller.seek(to: 200)
        controller.pause()
        controller.stop()

        #expect(reports.count == 3)
        #expect(reports.allSatisfy { $0.0.remoteID == "bk-1" })
        #expect(reports.map(\.1) == [200, 200, 200])
    }

    // MARK: - Queue

    private func trackEntries(_ count: Int) -> [MediaEntry] {
        (0..<count).map { index in
            MediaEntry(
                id: MediaID(serverID: server, kind: .music, remoteID: "tr-\(index)"),
                role: .track,
                title: "Track \(index)",
                duration: 100
            )
        }
    }

    private func attachResolver(to controller: PlaybackController) {
        controller.resolveItem = { [source] entry in
            PlaybackItem(
                id: entry.id,
                title: entry.title,
                duration: entry.duration,
                timeline: .single(duration: entry.duration ?? 0, source: source(entry.id.remoteID))
            )
        }
    }

    @Test("Playing an album queues the rest of it")
    func playsQueue() async {
        // Tapping one track must not stop after that track.
        let (controller, _, _) = makeController()
        attachResolver(to: controller)

        await controller.play(entries: trackEntries(4), startingAt: 1)

        #expect(controller.item?.title == "Track 1")
        #expect(controller.queue.upNext.map(\.title) == ["Track 2", "Track 3"])
    }

    @Test("Next and previous move through the queue")
    func queueTransport() async {
        let (controller, _, _) = makeController()
        attachResolver(to: controller)
        await controller.play(entries: trackEntries(3), startingAt: 0)

        await controller.next()
        #expect(controller.item?.title == "Track 1")

        await controller.next()
        #expect(controller.item?.title == "Track 2")

        // Past the end with repeat off, it stops rather than wrapping.
        await controller.next()
        #expect(controller.item?.title == "Track 2")
        #expect(!controller.isPlaying)
    }

    @Test("Previous restarts the track once past the threshold")
    func previousRestartsCurrent() async {
        // A mis-tap thirty seconds in should not lose your place.
        let (controller, _, _) = makeController()
        attachResolver(to: controller)
        await controller.play(entries: trackEntries(3), startingAt: 1)

        controller.seek(to: 40)
        await controller.previous()
        #expect(controller.item?.title == "Track 1")
        #expect(controller.itemTime == 0)

        // Now near the start, so it steps back a track.
        await controller.previous()
        #expect(controller.item?.title == "Track 0")
    }

    @Test("Shuffle keeps the current track and preserves the rest")
    func shuffleKeepsCurrent() async {
        let (controller, _, _) = makeController()
        attachResolver(to: controller)
        await controller.play(entries: trackEntries(5), startingAt: 2)

        let playing = controller.item?.id
        controller.setShuffled(true)

        #expect(controller.isShuffled)
        #expect(controller.item?.id == playing)
        #expect(controller.queue.upNext.count == 4)
    }

    @Test("A resolver failure surfaces instead of failing silently")
    func resolverFailure() async {
        let (controller, _, _) = makeController()
        controller.resolveItem = { _ in throw ServerError.notAuthenticated }

        await controller.play(entries: trackEntries(2), startingAt: 0)

        // **The failure and the title, not the exact sentence.** The message
        // is localised, so asserting the English wording asserts the device's
        // language; the behaviour under test is that a resolver throwing
        // surfaces as a failure naming what could not be loaded.
        #expect(controller.status.isFailed)
        #expect(controller.status.failureReason?.contains("Track 0") == true)
    }

    @Test("A downloaded item plays from disk when the server cannot be reached")
    func offlineFallbackPlaysWhenResolveFails() async {
        // A server that cannot be reached at all must not mean a downloaded
        // item cannot be played — that is the entire point of downloading it.
        let (controller, _, _) = makeController()
        let entries = trackEntries(1)
        controller.resolveItem = { _ in throw ServerError.notAuthenticated }
        controller.resolveOffline = { [source] entry in
            PlaybackItem(
                id: entry.id,
                title: "From disk",
                duration: entry.duration,
                timeline: .single(duration: entry.duration ?? 0, source: source(entry.id.remoteID))
            )
        }

        await controller.play(entries: entries, startingAt: 0)

        #expect(controller.status == .playing)
        #expect(controller.item?.title == "From disk")
    }

    @Test("Nothing downloaded still surfaces the original failure")
    func offlineFallbackDoesNotMaskARealFailure() async {
        // The fallback must not swallow a failure that has no answer on disk —
        // `resolverFailure` above pins the case with no fallback at all; this
        // pins the case where one exists and has nothing to offer.
        let (controller, _, _) = makeController()
        controller.resolveItem = { _ in throw ServerError.notAuthenticated }
        controller.resolveOffline = { _ in nil }

        await controller.play(entries: trackEntries(1), startingAt: 0)

        // **The failure and the title, not the exact sentence.** The message
        // is localised, so asserting the English wording asserts the device's
        // language; the behaviour under test is that a resolver throwing
        // surfaces as a failure naming what could not be loaded.
        #expect(controller.status.isFailed)
        #expect(controller.status.failureReason?.contains("Track 0") == true)
    }

    @Test("Preparing the next track prefers what is already downloaded over asking the server")
    func prepareNextPrefersOffline() async {
        // The bug this pins: preparing the *next* track used to go through
        // `resolveItem` unconditionally, with no offline fallback at all —
        // fine when a bad connection fails fast, since `handlePartEnded`
        // falls through to a slower reload. Not fine on a weak connection,
        // which does not fail so much as hang: every track boundary on a
        // downloaded album waited on a request that never needed to happen,
        // since the file was already on disk. If `resolveItem` is never
        // even called for the next track, the transition cannot depend on
        // that request at all, regardless of how slowly — or whether — it
        // would have answered.
        let (controller, _, _) = makeController()
        let entries = trackEntries(2)
        var resolvedRemotely: [String] = []
        controller.resolveItem = { [source] entry in
            resolvedRemotely.append(entry.id.remoteID)
            return PlaybackItem(
                id: entry.id, title: entry.title, duration: entry.duration,
                timeline: .single(duration: entry.duration ?? 0, source: source(entry.id.remoteID))
            )
        }
        controller.resolveOffline = { [source] entry in
            PlaybackItem(
                id: entry.id, title: "\(entry.title) (offline)", duration: entry.duration,
                timeline: .single(duration: entry.duration ?? 0, source: source(entry.id.remoteID))
            )
        }

        await controller.play(entries: entries, startingAt: 0)
        // `play` kicks preparation off in its own `Task`; give it a beat.
        try? await Task.sleep(for: .milliseconds(50))

        // **This used to expect `["tr-0"]`**, because the tap path asked the
        // server for the track being started even when it was on disk, and
        // only preparation preferred the file. That asymmetry is gone — "if
        // I've downloaded an album, it should have flawless playback no
        // questions asked" — so a downloaded album now touches the network
        // nowhere, which subsumes this test's original guarantee rather than
        // weakening it: the boundary still cannot depend on a request that
        // was never made.
        #expect(resolvedRemotely.isEmpty)
    }

    @Test("A next track with nothing downloaded still asks the server")
    func prepareNextFallsBackToServerWhenNotDownloaded() async {
        // The opposite guarantee: preferring disk must not mean *only* disk,
        // or a queue mixing downloaded and streamed tracks would silently
        // stop preparing the streamed ones.
        let (controller, _, _) = makeController()
        let entries = trackEntries(2)
        var resolvedRemotely: [String] = []
        controller.resolveItem = { [source] entry in
            resolvedRemotely.append(entry.id.remoteID)
            return PlaybackItem(
                id: entry.id, title: entry.title, duration: entry.duration,
                timeline: .single(duration: entry.duration ?? 0, source: source(entry.id.remoteID))
            )
        }
        controller.resolveOffline = { _ in nil }

        await controller.play(entries: entries, startingAt: 0)
        try? await Task.sleep(for: .milliseconds(50))

        #expect(resolvedRemotely.sorted() == ["tr-0", "tr-1"])
    }

    @Test("Stopping clears the queue as well as the item")
    func stopClearsQueue() async {
        // Otherwise the lock screen keeps offering next/previous for a queue
        // that is no longer playing.
        let (controller, _, _) = makeController()
        attachResolver(to: controller)
        await controller.play(entries: trackEntries(3), startingAt: 0)

        controller.stop()

        #expect(controller.queue.isEmpty)
        #expect(controller.queue.upNext.isEmpty)
        #expect(controller.item == nil)
    }

    @Test("A slow resolve for a track the user has skipped past is discarded")
    func staleResolveIsIgnored() async {
        // Preparation is asynchronous, so it can land after the user has moved
        // on. Acting on it would gaplessly play the wrong track.
        let (controller, _, _) = makeController()
        let entries = trackEntries(3)

        controller.resolveItem = { [source] entry in
            if entry.title == "Track 1" {
                try? await Task.sleep(for: .milliseconds(120))
            }
            return PlaybackItem(
                id: entry.id,
                title: entry.title,
                duration: entry.duration,
                timeline: .single(duration: entry.duration ?? 0, source: source(entry.id.remoteID))
            )
        }

        await controller.play(entries: entries, startingAt: 0)
        // Jump away while Track 1's preparation is still in flight.
        await controller.jumpToQueueEntry(at: 2)
        try? await Task.sleep(for: .milliseconds(200))

        #expect(controller.item?.title == "Track 2")
    }

    // MARK: - Sleep timer

    @Test("A countdown timer stops playback and clears itself")
    func sleepCountdown() async throws {
        let (controller, _, _) = makeController()
        await controller.play(book())

        controller.startSleepTimer(.minutes(30))
        #expect(controller.sleepTimer == .minutes(30))
        #expect(controller.sleepRemaining == 1_800)

        controller.cancelSleepTimer()
        #expect(controller.sleepTimer == nil)
        #expect(controller.sleepRemaining == nil)
    }

    @Test("End-of-chapter sleep reports no countdown")
    func sleepEndOfChapter() async {
        // It is watched rather than scheduled, because a chapter's end moves
        // when the listener seeks.
        let (controller, _, _) = makeController()
        await controller.play(book())

        controller.startSleepTimer(.endOfEpisode)
        #expect(controller.sleepTimer == .endOfEpisode)
        #expect(controller.sleepRemaining == nil)

        controller.cancelSleepTimer()
    }

    @Test("Stopping cancels any running sleep timer")
    func stopCancelsSleep() async {
        let (controller, _, _) = makeController()
        await controller.play(book())
        controller.startSleepTimer(.minutes(15))

        controller.stop()

        #expect(controller.sleepTimer == nil)
    }

    // MARK: - Sleep timer: the fade (1.1 F1)

    /// A real file with a chapter ending `chapterEnd` seconds in, so the
    /// boundary is near and the player's clock really moves.
    private func localChapteredBook(chapterEnd: TimeInterval) throws -> PlaybackItem {
        var item = try localBook()
        item.chapters = [
            Chapter(id: 0, title: "One", start: 0, end: chapterEnd),
            Chapter(id: 1, title: "Two", start: chapterEnd, end: 30)
        ]
        return item
    }

    private func waitForSleep(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test("End of chapter fades the player down inside the last thirty seconds, and turning it off puts it back")
    func endOfChapterFades() async throws {
        let (controller, _, _) = makeController()
        await controller.play(try localChapteredBook(chapterEnd: 12))
        controller.startSleepTimer(.endOfEpisode)

        await waitForSleep { controller.player.volume < 1 }
        #expect(controller.player.volume < 0.5, "twelve seconds from the stop is well into the fade")
        #expect(controller.isPlaying)

        controller.cancelSleepTimer()
        #expect(controller.player.volume == 1, "turned off mid-fade, and the next play would be quiet")
    }

    @Test("When the timer stops playback the volume is back for the next play")
    func finishedTimerRestoresVolume() async throws {
        let (controller, _, _) = makeController()
        await controller.play(try localChapteredBook(chapterEnd: 2))
        controller.startSleepTimer(.endOfEpisode)

        await waitForSleep { controller.sleepTimer == nil }
        #expect(controller.sleepTimer == nil, "the timer never fired")
        #expect(!controller.isPlaying)
        #expect(controller.player.volume == 1, "stopped at silence, and the next play would be silent too")
    }

    @Test("A book the timer paused is left thirty seconds back, where the listener last heard it")
    func timerLeavesABookBack() async throws {
        let made = try TestAudio.makeFiles(count: 1, seconds: 60)
        let book = PlaybackItem(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-rewind"),
            title: "The Long Corridor",
            duration: 60,
            timeline: .single(duration: 60, source: .local(made.urls[0])),
            chapters: [Chapter(id: 0, title: "One", start: 0, end: 45), Chapter(id: 1, title: "Two", start: 45, end: 60)]
        )
        let (controller, _, _) = makeController()
        await controller.play(book)
        controller.seek(to: 43)
        await waitForSleep { controller.itemTime >= 43 }
        controller.startSleepTimer(.endOfEpisode)

        await waitForSleep { controller.sleepTimer == nil }
        #expect(!controller.isPlaying)
        #expect(controller.itemTime > 12 && controller.itemTime < 17, "left at \(controller.itemTime), not thirty seconds before the stop")
    }

    @Test("Music the timer paused stays where it stopped")
    func timerLeavesMusicWhereItIs() async throws {
        let (controller, _, _) = makeController()
        await controller.play(try localTrack())
        controller.startSleepCountdown(seconds: 2)
        await waitForSleep { controller.sleepTimer == nil && controller.sleepRemaining == nil && !controller.isPlaying }
        #expect(controller.itemTime >= 1, "music was moved back")
    }

    // MARK: - Sleep timer: a shake gives more time (1.3 F5)

    @Test("Extending during the fade brings the volume back and counts down ten more minutes")
    func extendingDuringTheFade() async throws {
        let (controller, _, _) = makeController()
        await controller.play(try localBook())
        controller.startSleepCountdown(seconds: 8)
        await waitForSleep { controller.player.volume < 1 }
        #expect(controller.isSleepFading)

        #expect(controller.extendSleepTimer())

        #expect(controller.player.volume == 1, "still quiet after asking for more time")
        #expect(!controller.isSleepFading)
        #expect(controller.sleepTimer == .minutes(10))
        let left = try #require(controller.sleepRemaining)
        #expect(left > 600 && left <= 608, "\(left) seconds left, not what remained plus ten minutes")
        #expect(controller.isPlaying)
        controller.cancelSleepTimer()
    }

    @Test("Nothing is extended before the fade, so a phone in a pocket adds no time")
    func extendingBeforeTheFadeDoesNothing() async throws {
        let (controller, _, _) = makeController()
        await controller.play(try localBook())
        controller.startSleepTimer(.minutes(30))

        #expect(!controller.extendSleepTimer())
        #expect(controller.sleepRemaining == 1_800)
        controller.cancelSleepTimer()
        #expect(!controller.extendSleepTimer(), "extended a timer that is not running")
    }

    @Test("Extending an end of chapter timer turns it into a countdown")
    func extendingEndOfChapter() async throws {
        let (controller, _, _) = makeController()
        await controller.play(try localChapteredBook(chapterEnd: 12))
        controller.startSleepTimer(.endOfEpisode)
        await waitForSleep { controller.isSleepFading }

        #expect(controller.extendSleepTimer())
        #expect(controller.sleepTimer == .minutes(10))
        #expect(controller.player.volume == 1)
        // Past where the chapter ended: still playing.
        await waitForSleep { controller.itemTime > 13 }
        #expect(controller.isPlaying, "stopped at the chapter it was extended past")
        controller.cancelSleepTimer()
    }

    // MARK: - Volume levelling (1.3 F8)

    private func levelledTrack(gain: Double) throws -> PlaybackItem {
        var item = try localTrack()
        item.replayGain = ReplayGain(trackGain: gain)
        return item
    }

    private func levelling(_ controller: PlaybackController, _ mode: VolumeLevelling.Mode) -> ListeningSettings {
        let settings = ListeningSettings(defaults: TestDefaults.named(UUID().uuidString))
        settings.volumeLevelling = mode
        controller.listening = settings
        return settings
    }

    @Test("A loud track is turned down, and only when levelling is on")
    func levelsALoudTrack() async throws {
        let (controller, _, _) = makeController()
        let settings = levelling(controller, .automatic)
        await controller.play(try levelledTrack(gain: -6))
        #expect(abs(controller.player.volume - 0.501) < 0.01, "played at \(controller.player.volume)")

        settings.volumeLevelling = .off
        controller.refreshLevelVolume()
        #expect(controller.player.volume == 1)
    }

    @Test("With levelling off the server's gain is ignored")
    func levellingOffByDefault() async throws {
        let (controller, _, _) = makeController()
        _ = levelling(controller, .off)
        await controller.play(try levelledTrack(gain: -6))
        #expect(controller.player.volume == 1)
    }

    @Test("The sleep fade ends by putting a levelled track back where levelling had it, not at full")
    func fadeAndLevellingShareTheVolume() async throws {
        let (controller, _, _) = makeController()
        _ = levelling(controller, .automatic)
        await controller.play(try levelledTrack(gain: -6))
        controller.startSleepCountdown(seconds: 8)
        await waitForSleep { controller.player.volume < 0.4 }
        #expect(controller.player.volume < 0.4, "the fade never went below the levelled volume")

        controller.cancelSleepTimer()
        #expect(abs(controller.player.volume - 0.501) < 0.01, "left at \(controller.player.volume) after the fade")
    }

    @Test("The track after a levelled one is not left turned down")
    func levellingFollowsTheItem() async throws {
        let (controller, _, _) = makeController()
        _ = levelling(controller, .automatic)
        await controller.play(try levelledTrack(gain: -9))
        #expect(controller.player.volume < 0.4)
        await controller.play(try localTrack())
        #expect(controller.player.volume == 1)
    }

    @Test("A book already paused when the timer runs out is not moved")
    func pausedBookIsNotMoved() async throws {
        let (controller, _, _) = makeController()
        await controller.play(try localBook())
        controller.seek(to: 20)
        await waitForSleep { controller.itemTime >= 20 }
        controller.startSleepCountdown(seconds: 1)
        controller.pause()
        let pausedAt = controller.itemTime
        await waitForSleep { controller.sleepRemaining == nil }
        #expect(abs(controller.itemTime - pausedAt) < 0.5, "moved from \(pausedAt) to \(controller.itemTime) with nothing missed")
    }

    @Test("A countdown fades as it ends, by the clock")
    func countdownFades() async throws {
        let (controller, _, _) = makeController()
        await controller.play(try localTrack())
        controller.startSleepCountdown(seconds: 3)
        #expect(controller.sleepRemaining == 3)

        await waitForSleep { controller.player.volume < 0.5 }
        #expect(controller.player.volume < 0.5)
        await waitForSleep { controller.sleepRemaining == nil }
        #expect(!controller.isPlaying)
        #expect(controller.player.volume == 1)
    }

    @Test("Stopping mid-fade puts the volume back")
    func stopMidFadeRestoresVolume() async throws {
        let (controller, _, _) = makeController()
        await controller.play(try localTrack())
        controller.startSleepCountdown(seconds: 5)
        await waitForSleep { controller.player.volume < 1 }
        #expect(controller.player.volume < 1)

        controller.stop()
        #expect(controller.player.volume == 1)
    }

    @Test("Now Playing is told the rate is zero while paused")
    func nowPlayingReflectsPause() async {
        let (controller, _, nowPlaying) = makeController()
        await controller.play(track())
        controller.pause()

        #expect(nowPlaying.updates.last?.rate == 0)
        #expect(nowPlaying.updates.first?.rate == 1.0)
    }

    // MARK: - Taking back an accidental scrub

    /// A two-hour episode, one file — the shape the report came from.
    /// `book()` is 350 seconds long, so an hour into it is not a position it
    /// can hold; the first cut of these tests used it and clamped silently.
    private func episode() -> PlaybackItem {
        PlaybackItem(
            id: MediaID(serverID: server, kind: .podcast, remoteID: "ep-1"),
            title: "283: Updates on Updates!",
            subtitle: "Two Hot Takes",
            duration: 7_200,
            timeline: .single(duration: 7_200, source: source("ep-1"))
        )
    }

    /// Reported from a real phone: a paused podcast, an hour in, jumped to
    /// nearly finished while the listener was swiping for notifications. They
    /// never touched the app — the Lock Screen, Control Centre, Notification
    /// Centre and the Dynamic Island all draw a Now Playing scrubber, and all
    /// of them drive `changePlaybackPositionCommand`, which this controller
    /// obeyed instantly and irreversibly. Worse for a podcast than it sounds:
    /// the new position is pushed to Audiobookshelf straight away, so the real
    /// one is destroyed on the server too.
    ///
    /// The input cannot be prevented — it lands on Apple's own UI, whose hit
    /// area is not ours. So the fix is that it can be taken back.
    @Test("A big scrub can be taken back")
    func scrubIsUndoable() async {
        let (controller, _, _) = makeController()
        await controller.play(episode(), startAt: 3_600)
        #expect(controller.undoableSeek == nil, "nothing has been scrubbed yet")

        controller.seek(to: 3_400, from: .scrubber)

        #expect(controller.undoableSeek?.from == 3_600)
        #expect(controller.undoableSeek?.to == 3_400)
        #expect(controller.offeredSeekUndo?.from == 3_600, "what both players offer back")

        controller.undoSeek()

        #expect(controller.itemTime == 3_600, "undo has to put the listener back")
        #expect(controller.undoableSeek == nil, "and the offer is spent")
    }

    /// The exact shape of the report: an hour in, thrown to the end.
    @Test("The reported jump — an hour in, thrown to the end — is recoverable")
    func theReportedJumpIsRecoverable() async {
        let (controller, _, _) = makeController()
        await controller.play(episode(), startAt: 3_600)

        // What the system scrubber does when a thumb drags across it.
        controller.seek(to: controller.duration - 5, from: .scrubber)
        #expect(controller.itemTime > 3_600)

        controller.undoSeek()
        #expect(controller.itemTime == 3_600)
    }

    /// A skip interval can be set as high as 90 seconds, so size alone cannot
    /// tell a damaging scrub from a deliberate skip. Origin can.
    @Test("Skip buttons and chapter jumps are not offered an undo")
    func controlSeeksAreNotUndoable() async {
        let (controller, _, _) = makeController()
        await controller.play(book(), startAt: 1_000)

        controller.skip(by: 90)
        #expect(controller.undoableSeek == nil, "a skip button is deliberate and repeatable")

        controller.seek(to: 300)
        #expect(controller.undoableSeek == nil, "the default origin must not be undoable")

        controller.skipToNextChapter()
        #expect(controller.undoableSeek == nil, "a chapter jump is deliberate too")
    }

    /// A nudge is not a lost place, and an undo button for one is clutter.
    @Test("A small scrub is not worth an undo")
    func smallScrubIsNotUndoable() async {
        let (controller, _, _) = makeController()
        await controller.play(episode(), startAt: 1_000)

        controller.seek(to: 1_000 + PlaybackController.undoableSeekThreshold - 1, from: .scrubber)

        #expect(controller.undoableSeek == nil)
    }

    /// The offer must not survive onto something else — undoing into a
    /// position that belongs to a different item would be its own bug.
    @Test("The undo does not survive a change of item")
    func undoIsClearedOnItemChange() async {
        let (controller, _, _) = makeController()
        await controller.play(episode(), startAt: 3_600)
        controller.seek(to: 100, from: .scrubber)
        #expect(controller.undoableSeek != nil)

        await controller.play(track())
        #expect(controller.undoableSeek == nil)
        #expect(controller.offeredSeekUndo == nil)
    }

    @Test("Stopping clears the undo")
    func undoIsClearedOnStop() async {
        let (controller, _, _) = makeController()
        await controller.play(episode(), startAt: 3_600)
        controller.seek(to: 100, from: .scrubber)

        controller.stop()

        #expect(controller.undoableSeek == nil)
    }

    /// Deliberately **not** on a timer: the accidental scrub usually happens on
    /// a lock screen, and the listener may not open the app for minutes.
    @Test("A second scrub replaces the offer rather than stacking")
    func secondScrubReplacesTheOffer() async {
        let (controller, _, _) = makeController()
        await controller.play(episode(), startAt: 3_600)

        controller.seek(to: 100, from: .scrubber)
        controller.seek(to: 200, from: .scrubber)

        #expect(controller.undoableSeek?.from == 100, "the offer tracks the most recent jump")
        controller.undoSeek()
        #expect(controller.itemTime == 100)
    }

    // MARK: - Rolling from one track into the next, over and over

    /// Lets the controller's own unstructured work finish.
    ///
    /// `prepareNext` runs in a `Task` of its own and the `currentItem`
    /// watchdog hops to the main actor through another, so neither is ordered
    /// against `Task.yield()`. Advancing the player before preparation has
    /// landed produced a state the real player never reaches — the player two
    /// files ahead of a preparation that then arrives late — and made these
    /// tests fail roughly one run in ten. A short sleep is the honest tool
    /// here: the thing being tested genuinely is asynchronous.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(30))
    }

    /// Real files for the album fixtures.
    ///
    /// **Not `https://example.test/…`.** `AVQueuePlayer` discards an item it
    /// cannot load and advances by itself, which is indistinguishable from a
    /// track boundary at this level — so an unreachable URL does not stand in
    /// for a real one, it silently drives the very transition under test. See
    /// `TestAudio`.
    private static let albumFiles: (directory: URL, urls: [URL]) = {
        // Force-tried deliberately: if the fixture cannot be written there is
        // nothing meaningful left to assert, and a nil here would surface as a
        // confusing failure in every album test instead of one clear one.
        try! TestAudio.makeFiles(count: 4, seconds: 30)
    }()

    /// Three music tracks, each a single file, as an album queue is.
    ///
    /// **`number` is annotated, and has to be.** Passing it to `ordinal:`,
    /// which takes an `Int?`, let the type checker infer the closure's
    /// parameter as `Int?` — so `"tr-\(number)"` interpolated the *optional*
    /// and every entry here was built with the id `tr-Optional(1)`, which
    /// matches no `albumItem(_:)` and no assertion written against a literal.
    private func albumEntries() -> [MediaEntry] {
        (1...4).map { (number: Int) in
            MediaEntry(
                id: MediaID(serverID: server, kind: .music, remoteID: "tr-\(number)"),
                role: .track,
                title: "Track \(number)",
                artwork: .remote(MediaID(serverID: server, kind: .music, remoteID: "al-1")),
                ordinal: number
            )
        }
    }

    private func albumItem(_ number: Int, artwork: ArtworkRef = .none) -> PlaybackItem {
        PlaybackItem(
            id: MediaID(serverID: server, kind: .music, remoteID: "tr-\(number)"),
            title: "Track \(number)",
            subtitle: "Mono Atlas",
            artwork: artwork,
            duration: 30,
            timeline: .single(duration: 30, source: .local(Self.albumFiles.urls[number - 1]))
        )
    }

    /// The file backing track `number`, for asserting what the player holds.
    private func albumURL(_ number: Int) -> URL { Self.albumFiles.urls[number - 1] }

    /// The file an engine item plays: on Apple platforms the item is the
    /// `AVPlayerItem` itself (`AudioEngine+AVFoundation.swift`).
    private func url(of playerItem: (any AudioEngineItem)?) -> URL? {
        ((playerItem as? AVPlayerItem)?.asset as? AVURLAsset)?.url
    }

    /// The file the controller believes it is playing, after rolling gaplessly
    /// into the next track.
    ///
    /// Reported from TestFlight on a walk, with a screenshot: the Now Playing
    /// screen sat on the *previous* track, pinned at its full duration with
    /// nothing left to run, while the next track was audibly playing. "The UI
    /// doesn't update and therefore gets stuck when trying to play track 3."
    ///
    /// That pinning is the tell. `TimelineCursor.update(offsetInPart:)` clamps
    /// an observed position to the current part's duration, so a periodic tick
    /// carrying the *next* file's position, mapped through the *previous*
    /// track's cursor, parks at exactly that track's length and stays there —
    /// which is a UI that never advanced while audio did.
    ///
    /// It never advanced because `adopt` took the newly-playing file from
    /// `player.currentItem`, read inside the end-of-item notification handler.
    /// Whether `AVQueuePlayer` has swapped `currentItem` by then is nowhere
    /// guaranteed — the same "assumed rather than named" shape as §3.29's
    /// crash. Lose that race and `playingPlayerItem` latches onto the file that
    /// just *finished*, so the next boundary's notification matches nothing,
    /// `handlePartEnded` never runs, and playback rolls on with the UI frozen
    /// one track behind. Track 1 → 2 works because `loadCurrentPart` sets
    /// `playingPlayerItem` explicitly; 2 → 3 is the first boundary that depends
    /// on `adopt`, which is exactly where the report said it stuck.
    ///
    /// Posting the notification by hand reproduces the losing side of that race
    /// deterministically: nothing has really played, so `currentItem` is still
    /// the outgoing file.
    @Test("Rolling into the next track tracks the file that is actually playing")
    func adoptTracksTheInsertedFile() async {
        let (controller, _, _) = makeController()
        controller.resolveItem = { [self] entry in albumItem(entry.ordinal ?? 1) }

        await controller.play(entries: albumEntries(), startingAt: 0)
        // Let `prepareNext` resolve track 2 and insert its file behind track 1.
        await settle()

        let first = controller.playingPlayerItem
        #expect(url(of: first) == albumURL(1))
        #expect(
            controller.player.items().count == 2,
            "track 2 has to be queued behind track 1 for the transition to be gapless"
        )
        let second = controller.player.items().last

        // Track 1 finishes. `AVQueuePlayer` has not swapped `currentItem` yet.
        NotificationCenter.default.post(
            name: AVPlayerItem.didPlayToEndTimeNotification,
            object: first
        )
        await settle()

        #expect(controller.item?.title == "Track 2", "the queue has to move on")
        #expect(
            url(of: controller.playingPlayerItem) == albumURL(2),
            "the controller must follow the file it queued, not whatever the player had not yet swapped in"
        )
        #expect(controller.playingPlayerItem === second)
    }

    /// The symptom the reporter actually saw: playback carries on, the screen
    /// does not. Track 3 is where it stopped, so track 3 is what this asserts.
    ///
    /// The notification is posted for **the file at the head of the player's
    /// own queue**, not for whatever the controller believes it is playing.
    /// That distinction is the entire test: posting for `playingPlayerItem`
    /// makes the handler's `ended === playingPlayerItem` guard true by
    /// construction and passes against the unfixed code, which is why the first
    /// version of this test was worthless.
    @Test("A third and fourth track still arrive after repeated boundaries")
    func queueSurvivesRepeatedBoundaries() async {
        let (controller, _, _) = makeController()
        controller.resolveItem = { [self] entry in albumItem(entry.ordinal ?? 1) }

        await controller.play(entries: albumEntries(), startingAt: 0)
        await settle()

        for expected in ["Track 2", "Track 3", "Track 4"] {
            let ending = controller.player.items().first
            // The notification arrives before `AVQueuePlayer` swaps
            // `currentItem` — the losing side of the race, and the one that
            // froze the screen on a real phone.
            NotificationCenter.default.post(
                name: AVPlayerItem.didPlayToEndTimeNotification,
                object: ending
            )
            await settle()
            // The player catches up afterwards, as it really does.
            controller.player.advanceToNextItem()
            await settle()

            #expect(controller.item?.title == expected)
            #expect(controller.status == .playing, "audio is still running, so the UI must say so")
            #expect(
                controller.playingPlayerItem === controller.player.currentItem,
                "the controller has to be following the file the player is on"
            )
        }
    }

    /// Exactly one copy of the next file, however many times preparation runs.
    ///
    /// `handlePartEnded` called `prepareNext()` and then `adopt` called it
    /// again, so two of them raced over `preparedNext`/`didInsertPreparedNext`.
    /// The loser resets the "already inserted" flag after the winner has
    /// inserted, and inserts a *second* copy of the same file — which the
    /// player then plays twice while the controller's queue has moved on once.
    @Test("Preparing the next track twice does not queue it twice")
    func preparationDoesNotDuplicate() async {
        let (controller, _, _) = makeController()
        controller.resolveItem = { [self] entry in albumItem(entry.ordinal ?? 1) }

        await controller.play(entries: albumEntries(), startingAt: 0)
        await settle()

        NotificationCenter.default.post(
            name: AVPlayerItem.didPlayToEndTimeNotification,
            object: controller.playingPlayerItem
        )
        await settle()

        // Asserted as "no file appears twice" rather than as an exact queue,
        // because nothing has really played here: `AVQueuePlayer` still holds
        // track 1 at its head, which on a device it would have consumed.
        let queued = controller.player.items().compactMap { [self] in url(of: $0) }
        #expect(
            Set(queued).count == queued.count,
            "no file may be queued twice; got \(queued.map(\.lastPathComponent))"
        )
        #expect(
            queued.contains(albumURL(3)),
            "track 3 still has to be queued behind track 2"
        )
    }

    /// Artwork survives the gapless path.
    ///
    /// `resolveNext` prefers `resolveOffline`, which builds its item from the
    /// download manifest alone — and a manifest whose `artworkURL` was never
    /// captured yields `.none`. So a track tapped by hand showed its cover and
    /// the very next track, rolled into gaplessly, showed a grey letter tile.
    /// That is the second thing the TestFlight screenshots caught.
    @Test("A gaplessly-adopted track keeps the queue entry's artwork")
    func adoptedTrackKeepsArtwork() async {
        let (controller, _, _) = makeController()
        controller.resolveItem = { [self] entry in albumItem(entry.ordinal ?? 1) }
        // The downloaded copy knows the file, but not the cover.
        controller.resolveOffline = { [self] entry in albumItem(entry.ordinal ?? 1) }

        await controller.play(entries: albumEntries(), startingAt: 0)
        await settle()

        NotificationCenter.default.post(
            name: AVPlayerItem.didPlayToEndTimeNotification,
            object: controller.playingPlayerItem
        )
        await settle()

        #expect(controller.item?.title == "Track 2")
        #expect(
            controller.item?.artwork == .remote(MediaID(serverID: server, kind: .music, remoteID: "al-1")),
            "the queue entry knows the cover even when the manifest does not"
        )
    }

    /// Reported as "shuffle/repeat isn't retained when restarting the app"
    /// (2026-10-04): the saved queue held neither, and the restore turned
    /// shuffle off and took repeat from a player that had just launched.
    /// Through the file format, the way a relaunch reads it.
    @Test("Shuffle and repeat come back with a saved queue after a relaunch")
    func shuffleAndRepeatSurviveRelaunch() async throws {
        let (controller, _, _) = makeController()
        controller.resolveItem = { [self] entry in albumItem(entry.ordinal ?? 1) }
        await controller.play(entries: albumEntries(), startingAt: 1)
        controller.setShuffled(true)
        controller.repeatMode = .all
        let saved = try #require(controller.snapshot)
        let file = try JSONEncoder().encode(saved)

        let (relaunched, _, _) = makeController()
        relaunched.resolveItem = { [self] entry in albumItem(entry.ordinal ?? 1) }
        await relaunched.play(try JSONDecoder().decode(PlaybackSnapshot.self, from: file), beginPaused: true)

        #expect(relaunched.isShuffled, "shuffle was on")
        #expect(relaunched.repeatMode == .all, "repeat was all")
        #expect(relaunched.queue.playOrder.map(\.id) == controller.queue.playOrder.map(\.id), "the same shuffle, not a new one")
        #expect(relaunched.item?.id == controller.item?.id)
        relaunched.setShuffled(false)
        #expect(relaunched.queue.playOrder.map(\.id) == albumEntries().map(\.id), "unshuffles to the album's order")
        #expect(relaunched.item?.id == controller.item?.id, "and the track playing stays put")
    }

    @Test("A shuffle or repeat change is reported at once, so a paused queue saves it")
    func modeChangesAreReported() {
        let (controller, _, _) = makeController()
        let reports = ModeReports()
        controller.onModesChanged = { reports.count += 1 }
        controller.setShuffled(true)
        controller.repeatMode = .one
        #expect(reports.count == 2)
    }

    /// Running out of queue has to stop the audio, not just the label.
    ///
    /// The last branch of `handlePartEnded` set `status = .paused` without ever
    /// telling the player, so anything still sitting in `AVQueuePlayer` kept
    /// sounding under a UI that said it had stopped.
    @Test("The end of the queue actually stops the player")
    func endOfQueueStopsAudio() async {
        let (controller, _, _) = makeController()
        controller.resolveItem = { [self] entry in albumItem(entry.ordinal ?? 1) }

        await controller.play(entries: [albumEntries()[0]], startingAt: 0)
        // **Playing, not merely asked to play**, before the end is posted. A
        // fixed `settle()` here failed two full runs in five on a loaded Mac
        // (2026-10-04): when the load took longer than 30 ms, the end was
        // posted first and the load's own `play()` then started the player
        // again, which is the shape of the bug under test produced by the
        // test. Only the precondition waits; the assertion below does not, so
        // a player that is stopped and then restarts still fails it.
        #expect(await waitFor {
            controller.status == .playing && controller.playingPlayerItem != nil && controller.player.rate > 0
        }, "the track never started, so there is no end to post")

        NotificationCenter.default.post(
            name: AVPlayerItem.didPlayToEndTimeNotification,
            object: controller.playingPlayerItem
        )
        await settle()

        #expect(controller.status == .paused)
        #expect(controller.player.rate == 0, "a paused transport must not leave the player running")
    }

    @Test("CarPlay is told the playback state, not just the rate")
    func publishesPlaybackState() async {
        // Reported from the car: a podcast started from CarPlay played, the
        // scrubber counted up, and the button said Play. The rate in
        // `nowPlayingInfo` drives how the system extrapolates elapsed time, but
        // `CPNowPlayingTemplate` takes the button from
        // `MPNowPlayingInfoCenter.playbackState` — which was never set. Pressing
        // Play was the only thing that made the system's own bookkeeping agree.
        #expect(NowPlayingPresenter.playbackState(forRate: 1.0) == .playing)
        // A speed other than 1× is still playing. Comparing to 1 rather than 0
        // would have said "paused" for every listener at 1.5×.
        #expect(NowPlayingPresenter.playbackState(forRate: 1.5) == .playing)
        #expect(NowPlayingPresenter.playbackState(forRate: 0.8) == .playing)
        #expect(NowPlayingPresenter.playbackState(forRate: 0) == .paused)
    }

    // MARK: - Dismissing

    /// Reported as "I had a song in the mini player and I dismissed it but it
    /// never got removed from the Continue listening section".
    ///
    /// Wired the way `AppServices.performPrepare` wires it — a durable position
    /// and every active-item change save the snapshot, a dismissal forgets it —
    /// because **the order is the bug waiting to happen**. `stop()` reports a
    /// durable position on its way out, and that report goes straight back
    /// through the save closure; a `dismiss()` that forgot the queue before
    /// stopping would have it written back underneath, which is exactly the
    /// symptom being fixed and would look like no change at all.
    @Test("Dismissing forgets the saved queue, and stopping does not")
    func dismissForgetsTheSavedQueue() async {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "quietcast-dismiss-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lastPlayed = PlaybackSnapshotStore(directory: directory)

        let (controller, _, _) = makeController()
        // A queue, not a bare item: `snapshot` is built from the queue's play
        // order, and `play(_:)` on its own leaves it empty — there would be
        // nothing to save and the test would pass for the wrong reason.
        controller.resolveItem = { [self] _ in track() }
        controller.onDurablePosition = { _, _, _ in
            if let snapshot = controller.snapshot { lastPlayed.save(snapshot) }
        }
        controller.onActiveItemChanged = { _ in
            if let snapshot = controller.snapshot { lastPlayed.save(snapshot) }
        }
        controller.onDismissed = { kind in lastPlayed.forget(kind: kind) }

        await controller.play(entries: [musicEntry()], startingAt: 0)
        #expect(lastPlayed.snapshot(for: .music) != nil, "the queue must be saved before it can be forgotten")

        // Stopping is not dismissing. The transport clearing is not a statement
        // about whether the listener is finished with the album — an interrupted
        // playback, or anything else that ends audio, must leave the shelf alone.
        controller.stop()
        #expect(lastPlayed.snapshot(for: .music) != nil)

        await controller.play(entries: [musicEntry()], startingAt: 0)
        controller.dismiss()

        #expect(lastPlayed.snapshot(for: .music) == nil)
        #expect(PlaybackSnapshotStore(directory: directory).resumables.isEmpty)
        #expect(controller.item == nil)
    }

    @Test("Dismissing with nothing loaded does nothing at all")
    func dismissWithNothingLoaded() {
        let (controller, _, _) = makeController()
        var forgotten: [MediaKind] = []
        controller.onDismissed = { forgotten.append($0) }

        controller.dismiss()

        // No item means no kind, and forgetting "whichever was last" would take
        // out a queue the listener never touched.
        #expect(forgotten.isEmpty)
    }
}

/// Holds a resolve until the test lets it go.
private final class HeldResolve: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }

    func open() {
        lock.lock()
        isOpen = true
        let waiting = waiter
        waiter = nil
        lock.unlock()
        waiting?.resume()
    }
}

/// The latest request to play wins (pre-submission hardening CC3).
///
/// The queue was assigned at once and `generation` moved only once loading
/// began, after the resolve, so a slow resolve for an earlier tap came back
/// and replaced whatever the listener had tapped since. Real local files, so
/// AVFoundation cannot advance anything on its own while the test waits.
@Suite("Latest request wins")
@MainActor
struct LatestRequestWinsTests {

    private let server = UUID()

    private func setUp() throws -> (PlaybackController, MediaEntry, MediaEntry, [MediaID: PlaybackItem]) {
        let made = try TestAudio.makeFiles(count: 2, seconds: 30)
        let book = MediaEntry(id: MediaID(serverID: server, kind: .audiobook, remoteID: "slow-book"), role: .book, title: "The Long Corridor")
        let album = MediaEntry(id: MediaID(serverID: server, kind: .music, remoteID: "quick-track"), role: .track, title: "Halflight")
        let items = [
            book.id: PlaybackItem(id: book.id, title: book.title, duration: 30, timeline: .single(duration: 30, source: .local(made.urls[0]))),
            album.id: PlaybackItem(id: album.id, title: album.title, duration: 30, timeline: .single(duration: 30, source: .local(made.urls[1])))
        ]
        let controller = PlaybackController(session: SpySession(), nowPlaying: SpyNowPlaying())
        return (controller, book, album, items)
    }

    @Test("A slow resolve for an earlier tap does not replace a later one")
    func slowEarlierTapLoses() async throws {
        let (controller, book, album, items) = try setUp()
        let gate = HeldResolve()
        var asked: [MediaID] = []
        controller.resolveItem = { entry in
            asked.append(entry.id)
            if entry.id == book.id { await gate.wait() }
            return items[entry.id]!
        }

        let slow = Task { await controller.play(entries: [book], startingAt: 0) }
        while !asked.contains(book.id) { await Task.yield() }

        await controller.play(entries: [album], startingAt: 0)
        #expect(controller.item?.id == album.id)

        gate.open()
        await slow.value

        #expect(controller.item?.id == album.id, "the book's late resolve replaced the album")
        #expect(controller.queue.current?.id == album.id)
        controller.stop()
    }

    @Test("Stopping while something resolves leaves nothing playing")
    func stopCancelsAPendingResolve() async throws {
        let (controller, book, _, items) = try setUp()
        let gate = HeldResolve()
        var asked = false
        controller.resolveItem = { entry in
            asked = true
            await gate.wait()
            return items[entry.id]!
        }

        let slow = Task { await controller.play(entries: [book], startingAt: 0) }
        while !asked { await Task.yield() }
        controller.stop()
        gate.open()
        await slow.value

        #expect(controller.item == nil, "a stopped player started the book when the server answered")
        #expect(controller.status != .playing)
    }
}
