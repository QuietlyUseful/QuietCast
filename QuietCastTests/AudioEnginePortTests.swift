import Foundation
import Testing
@testable import QuietCastCore

/// The audio engine port (docs/android/shared-code.md §3): `PlaybackController`
/// over an engine this test controls, so the rules the controller keeps about a
/// queue player hold on both platforms, and so the orderings a real player
/// chooses for itself can be chosen here, one at a time.
///
/// The suites that play real files through `AVQueuePlayer`
/// (`PlaybackBoundaryLiveTests`, much of `PlaybackControllerTests`) stay: they
/// are what proves the Apple engine keeps these rules. These prove the
/// controller keeps them over any engine.
@Suite("The audio engine port", .serialized)
@MainActor
struct AudioEnginePortTests {

    // MARK: - Doubles

    final class FakeItem: AudioEngineItem {
        let url: URL
        var engineStatus: AudioEngineItemStatus = .unknown
        var playedSeconds: TimeInterval? = 0
        init(url: URL) { self.url = url }
    }

    /// A queue player that does nothing by itself: the test says when a file
    /// ends, fails or stalls, and when a seek lands.
    final class FakeEngine: AudioEngine {
        weak var delegate: (any AudioEngineDelegate)?
        private(set) var queue: [FakeItem] = []
        private(set) var watched: FakeItem?
        /// A dead player takes a rate and does nothing with it (§3.98).
        var rate: Float = 0 { didSet { if isDead { rate = 0 } } }
        var volume: Float = 1
        var currentTime: TimeInterval? = 0
        /// As a player is once the audio service that made it has gone.
        var isDead = false
        private(set) var rebuilds = 0
        func rebuild() {
            rebuilds += 1
            isDead = false
            queue.removeAll()
            rate = 0
        }
        var pendingSeeks: [(seconds: TimeInterval, complete: @MainActor () -> Void)] = []

        func makeItem(url: URL) -> any AudioEngineItem { FakeItem(url: url) }
        func append(_ item: any AudioEngineItem) { queue.append(item as! FakeItem) }
        func remove(_ item: any AudioEngineItem) { queue.removeAll { $0 === item } }
        func removeAll() { queue.removeAll() }
        var currentItem: (any AudioEngineItem)? { queue.first }
        func seek(to seconds: TimeInterval, completion: @escaping @MainActor () -> Void) {
            pendingSeeks.append((seconds, completion))
        }
        func pause() { rate = 0 }
        var control: AudioEngineControl { rate > 0 ? .playing : .paused }
        func watch(_ item: (any AudioEngineItem)?) { watched = item as? FakeItem }

        var urls: [String] { queue.map(\.url.lastPathComponent) }

        /// The engine moving on by itself, as a queue player does at a boundary.
        func advance() {
            guard !queue.isEmpty else { return }
            queue.removeFirst()
            delegate?.engineCurrentItemChanged(self)
        }
    }

    final class FakeSession: AudioSessionControlling, @unchecked Sendable {
        var activations = 0
        var handle: (@MainActor (AudioSessionEvent) -> Void)?
        func activate(forSpokenWord: Bool) async throws { activations += 1 }
        func deactivate() throws {}
        func observeEvents(_ handle: @escaping @MainActor (AudioSessionEvent) -> Void) -> AnyObject? {
            self.handle = handle
            return nil
        }
        var phoneSetsVolume: Bool { true }
    }

    final class SilentNowPlaying: NowPlayingPresenting, @unchecked Sendable {
        func update(item: PlaybackItem, itemTime: TimeInterval, duration: TimeInterval, rate: Double) {}
        func clear() {}
    }

    final class FakeRemoteCommands: RemoteCommandsControlling {
        func activate() {}
        func configure(for kind: MediaKind?, skipBack: TimeInterval, skipForward: TimeInterval) {}
        func syncModes(shuffled: Bool, repeatMode: RepeatMode, site: String) {}
    }

    // MARK: - Fixtures

    private let server = UUID()

    private func make() -> (PlaybackController, FakeEngine, FakeSession) {
        let engine = FakeEngine()
        let session = FakeSession()
        let controller = PlaybackController(
            engine: engine,
            session: session,
            nowPlaying: SilentNowPlaying(),
            remoteCommands: { _ in FakeRemoteCommands() }
        )
        return (controller, engine, session)
    }

    private func track(_ name: String, seconds: TimeInterval = 200) -> PlaybackItem {
        PlaybackItem(
            id: MediaID(serverID: server, kind: .music, remoteID: name),
            title: name,
            subtitle: nil,
            duration: seconds,
            timeline: .single(duration: seconds, source: .remote(URL(string: "https://music.example.test/\(name).mp3")!))
        )
    }

    private func entry(_ name: String) -> MediaEntry {
        MediaEntry(id: MediaID(serverID: server, kind: .music, remoteID: name), role: .track, title: name)
    }

    /// A two-track album playing, with the second file queued behind the first.
    private func playingAlbum() async throws -> (PlaybackController, FakeEngine, FakeSession) {
        let (controller, engine, session) = make()
        controller.resolveItem = { [self] entry in track(entry.id.remoteID) }
        await controller.play(entries: [entry("a"), entry("b")], startingAt: 0)
        try #require(await waitFor { engine.queue.count == 2 }, "the next track was never queued")
        return (controller, engine, session)
    }

