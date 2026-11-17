import AVFoundation
import Foundation
import Testing
@testable import QuietCastCore

/// Track boundaries driven by **real audio, a real `AVQueuePlayer` and a real
/// clock** — no posted notifications, no simulated advance.
///
/// `PlaybackControllerTests` covers the same boundary by posting
/// `didPlayToEndTimeNotification` by hand, which pins down the logic but
/// necessarily decides for itself when `AVQueuePlayer` swaps `currentItem`.
/// That ordering *is* the bug: the screen froze one track behind the audio on a
/// real phone because the controller read `player.currentItem` at a moment
/// nothing guarantees it has been swapped. A test that chooses the ordering
/// cannot show whether the real one is survivable.
///
/// So these play three short files end to end and let AVFoundation post its own
/// notifications on its own schedule. This is the closest thing to the walk the
/// report came from that fits in a test.
@Suite("Playback boundaries, live")
@MainActor
struct PlaybackBoundaryLiveTests {

    private final class SilentSession: AudioSessionControlling, @unchecked Sendable {
        func activate(forSpokenWord: Bool) throws {}
        func deactivate() throws {}
    }

    private final class SilentNowPlaying: NowPlayingPresenting, @unchecked Sendable {
        @MainActor func update(item: PlaybackItem, itemTime: TimeInterval, duration: TimeInterval, rate: Double) {}
        @MainActor func clear() {}
    }

    private let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-000000000002")!

    /// These play a tone through the simulator, which plays it through the
    /// Mac's speakers; one run did, into a meeting (19 Oct 2026).
    @Test("A test run's player is muted, so the suite makes no sound")
    func playsMuted() {
        let controller = PlaybackController(session: SilentSession(), nowPlaying: SilentNowPlaying())
        #expect(controller.player.isMuted)
        #expect(controller.player.volume == 1, "volume belongs to the sleep fade")
    }

    private func makeTracks(count: Int, seconds: Double) throws -> (URL, [URL]) {
        let made = try TestAudio.makeFiles(count: count, seconds: seconds)
        return (made.directory, made.urls)
    }

    /// Waits until `condition` holds, or gives up. Polls rather than sleeping a
    /// fixed span so a fast machine is not made to wait for a slow one.
    private func waitUntil(
        _ label: String,
        timeout: Duration = .seconds(20),
        _ condition: () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("timed out waiting for \(label)")
        return false
    }

    /// Three short tracks, played straight through.
    ///
    /// The reported symptom was that the third one never arrived on screen:
    /// "the UI doesn't update and therefore gets stuck when trying to play
    /// track 3". So track 3 is what this waits for, and it waits for it from
    /// the controller's own published state — the thing the screen, the lock
    /// screen and CarPlay all read.
    @Test("An album plays through its boundaries with the UI following the audio", .timeLimit(.minutes(1)))
    func playsThroughRealBoundaries() async throws {
        let (directory, urls) = try makeTracks(count: 3, seconds: 0.7)
        defer { try? FileManager.default.removeItem(at: directory) }

        let controller = PlaybackController(session: SilentSession(), nowPlaying: SilentNowPlaying())
        // **`number` is annotated, and has to be.** It is also passed to
        // `ordinal:`, which takes an `Int?` — enough for the type checker to
        // infer the closure's parameter as `Int?`, so `"tr-\(number)"`
        // interpolates the *optional* and every id here reads `tr-Optional(1)`.
        // Self-consistent in this file, because the resolver below echoes
        // `entry.id` back — which is exactly why it survived; the same shape in
        // `PlaybackControllerTests` silently matched nothing.
        let entries = (1...3).map { (number: Int) in
            MediaEntry(
                id: MediaID(serverID: server, kind: .music, remoteID: "tr-\(number)"),
                role: .track,
                title: "Track \(number)",
                artwork: .remote(MediaID(serverID: server, kind: .music, remoteID: "al-1")),
                ordinal: number
            )
        }
        controller.resolveItem = { entry in
            let number = entry.ordinal ?? 1
            return PlaybackItem(
                id: entry.id,
                title: "Track \(number)",
                duration: 0.7,
                timeline: .single(duration: 0.7, source: .local(urls[number - 1]))
            )
        }

        await controller.play(entries: entries, startingAt: 0)
        #expect(controller.item?.title == "Track 1")

        let reachedTwo = await waitUntil("track 2") { controller.item?.title == "Track 2" }
        #expect(reachedTwo)

        // The boundary the report died on.
        let reachedThree = await waitUntil("track 3") { controller.item?.title == "Track 3" }
        #expect(reachedThree)

        #expect(
            controller.playingPlayerItem === controller.player.currentItem,
            "the controller has to be following the file the player is actually on"
        )
        // Position must be moving through track 3, not pinned at track 2's
        // length — the pinning that `TimelineCursor`'s clamp produces when the
        // cursor is left behind on the previous track is exactly what the
        // TestFlight screenshot showed, at 0:48 of a 0:48 track.
        let advanced = await waitUntil("track 3 to make progress") { controller.itemTime > 0.1 }
        #expect(advanced)

