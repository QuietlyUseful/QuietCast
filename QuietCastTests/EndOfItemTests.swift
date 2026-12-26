import Foundation
import Testing
@testable import QuietCastCore

/// The end of the last thing: it stops there, once, and stays there.
///
/// Real files through a real `AVQueuePlayer`: what the player says about
/// itself once its queue is empty is the whole question, and a fake says
/// whatever the test's author believed. state-of-the-app.md §3.100.
@Suite("The end of the last item", .serialized)
@MainActor
struct EndOfItemTests {
    private typealias Port = AudioEnginePortTests

    private final class SilentPresenter: NowPlayingPresenting, @unchecked Sendable {
        @MainActor func update(item: PlaybackItem, itemTime: TimeInterval, duration: TimeInterval, rate: Double) {}
        @MainActor func clear() {}
    }

    private func waitFor(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// A two-file book played to its real end.
    private func finishedBook() async throws -> (PlaybackController, () -> [TimeInterval], URL) {
        let (directory, urls) = try TestAudio.makeFiles(count: 2, seconds: 1.5)
        let controller = PlaybackController(session: Port.FakeSession(), nowPlaying: SilentPresenter())
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "bk")
        let item = PlaybackItem(id: id, title: "The Long Corridor", duration: 3, timeline: Timeline(parts: (0..<2).map {
            Timeline.Part(index: $0, startOffset: Double($0) * 1.5, duration: 1.5, source: .local(urls[$0]))
        }))
        var reported: [TimeInterval] = []
        var completions = 0
        controller.onDurablePosition = { _, position, _ in reported.append(position) }
        controller.onItemCompleted = { _ in completions += 1 }
        await controller.play(item, startAt: 0)
        #expect(await waitFor { completions == 1 }, "never reached the end")
        return (controller, { reported }, directory)
    }

    @Test("The end is reported as the end, and the player stays there")
    func staysAtTheEnd() async throws {
        let (controller, reported, directory) = try await finishedBook()
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        #expect(abs((reported().last ?? 0) - 3) < 0.01, "the end was reported as \(reported())")
        try await Task.sleep(for: .milliseconds(600))
        #expect(controller.status == .paused)
        #expect(controller.itemTime == 3)
    }

    /// An empty player's clock is not a place in the book.
    @Test("Pause at the end does not move the place back")
    func pauseAtTheEnd() async throws {
        let (controller, reported, directory) = try await finishedBook()
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        controller.pause()
        #expect(controller.itemTime == 3, "pause moved it to \(controller.itemTime)")
        #expect((reported().last ?? 0) > 2.9, "and recorded \(reported().last ?? -1)")
    }

    @Test("Skipping back from the end is heard")
    func skipBackFromTheEnd() async throws {
        let (controller, _, directory) = try await finishedBook()
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        controller.skip(by: -1)
        controller.resume()
        #expect(await waitFor { controller.itemTime > 2.2 && controller.itemTime < 2.9 }, "at \(controller.itemTime)")
        #expect(await waitFor { controller.status == .paused && controller.itemTime == 3 }, "\(controller.status) at \(controller.itemTime)")
    }