    private func waitFor(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    // MARK: - The queue

    @Test("A queue goes to the engine with the next track already behind the first")
    func gaplessQueue() async throws {
        let (controller, engine, _) = try await playingAlbum()
        #expect(engine.urls == ["a.mp3", "b.mp3"])
        #expect(controller.status == .playing)
        #expect(engine.rate == 1)
        #expect(engine.watched === engine.queue.first, "the playing file is the one watched")
    }

    /// state-of-the-app §3.31: the end of a file arrives before the player has
    /// moved `currentItem` on. Reading `currentItem` there latched onto the
    /// file that had just finished, and the screen froze a track behind.
    @Test("At a boundary the file the controller queued is adopted, not what the engine calls current")
    func boundaryAdoptsTheHeldFile() async throws {
        let (controller, engine, _) = try await playingAlbum()
        let first = engine.queue[0]
        let second = engine.queue[1]

        // Ended, and the engine has *not* moved on yet.
        engine.delegate?.engine(engine, itemEnded: first)

        #expect(controller.item?.id.remoteID == "b")
        #expect(controller.playingPlayerItem === second)
        #expect(engine.watched === second)

        // Then it does, and nothing happens twice.
        engine.advance()
        #expect(controller.item?.id.remoteID == "b")
        #expect(controller.queue.position == 1)
    }

    /// The same rule inside one item: a book's second file, queued behind its
    /// first, is the one adopted when the first ends.
    @Test("Inside a book, the next file is the one the controller queued")
    func partBoundaryAdoptsTheHeldFile() async throws {
        let (controller, engine, _) = make()
        let book = PlaybackItem(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "book"),
            title: "The Long Corridor",
            subtitle: nil,
            duration: 300,
            timeline: Timeline(sequentialDurations: [
                (100, .remote(URL(string: "https://books.example.test/p0.mp3")!)),
                (200, .remote(URL(string: "https://books.example.test/p1.mp3")!)),
            ])
        )
        await controller.play(book)
        #expect(engine.urls == ["p0.mp3", "p1.mp3"])
        let second = engine.queue[1]

        engine.delegate?.engine(engine, itemEnded: engine.queue[0])

        #expect(controller.playingPlayerItem === second)
        #expect(engine.watched === second)
        #expect(controller.itemTime == 100, "the second file starts 100 seconds into the book")
    }

    @Test("The engine moving on without saying the file ended is caught up with")
    func watchdogCatchesASilentBoundary() async throws {
        let (controller, engine, _) = try await playingAlbum()
        engine.queue[0].playedSeconds = 199
        engine.advance()
        #expect(controller.item?.id.remoteID == "b")
    }

    @Test("A file the engine dropped unplayed is not taken for one that finished")
    func droppedFileIsNotABoundary() async throws {
        let (controller, engine, _) = try await playingAlbum()
        engine.queue[0].playedSeconds = 0
        engine.advance()
        #expect(controller.item?.id.remoteID == "a", "nothing played, so nothing finished")
    }

    @Test("An end reported for a file that is not playing changes nothing")
    func staleEndIsIgnored() async throws {
        let (controller, engine, _) = try await playingAlbum()
        var completed: [MediaID] = []
        controller.onItemCompleted = { completed.append($0) }

        engine.delegate?.engine(engine, itemEnded: engine.queue[1])
        engine.delegate?.engine(engine, itemEnded: FakeItem(url: URL(string: "https://elsewhere.test/x.mp3")!))

        #expect(controller.item?.id.remoteID == "a")
        #expect(completed.isEmpty)
    }

    // MARK: - Failure

    @Test("A file that never opened, with nothing to fall back to, is reported")
    func unopenedFileFails() async throws {
        let (controller, engine, _) = make()
        await controller.play(track("a"))
        let playing = try #require(engine.queue.first)
        playing.engineStatus = .failed

        engine.delegate?.engine(engine, itemFailed: playing, reason: "the file would not open")

        #expect(controller.status.isFailed)
    }

    /// state-of-the-app §3.50: a file that arrived short opens, plays, and
    /// then fails where its audio runs out. Freezing there left an album a
    /// minute short of the end of a track with nowhere to go.
    @Test("A file that played and then gave out moves on to the next track")
    func playedThenFailedMovesOn() async throws {
        let (controller, engine, _) = try await playingAlbum()
        engine.queue[0].engineStatus = .ready

        engine.delegate?.engine(engine, itemFailed: engine.queue[0], reason: "Invalid sample cursor")

        #expect(await waitFor { controller.item?.id.remoteID == "b" })
        #expect(!controller.status.isFailed)
    }

    @Test("A failure reported for a file that is not playing changes nothing")
    func staleFailureIsIgnored() async throws {
        let (controller, engine, _) = try await playingAlbum()
        engine.delegate?.engine(engine, itemFailed: engine.queue[1], reason: "elsewhere")
        #expect(controller.status == .playing)
        #expect(controller.item?.id.remoteID == "a")
    }

