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
        /// The system will not let this app start audio: what it says to a
        /// process with no window that asks after its moment has passed.
        var refuses = false
        struct Refused: Error {}
        var handle: (@MainActor (AudioSessionEvent) -> Void)?
        func activate(forSpokenWord: Bool) async throws {
            activations += 1
            if refuses { throw Refused() }
        }
        func deactivate() throws {}
        func observeEvents(_ handle: @escaping @MainActor (AudioSessionEvent) -> Void) -> AnyObject? {
            self.handle = handle
            return nil
        }
        /// A car is the output: it sets its own volume.
        var isInCar = false
        var phoneSetsVolume: Bool { !isInCar }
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

    private func waitFor(seconds: Double = 2, _ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<Int(seconds * 100) {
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

    /// The clock was read as the first file ended and again two seconds into
    /// the second, and the difference, minus the length of an episode, was
    /// taken for a player that had not moved: "SILENT after gapless boundary,
    /// clock -3007.55s" at every boundary of a queue that played on without a
    /// gap (iPhone, 2026-12-26, §3.106).
    @Test("A clock that began again at a boundary is not a clock that stopped")
    func boundaryIsNotSilence() async throws {
        let (controller, engine, _) = try await playingAlbum()
        engine.rate = 1
        engine.currentTime = 200
        engine.delegate?.engine(engine, itemEnded: engine.queue[0])
        #expect(controller.item?.id.remoteID == "b")

        engine.currentTime = 2
        try #require(
            await waitFor(seconds: 4) { controller.lastAudibility != nil },
            "the boundary was never checked"
        )
        #expect(controller.lastAudibility?.context == "gapless boundary")
        #expect(controller.lastAudibility?.audible == true, "a boundary that kept sounding was called silent")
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

    /// The player's clock is where it was until a seek lands, and pause read
    /// it: a book paused as it started was reported at 0:00, to the server
    /// too (§3.103). Found by handing one to a speaker at once.
    @Test("A pause before a seek has landed keeps the place asked for")
    func pausedMidSeek() async throws {
        let (controller, engine, _) = try await playingAlbum()
        var reported: [TimeInterval] = []
        controller.onDurablePosition = { _, position, _ in reported.append(position) }
        controller.seek(to: 60)
        engine.currentTime = 0
        reported = []
        controller.pause()
        #expect(controller.itemTime == 60)
        #expect(reported == [60])
    }

    // MARK: - A cue is not listening

    /// Opening the app cues the last thing played, a little back from where it
    /// was left. The player's periodic observer fires as the item loads, and
    /// that reported the cue's place as the listener's: every launch moved a
    /// book back five seconds on the server, and a finished episode cued at
    /// 0:00 was written back as unplayed (iPhone, 2026-12-26, §3.106).
    @Test("An item that was only cued reports no position")
    func cueReportsNothing() async throws {
        let (controller, engine, _) = make()
        var reported: [TimeInterval] = []
        controller.onDurablePosition = { _, position, _ in reported.append(position) }

        await controller.play(track("a"), startAt: 90, beginPaused: true)
        engine.delegate?.engineDurableTick(engine)
        controller.pause()
        #expect(reported.isEmpty, "a cue was reported as a place the listener reached")

        controller.stop()
        #expect(reported.isEmpty, "putting a cued item away reported its place")
    }

    // MARK: - What a car has already been answered

    /// §3.107. A car's play launched the app; the driver paused with the
    /// wheel and then opened QuietCast on the car's screen, which is the
    /// car's scene connecting for the first time in that process: the book
    /// started again. Playing or pausing in a car is the listener having
    /// taken over there.
    @Test("Playing or pausing in a car is remembered as the car having had its turn")
    func transportInACarIsRemembered() async throws {
        let (controller, engine, session) = make()
        #expect(!controller.carHasHadItsResume())

        // On the phone's own speaker: nothing to do with a car.
        await controller.play(track("a"), startAt: 0)
        controller.pause()
        #expect(!controller.carHasHadItsResume(), "a pause at home was counted against the car")

        session.isInCar = true
        session.handle?(.routeChanged(deviceLost: false))
        controller.resume()
        try #require(await waitFor { engine.rate > 0 })
        controller.pause()
        #expect(controller.carHasHadItsResume(), "the driver's own pause was forgotten")

        // An hour on it is another journey as far as anyone can tell.
        #expect(!controller.carHasHadItsResume(now: Date().addingTimeInterval(61 * 60)))

        // And a car that is seen to leave takes it with it.
        session.isInCar = false
        session.handle?(.routeChanged(deviceLost: true))
        #expect(!controller.carHasHadItsResume(), "the next car inherits the last one's answer")
    }

    @Test("A cue in a car is not the listener taking over, and the car's own answer is")
    func cueInACarIsNotRemembered() async throws {
        let (controller, _, session) = make()
        session.isInCar = true

        await controller.play(track("a"), startAt: 90, beginPaused: true)
        #expect(!controller.carHasHadItsResume(), "opening the app spent the car's turn")

        controller.carWasAnswered()
        #expect(controller.carHasHadItsResume())
    }

    // MARK: - A play the system refuses

    /// iPhone, 2026-12-26 (§3.107). A server came back half a minute after a
    /// car's play had given up on it, in a process with no window. iOS refused
    /// the audio session ("Audio session failed: 560557684"), the rate was set
    /// anyway, nothing sounded, and the player said it was playing: five
    /// minutes later a resume was declined as "already playing" over silence.
    @Test("A play the system will not let sound is left paused, and reports nothing")
    func refusedPlayIsLeftPaused() async throws {
        let (controller, engine, session) = make()
        session.refuses = true
        var reported: [TimeInterval] = []
        controller.onDurablePosition = { _, position, _ in reported.append(position) }

        await controller.play(track("a"), startAt: 90)

        #expect(controller.item != nil, "what was asked for is not there for the next press")
        #expect(!controller.isPlaying, "the player says it is playing without an audio session")
        #expect(controller.status == .paused)
        #expect(engine.rate == 0, "a rate was set on a player the system will not let sound")
        engine.delegate?.engineDurableTick(engine)
        #expect(reported.isEmpty, "a place nobody listened to was reported")

        // The next press, in a moment when the system allows it, plays.
        session.refuses = false
        controller.resume()
        try #require(await waitFor { engine.rate > 0 }, "the next press did not start it")
        #expect(controller.isPlaying)
    }

    @Test("Play on a cued item the system will not let sound goes back to paused")
    func refusedResumeGoesBackToPaused() async throws {
        let (controller, engine, session) = make()
        var reported: [TimeInterval] = []
        controller.onDurablePosition = { _, position, _ in reported.append(position) }
        await controller.play(track("a"), startAt: 90, beginPaused: true)
        session.refuses = true
        let asked = session.activations

        controller.resume()
        try #require(await waitFor { session.activations > asked }, "the session was never asked for")
        try #require(await waitFor { !controller.isPlaying }, "the player says it is playing without an audio session")

        #expect(controller.status == .paused)
        #expect(engine.rate == 0)
        engine.delegate?.engineDurableTick(engine)
        #expect(reported.isEmpty, "a place nobody listened to was reported")
    }

    @Test("A cued item reports its place once it has been played")
    func playedCueReports() async throws {
        let (controller, engine, _) = make()
        var reported: [TimeInterval] = []
        controller.onDurablePosition = { _, position, _ in reported.append(position) }

        await controller.play(track("a"), startAt: 90, beginPaused: true)
        controller.resume()
        try #require(await waitFor { engine.rate > 0 }, "the cued item never started")
        engine.delegate?.engineDurableTick(engine)
        #expect(reported == [90])
    }

    /// Moving a cued item is the listener choosing a place, and that is kept.
    @Test("A scrub on a cued item is reported")
    func scrubbedCueReports() async throws {
        let (controller, engine, _) = make()
        var reported: [TimeInterval] = []
        controller.onDurablePosition = { _, position, _ in reported.append(position) }

        await controller.play(track("a"), startAt: 90, beginPaused: true)
        controller.seek(to: 120)
        #expect(reported == [120])
        engine.delegate?.engineDurableTick(engine)
        #expect(reported.allSatisfy { $0 == 120 })
    }

    /// §3.108. The app cues the last book from the phone's own record before
    /// any server has answered; the server's newer place, from another
    /// device, arrives a moment later and the cue has to follow it. Without
    /// being listened to: it reports nothing and is still a cue.
    @Test("A cue moves to a newer place without reporting it, and stays a cue")
    func cueMoves() async throws {
        let (controller, _, _) = make()
        var reported: [TimeInterval] = []
        controller.onDurablePosition = { _, position, _ in reported.append(position) }

        await controller.play(track("a"), startAt: 90, beginPaused: true)
        controller.moveCue(to: 150)
        #expect(controller.itemTime == 150, "the cue stayed at \(controller.itemTime)")
        #expect(controller.isOnlyCued, "moving a cue was taken for listening")
        #expect(controller.status == .paused)
        #expect(reported.isEmpty, "a place nobody listened to was reported")
    }

    /// The other side of it: what is playing is never moved by what a server
    /// says. What the listener paused is, since §3.109 (it was not, in
    /// §3.108): it reports nothing, starts nothing, and is a cue from then
    /// on, so the place it was given is not reported as one listened to.
    @Test("What is playing is not moved; what the listener paused is, and stays paused")
    func whatIsPlayingIsNotMoved() async throws {
        let (controller, engine, _) = make()
        await controller.play(track("a"), startAt: 90)
        controller.moveCue(to: 150)
        #expect(controller.itemTime == 90, "what was playing jumped to \(controller.itemTime)")

        controller.pause()
        var reported = 0
        controller.onDurablePosition = { _, _, _ in reported += 1 }
        // Not while a seek is on its way: the place is not settled (§3.103).
        if !engine.pendingSeeks.isEmpty {
            controller.moveCue(to: 150)
            #expect(controller.itemTime == 90, "moved part way through a seek")
            engine.pendingSeeks.forEach { $0.complete() }
        }
        controller.moveCue(to: 150)
        #expect(controller.itemTime == 150, "what the listener paused stayed at \(controller.itemTime)")
        #expect(controller.status == .paused && !controller.isPlaying)
        #expect(controller.isOnlyCued)
        #expect(reported == 0, "a place taken from the server was reported back to it")
        controller.stop()
        #expect(reported == 0, "the place it was given was reported as the player moved on")
    }

    /// §3.108: a car's Pause, to a process with no window, was the last thing
    /// it did before iOS suspended it, eight seconds ahead of the push.
    @Test("A pause is announced, after its position, and a cue's is not")
    func pauseIsAnnounced() async throws {
        let (controller, _, _) = make()
        var events: [String] = []
        controller.onDurablePosition = { _, _, _ in events.append("position") }
        controller.onPaused = { _ in events.append("paused") }

        await controller.play(track("a"), startAt: 90, beginPaused: true)
        controller.pause()
        #expect(events.isEmpty, "a cue, which has nothing to send, announced a pause")

        await controller.play(track("a"), startAt: 90)
        events = []
        controller.pause()
        #expect(events.suffix(2) == ["position", "paused"], "got \(events)")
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