        controller.stop()
    }

    /// The audibility check fires, and does not cry wolf over working audio.
    ///
    /// This exists because the check is instrumentation, and instrumentation
    /// has a failure mode that is invisible until the moment it is needed: a
    /// diagnostic that never runs, or that reports `SILENT` over perfectly good
    /// playback, is worse than none — the first wastes the report it was added
    /// for, the second buries the real thing under noise.
    ///
    /// Real audio through a real `AVQueuePlayer`, because that is the only way
    /// `timeControlStatus` and the player's clock mean anything. A five-second
    /// file so the two-second check lands while it is still playing.
    @Test("The audibility check runs, and calls real playback audible", .timeLimit(.minutes(1)))
    func audibilityCheckRunsAndPassesOnRealAudio() async throws {
        let (directory, urls) = try makeTracks(count: 1, seconds: 5)
        defer { try? FileManager.default.removeItem(at: directory) }

        let controller = PlaybackController(session: SilentSession(), nowPlaying: SilentNowPlaying())
        let entry = MediaEntry(
            id: MediaID(serverID: server, kind: .music, remoteID: "tr-1"),
            role: .track,
            title: "Track 1",
            ordinal: 1
        )
        controller.resolveItem = { _ in
            PlaybackItem(
                id: entry.id,
                title: "Track 1",
                duration: 5,
                timeline: .single(duration: 5, source: .local(urls[0]))
            )
        }

        await controller.play(entries: [entry], startingAt: 0)

        let reported = await waitUntil("the audibility check to report") {
            controller.lastAudibility != nil
        }
        #expect(reported, "the check must actually run — a diagnostic that never fires buys nothing")
        #expect(controller.lastAudibility?.context == "play")
        #expect(
            controller.lastAudibility?.audible == true,
            "audio that is genuinely playing must not be logged as SILENT"
        )

        controller.stop()
    }

    /// The watchdog, and the line it must not cross.
    ///
    /// `reconcileCurrentItem` exists because the end-of-item notification was a
    /// single point of failure and has already failed in the field once. But a
    /// file the player **discards** produces the same observable change as one
    /// that finishes — `AVQueuePlayer` drops an item it cannot load and moves
    /// on by itself — and taking that for a boundary would scrobble a track
    /// that never played a frame and skip silently past it.
    ///
    /// This lives here rather than in `PlaybackControllerTests` because it
    /// needs a real file reaching a real end: with synthetic URLs the
    /// distinction it is testing does not exist.
    @Test("A file the player could not load is not mistaken for one that finished", .timeLimit(.minutes(1)))
    func aDiscardedFileIsNotABoundary() async throws {
        let (directory, urls) = try makeTracks(count: 2, seconds: 0.6)
        defer { try? FileManager.default.removeItem(at: directory) }

        let controller = PlaybackController(session: SilentSession(), nowPlaying: SilentNowPlaying())
        let entries = (1...3).map { (number: Int) in
            MediaEntry(
                id: MediaID(serverID: server, kind: .music, remoteID: "tr-\(number)"),
                role: .track,
                title: "Track \(number)",
                ordinal: number
            )
        }
        // Track 2's file does not exist. Track 1 and 3 are real.
        let missing = directory.appending(path: "gone.wav")
        controller.resolveItem = { entry in
            let number = entry.ordinal ?? 1
            let source: SourceRef = number == 2 ? .local(missing) : .local(urls[number == 1 ? 0 : 1])
            return PlaybackItem(
                id: entry.id,
                title: "Track \(number)",
                duration: 0.6,
                timeline: .single(duration: 0.6, source: source)
            )
        }

        var completed: [MediaID] = []
        controller.onItemCompleted = { completed.append($0) }

        await controller.play(entries: entries, startingAt: 0)
        // Long enough for track 1 to finish, track 2 to fail, and anything
        // spurious to have happened.
        try? await Task.sleep(for: .seconds(3))

        #expect(
            !completed.contains(where: { $0.remoteID == "tr-2" }),
            "a track that never played must never be scrobbled as completed"
        )
        #expect(
            controller.item?.title != "Track 3",
            "a file that would not load must not silently hand over the next one"
        )

        controller.stop()
    }

    /// The same run, checked for the duplicate the old preparation race left in
    /// the player's queue. Two copies of one track meant the player sounded it
    /// twice while the controller counted it once, and from then on the screen
    /// and the audio were describing different tracks.
    @Test("No track is ever queued twice while an album plays through", .timeLimit(.minutes(1)))
    func neverQueuesATrackTwice() async throws {
        let (directory, urls) = try makeTracks(count: 4, seconds: 0.6)
        defer { try? FileManager.default.removeItem(at: directory) }

        let controller = PlaybackController(session: SilentSession(), nowPlaying: SilentNowPlaying())
        let entries = (1...4).map { (number: Int) in
            MediaEntry(
                id: MediaID(serverID: server, kind: .music, remoteID: "tr-\(number)"),
                role: .track,
                title: "Track \(number)",
                ordinal: number
            )
        }
        controller.resolveItem = { entry in
            let number = entry.ordinal ?? 1
            return PlaybackItem(
                id: entry.id,
                title: "Track \(number)",
                duration: 0.6,
                timeline: .single(duration: 0.6, source: .local(urls[number - 1]))
            )
        }

        var seenTitles: [String] = []
        await controller.play(entries: entries, startingAt: 0)

        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if let title = controller.item?.title, seenTitles.last != title {
                seenTitles.append(title)
            }
            let queued = controller.player.items().compactMap { ($0.asset as? AVURLAsset)?.url }
            #expect(
                Set(queued).count == queued.count,
                "a file is queued twice: \(queued.map(\.lastPathComponent))"
            )
            if controller.item?.title == "Track 4" { break }
            try? await Task.sleep(for: .milliseconds(25))
        }

        #expect(
            seenTitles == ["Track 1", "Track 2", "Track 3", "Track 4"],
            "each track once, in order; got \(seenTitles)"
        )

        controller.stop()
    }

    /// A downloaded file that stops short of what it claims to hold.
    ///
    /// Reported as an album that "gets to the end of the track but won't move
    /// forward, saying there's still another minute left on it". A download
    /// task calls a transfer successful for any response that reached a clean
    /// end — a transcode that died half way, a connection the server closed
    /// tidily — and what lands is a short file with its container header
    /// intact. The header still declares the full length, so the scrubber
    /// shows the whole track and only the audio is missing.
    ///
    /// The part that cannot be faked: `AVPlayer` does **not** end such a file.
    /// It posts `failedToPlayToEndTime` ("Invalid sample cursor"), which the
    /// controller took for an unrecoverable failure — and a downloaded item
    /// built from a manifest has no fallback source, so playback stopped dead
    /// and the queue never moved. Measured against a real truncated `.m4a`
    /// through a real `AVQueuePlayer`, because the whole fault lives in which
    /// notification AVFoundation chooses.
    @Test("An album moves on from a downloaded file that runs out early", .timeLimit(.minutes(2)))
    func movesOnFromATruncatedDownload() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "quietcast-truncated-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Track 1 declares ten seconds and holds two of them; track 2 is whole.
        // Both are on disk with no fallback, which is what
        // `DownloadManager.offlineItem` builds.
        //
        // **The gap between the two numbers is what makes this test discriminate.**
        // The unfixed controller does eventually reach track 2 — it reports the
        // failure, leaves the player running, and `AVPlayer` keeps its clock
        // moving across audio that is not there until the declared end, then
        // posts a clean end-of-item. So "did it get to track 2" alone passes
        // either way. What the listener actually complained about is the wait,
        // so the wait is what is measured: eight seconds of nothing, here, and
        // a minute of it on the album this came from.
        let short = try await TestAudio.makeTruncatedM4A(
            seconds: 10, keepingAudio: 0.2, in: directory, named: "tr-1"
        )
        let whole = try await TestAudio.makeM4A(seconds: 10, in: directory, named: "tr-2")

        let controller = PlaybackController(session: SilentSession(), nowPlaying: SilentNowPlaying())
        let entries = (1...2).map { (number: Int) in
            MediaEntry(
                id: MediaID(serverID: server, kind: .music, remoteID: "tr-\(number)"),
                role: .track,
                title: "Track \(number)",
                ordinal: number
            )
        }
        controller.resolveItem = { entry in
            let number = entry.ordinal ?? 1
            return PlaybackItem(
                id: entry.id,
                title: "Track \(number)",
                duration: 10,
                timeline: .single(duration: 10, source: .local(number == 1 ? short : whole))
            )
        }

        var unplayable: [Int] = []
        controller.onPartUnplayable = { _, part in unplayable.append(part) }

        await controller.play(entries: entries, startingAt: 0)
        #expect(controller.item?.title == "Track 1")

        // Comfortably inside the ten seconds track 1 claims, and comfortably
        // outside the fraction of a second the fix needs.
        let reachedTwo = await waitUntil("track 2", timeout: .seconds(5)) {
            controller.item?.title == "Track 2"
        }
        #expect(reachedTwo, "the album must not sit out audio a file does not contain")

        // The broken file has to stop being offered, or every replay walks into
        // the same wall — and until now only the branch that *had* something to
        // fall back to said so.
        #expect(unplayable == [0], "the part that ran out must be reported unplayable")

        #expect(
            controller.status != .failed("This file couldn't be played."),
            "playback carried on, so nothing should be showing a failure"
        )

        controller.stop()
    }

    /// The same truncated file, on the path the report actually came from.
    ///
    /// An album played from the Library resolves through the server and then
    /// has its downloaded parts swapped in by `DownloadManager.localise`, which
    /// keeps the stream it replaced as the part's `fallback`. So when the
    /// downloaded file runs out, playback does not stop — it falls back to the
    /// stream and reloads at the listener's position. On a walk with no signal
    /// that stream will not open either, and *that* second failure is the dead
    /// end: an item that never loaded, no fallback left, and a player holding
    /// nothing. Position frozen where the audio gave out, minutes still showing
    /// on the track, and the album over.
    ///
    /// The unreachable URL here is deliberate and is the thing being tested,
    /// not a stand-in for audio: port 9 is discard, so it refuses at once
    /// rather than making the test wait out a network timeout.
    @Test("A downloaded file that runs out with no signal does not end the album", .timeLimit(.minutes(2)))
    func movesOnWhenTheFallbackStreamIsUnreachableToo() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "quietcast-truncated-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let short = try await TestAudio.makeTruncatedM4A(
            seconds: 10, keepingAudio: 0.2, in: directory, named: "tr-1"
        )
        let whole = try await TestAudio.makeM4A(seconds: 10, in: directory, named: "tr-2")
        let unreachable = URL(string: "http://127.0.0.1:9/stream")!

        let controller = PlaybackController(session: SilentSession(), nowPlaying: SilentNowPlaying())
        let entries = (1...2).map { (number: Int) in
            MediaEntry(
                id: MediaID(serverID: server, kind: .music, remoteID: "tr-\(number)"),
                role: .track,
                title: "Track \(number)",
                ordinal: number
            )
        }
        controller.resolveItem = { entry in
            let number = entry.ordinal ?? 1
            // Exactly the shape `localise` produces: local source, the stream
            // it replaced kept as the fallback.
            let timeline = Timeline(parts: [
                Timeline.Part(
                    index: 0,
                    startOffset: 0,
                    duration: 10,
                    source: .local(number == 1 ? short : whole),
                    fallback: number == 1 ? .remote(unreachable) : nil
                )
            ])
            return PlaybackItem(id: entry.id, title: "Track \(number)", duration: 10, timeline: timeline)
        }

        await controller.play(entries: entries, startingAt: 0)
        #expect(controller.item?.title == "Track 1")

        let reachedTwo = await waitUntil("track 2", timeout: .seconds(15)) {
            controller.item?.title == "Track 2"
        }
        #expect(reachedTwo, "a dead fallback must not leave the album stopped on a broken track")

        controller.stop()
    }

    /// Developer's report from CarPlay, 2026-09-27: skip forward "skipped
    /// backwards to begin with and then actually skipped forward by 30
    /// seconds". Two skips in quick succession: AVPlayer cancels the first
    /// seek and still calls its completion, which cleared `isSeeking` while the
    /// second was in flight, and the next tick wrote the old position back.
    /// Real file, real player: AVFoundation decides when the completions land.
    @Test("Two quick skips never show the position going backwards", .timeLimit(.minutes(1)))
    func quickSkipsNeverGoBackwards() async throws {
        let (directory, urls) = try makeTracks(count: 1, seconds: 60)
        defer { try? FileManager.default.removeItem(at: directory) }

        let controller = PlaybackController(session: SilentSession(), nowPlaying: SilentNowPlaying())
        let entry = MediaEntry(id: MediaID(serverID: server, kind: .podcast, remoteID: "ep", subID: "1"), role: .episode, title: "Episode")
        controller.resolveItem = { _ in
            PlaybackItem(id: entry.id, title: "Episode", duration: 60, timeline: .single(duration: 60, source: .local(urls[0])))
        }
        await controller.play(entries: [entry], startingAt: 0)
        #expect(await waitUntil("playing") { controller.isPlaying && controller.itemTime > 0.3 })

        controller.skip(by: 10)
        controller.skip(by: 10)
        let target = controller.itemTime
        #expect(target > 19, "the second skip steps on from the first")

        var lowest = target
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            lowest = min(lowest, controller.itemTime)
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(lowest > target - 1, "the position fell back to \(lowest) after skipping to \(target)")
    }
}