    // MARK: - Buffering

    @Test("A stall says loading, and the buffer refilling says playing again")
    func stallAndRecovery() async throws {
        let (controller, engine, _) = try await playingAlbum()
        let playing = engine.queue[0]

        engine.delegate?.engine(engine, itemStalled: playing)
        #expect(controller.status == .loading)

        engine.delegate?.engine(engine, itemRecovered: engine.queue[1])
        #expect(controller.status == .loading, "only the playing file's buffer counts")

        engine.delegate?.engine(engine, itemRecovered: playing)
        #expect(controller.status == .playing)
    }

    // MARK: - Seeking

    /// Two skips in quick succession: the first seek's completion arrived while
    /// the second was in flight, ended the seeking state, and the next tick
    /// wrote the old position back (CarPlay, 2026-09-27).
    @Test("An overtaken seek's completion does not end the newer seek")
    func overtakenSeek() async throws {
        let (controller, engine, _) = try await playingAlbum()
        controller.seek(to: 30)
        controller.seek(to: 60)
        #expect(engine.pendingSeeks.map(\.seconds) == [30, 60])

        engine.pendingSeeks[0].complete()
        engine.delegate?.engine(engine, tickedAt: 31)
        #expect(controller.itemTime == 60, "a tick from before the newest seek landed")

        engine.pendingSeeks[1].complete()
        engine.delegate?.engine(engine, tickedAt: 61)
        #expect(controller.itemTime == 61)
    }

    // MARK: - Transport

    @Test("Pause stops the engine, and play sets it going at the listener's speed")
    func pauseAndResume() async throws {
        let (controller, engine, _) = try await playingAlbum()
        controller.setSpeed(.x15)
        #expect(engine.rate == 1.5)

        controller.pause()
        #expect(engine.rate == 0)
        #expect(controller.status == .paused)

        controller.resume()
        #expect(engine.rate == 1.5)
    }

    @Test("Stopping empties the engine")
    func stopEmpties() async throws {
        let (controller, engine, _) = try await playingAlbum()
        controller.stop()
        #expect(engine.queue.isEmpty)
        #expect(engine.rate == 0)
        #expect(engine.watched == nil)
    }

    // MARK: - The session's events

    @Test("An interruption pauses, and its end resumes only when the system allows it")
    func interruption() async throws {
        let (controller, engine, session) = try await playingAlbum()
        let handle = try #require(session.handle, "the controller never asked for the session's events")

        handle(.interruptionBegan)
        #expect(controller.status == .paused)
        handle(.interruptionEnded(shouldResume: true))
        #expect(await waitFor { controller.status == .playing })
        #expect(engine.rate == 1)

        handle(.interruptionBegan)
        handle(.interruptionEnded(shouldResume: false))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(controller.status == .paused)
    }

    /// §3.92. The system deactivates the session for an interruption and
    /// gives it back only when it says the app may resume. One that did not
    /// left the controller believing it still held the session, and the next
    /// play set a rate without taking it.
    @Test("A play after an interruption that never handed the session back takes it again")
    func playAfterInterruptionTakesTheSession() async throws {
        let (controller, engine, session) = try await playingAlbum()
        let handle = try #require(session.handle)

        handle(.interruptionBegan)
        handle(.interruptionEnded(shouldResume: false))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(controller.status == .paused)
        let before = session.activations

        #expect(controller.remotePlay())
        #expect(await waitFor { engine.rate == 1 }, "play never started the engine")
        #expect(session.activations == before + 1, "the rate was set on a session nobody had activated")
    }

    // MARK: - Play from outside the app (§3.92)

    @Test("A remote play with nothing loaded asks for the last queue, and says whether there was one")
    func remotePlayWithNothingLoaded() async throws {
        let (controller, _, _) = make()
        #expect(!controller.remotePlay(), "nothing to play was reported as a success")
        #expect(!controller.remoteTogglePlayPause())

        var asked = 0
        controller.onPlayWithNothingLoaded = { asked += 1; return true }
        #expect(controller.remotePlay())
        #expect(controller.remoteTogglePlayPause())
        #expect(asked == 2)
    }

    @Test("A remote play with something loaded resumes it and asks for nothing else")
    func remotePlayWithSomethingLoaded() async throws {
        let (controller, engine, _) = try await playingAlbum()
        var asked = 0
        controller.onPlayWithNothingLoaded = { asked += 1; return true }

        #expect(controller.remoteTogglePlayPause())
        #expect(controller.status == .paused)
        #expect(controller.remotePlay())
        #expect(await waitFor { engine.rate == 1 })
        #expect(controller.remoteTogglePlayPause())
        #expect(controller.status == .paused)
        #expect(asked == 0)
    }

    @Test("Losing the output pauses; any other route change does not")
    func routeLoss() async throws {
        let (controller, _, session) = try await playingAlbum()
        let handle = try #require(session.handle)
        handle(.routeChanged(deviceLost: false))
        #expect(controller.status == .playing)
        handle(.routeChanged(deviceLost: true))
        #expect(controller.status == .paused)
    }
}