    @Test("Play at the end starts it again from the beginning")
    func playAtTheEnd() async throws {
        let (controller, _, directory) = try await finishedBook()
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        controller.resume()
        #expect(await waitFor { controller.status == .playing && controller.itemTime > 0.1 && controller.itemTime < 1.4 },
                "\(controller.status) at \(controller.itemTime)")
    }

    @Test("A finished book is not started over by a car's play")
    func remotePlayAtTheEnd() async throws {
        let (controller, reported, directory) = try await finishedBook()
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        #expect(controller.remotePlay())
        try await Task.sleep(for: .milliseconds(300))
        #expect(controller.status == .paused)
        #expect((reported().last ?? 0) > 2.9)
    }

    /// The developer's report of 2026-12-25: the end of a book went back and
    /// repeated.
    @Test("End of chapter on the last chapter leaves the book finished")
    func sleepAtTheEndOfTheBook() async throws {
        let (directory, urls) = try TestAudio.makeFiles(count: 1, seconds: 4)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = PlaybackController(session: Port.FakeSession(), nowPlaying: SilentPresenter())
        defer { controller.stop() }
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "bk")
        let item = PlaybackItem(id: id, title: "The Long Corridor", duration: 4,
                                timeline: .single(duration: 4, source: .local(urls[0])),
                                chapters: [Chapter(id: 0, title: "One", start: 0, end: 2), Chapter(id: 1, title: "Last", start: 2, end: 4)])
        var reported: [TimeInterval] = []
        controller.onDurablePosition = { _, position, _ in reported.append(position) }
        await controller.play(item, startAt: 2.2)
        controller.startSleepTimer(.endOfEpisode)
        #expect(await waitFor { controller.status == .paused })
        try await Task.sleep(for: .milliseconds(300))
        #expect(controller.itemTime == 4, "left at \(controller.itemTime)")
        #expect((reported.last ?? 0) > 3.9, "recorded \(reported)")
        #expect(controller.sleepTimer == nil)
    }

    @Test("A downloaded file is opened for precise seeking")
    func localFilesSeekPrecisely() throws {
        let (directory, urls) = try TestAudio.makeFiles(count: 1, seconds: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(PinnedStream.playerItem(for: urls[0]).asset.providesPreciseDurationAndTiming)
    }

    @Test("A place at the end of something not marked finished starts it over", arguments: [3600.0, 3599.5])
    func startsOverAtTheEnd(position: Double) {
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "bk")
        let progress = LocalProgress(id: id, position: position, duration: 3600, isFinished: false, updatedAt: Date())
        #expect(ResumePolicy.startPosition(for: progress, kind: .audiobook) == 0)
        let before = LocalProgress(id: id, position: 3540, duration: 3600, isFinished: false, updatedAt: Date())
        #expect(ResumePolicy.startPosition(for: before, kind: .audiobook) == 3540)
    }

    /// What happened to the developer on 21 December 2026: Repeat all, turned
    /// on for music, was still on in a book's queue of one, where no button
    /// shows it. The book was its own next item, and the end rolled back to
    /// the last place that had been saved. state-of-the-app.md §3.102.
    @Test("Repeat, left on from music, does not play a finished book again", arguments: [RepeatMode.all, .one])
    func repeatIsForMusic(mode: RepeatMode) async throws {
        let (directory, urls) = try TestAudio.makeFiles(count: 2, seconds: 1.5)
        let controller = PlaybackController(session: Port.FakeSession(), nowPlaying: SilentPresenter())
        defer { controller.stop(); try? FileManager.default.removeItem(at: directory) }
        let entry = MediaEntry(id: MediaID(serverID: UUID(), kind: .audiobook, remoteID: "bk"), role: .book, title: "The Long Corridor")
        controller.resolveItem = { (entry: MediaEntry) in
            PlaybackItem(id: entry.id, title: entry.title, duration: 3, timeline: Timeline(parts: (0..<2).map {
                Timeline.Part(index: $0, startOffset: Double($0) * 1.5, duration: 1.5, source: .local(urls[$0]))
            }))
        }
        controller.resolveStartPosition = { _ in 1 }
        var completions = 0
        controller.onItemCompleted = { _ in completions += 1 }
        controller.repeatMode = mode
        await controller.play(entries: [entry], startingAt: 0, startAt: 0)
        #expect(await waitFor { completions == 1 }, "never reached the end")
        try await Task.sleep(for: .milliseconds(800))
        #expect(controller.status == .paused, "it went on playing, at \(controller.itemTime)")
        #expect(controller.itemTime == 3)
        #expect(completions == 1)
        #expect(controller.repeatMode == mode, "the choice made for music is kept for music")
    }
}
