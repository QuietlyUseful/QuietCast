import Foundation
import Testing
@testable import QuietCastCore

/// A book with some of its files downloaded, played (state-of-the-app §3.91).
///
/// §3.90 made such a book resolve from disk, as only the parts that are there.
/// The player then took that answer even with the server reachable, and
/// treated the end of the last downloaded file as the end of the book: marked
/// finished, pushed as finished, a hole rolled across in silence, and a resume
/// position past the downloaded audio clamped back onto it.
@Suite("A part-downloaded book in the player", .serialized)
@MainActor
struct PartDownloadedPlaybackTests {
    typealias FakeEngine = AudioEnginePortTests.FakeEngine

    private let server = UUID()
    private var bookID: MediaID { MediaID(serverID: server, kind: .audiobook, remoteID: "book") }
    private var entry: MediaEntry { MediaEntry(id: bookID, role: .book, title: "Book") }

    private func make() -> (PlaybackController, FakeEngine) {
        let engine = FakeEngine()
        let controller = PlaybackController(
            engine: engine,
            session: AudioEnginePortTests.FakeSession(),
            nowPlaying: AudioEnginePortTests.SilentNowPlaying(),
            remoteCommands: { _ in AudioEnginePortTests.FakeRemoteCommands() }
        )
        return (controller, engine)
    }

    /// Four files of 100 seconds; `present` are on disk, the rest streamed
    /// (`streamed: true`) or left out, as `DownloadManager.offlineItem` does.
    private func book(present: [Int], streamed: Bool) -> PlaybackItem {
        let parts: [Timeline.Part] = (0..<4).compactMap { index in
            let local = present.contains(index)
            guard local || streamed else { return nil }
            let source: SourceRef = local
                ? .local(URL(fileURLWithPath: "/tmp/part-\(index).mp3"))
                : .remote(URL(string: "https://books.example.test/part-\(index).mp3")!)
            return Timeline.Part(index: index, startOffset: TimeInterval(index) * 100, duration: 100, source: source)
        }
        var item = PlaybackItem(id: bookID, title: "Book", timeline: Timeline(parts: parts))
        if !streamed, present.count < 4 { item.wholeDuration = 400 }
        return item
    }

    private func waitFor(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<600 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    struct Unreachable: Error {}

    @Test("With the server answering, a part-downloaded book plays whole")
    func serverAnswersWithEveryPart() async throws {
        let (controller, _) = make()
        controller.resolveOffline = { [self] _ in book(present: [0, 1], streamed: false) }
        controller.resolveItem = { [self] _ in book(present: [0, 1], streamed: true) }

        await controller.play(entries: [entry], startingAt: 0, startAt: 0)

        let item = try #require(controller.item)
        #expect(item.timeline.parts.count == 4, "the book was played as only its downloaded files")
        #expect(!item.isMissingAudio)
        #expect(controller.duration == 400)
    }

    @Test("The end of the last downloaded file is not the end of the book")
    func missingEndIsNotAFinish() async throws {
        let (controller, engine) = make()
        controller.resolveOffline = { [self] _ in book(present: [0, 1], streamed: false) }
        controller.resolveItem = { _ in throw Unreachable() }
        var positions: [(TimeInterval, TimeInterval)] = []
        var completed = 0
        controller.onDurablePosition = { _, position, duration in positions.append((position, duration)) }
        controller.onItemCompleted = { _ in completed += 1 }

        await controller.play(entries: [entry], startingAt: 0, startAt: 0)
        #expect(controller.duration == 400, "the book's length is the whole book's")
        try #require(engine.queue.count == 2)

        // File 0 ends and file 1 takes over; then file 1 ends, and nothing follows.
        controller.engine(engine, itemEnded: engine.queue[0])
        engine.advance()
        try #require(engine.queue.count == 1)
        controller.engine(engine, itemEnded: engine.queue[0])

        #expect(await waitFor { controller.status.isFailed }, "it neither stopped nor said why")
        #expect(completed == 0, "a book that ran out of downloaded audio was counted as played through")
        #expect(positions.allSatisfy { $0.1 == 400 })
        #expect(positions.allSatisfy { $0.0 <= 200 }, "a position past the audio was reported")
        #expect(positions.last?.0 == 200, "where the audio ran out is where the listener is")
    }

    @Test("Nothing is queued across a hole, and the server fills it when it answers")
    func holeIsNotRolledAcross() async throws {
        let (controller, engine) = make()
        var reachable = false
        controller.resolveOffline = { [self] _ in book(present: [0, 1, 3], streamed: false) }
        controller.resolveItem = { [self] _ in
            guard reachable else { throw Unreachable() }
            return book(present: [0, 1, 3], streamed: true)
        }

        await controller.play(entries: [entry], startingAt: 0, startAt: 150)
        #expect(engine.urls == ["part-1.mp3"], "the file after the hole was queued behind the one before it")

        reachable = true
        controller.engine(engine, itemEnded: engine.queue[0])

        #expect(await waitFor { controller.item?.isMissingAudio == false }, "the server was not asked again")
        #expect(engine.urls.first == "part-2.mp3", "playback did not carry on into the missing part")
        #expect(controller.itemTime == 200)
        #expect(controller.status == .playing)
    }

    @Test("A book is not started where it has no audio")
    func startInsideTheMissingPartIsRefused() async throws {
        let (controller, engine) = make()
        controller.resolveOffline = { [self] _ in book(present: [0, 1], streamed: false) }
        controller.resolveItem = { _ in throw Unreachable() }
        var reported = 0
        controller.onDurablePosition = { _, _, _ in reported += 1 }

        await controller.play(entries: [entry], startingAt: 0, startAt: 320)

        #expect(controller.status.isFailed)
        #expect(controller.item == nil, "the book was loaded at a position it has no audio for")
        #expect(engine.queue.isEmpty)
        #expect(reported == 0, "a clamped position would have been written over the real one")
    }

    @Test("Files that finish downloading join the item that is playing")
    func newlyDownloadedPartsAreAdopted() async throws {
        let (controller, engine) = make()
        controller.resolveOffline = { [self] _ in book(present: [0], streamed: false) }
        controller.resolveItem = { _ in throw Unreachable() }

        await controller.play(entries: [entry], startingAt: 0, startAt: 0)
        #expect(engine.urls == ["part-0.mp3"])

        controller.adoptDownloadedParts(from: book(present: [0, 1], streamed: false))

        #expect(controller.item?.timeline.parts.count == 2)
        #expect(engine.urls == ["part-0.mp3", "part-1.mp3"], "the new file was not queued behind the one playing")
    }
}

@Suite("A part-downloaded book from disk")
@MainActor
struct PartDownloadedItemTests {
    @Test("An item built from some of a book's files says how long the whole book is")
    func offlineItemCarriesTheWholeDuration() async throws {
        let root = URL.temporaryDirectory.appending(path: "quietcast-part-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book")
        var parts = (0..<4).map {
            DownloadPart(index: $0, startOffset: TimeInterval($0) * 100, duration: 100, fileName: "part-\($0).mp3")
        }
        for index in [0, 1] {
            parts[index].state = .completed
            parts[index].downloadedBytes = 4_096
        }
        await store.save(DownloadManifest(id: id, title: "Book", parts: parts))
        let folder = store.directory(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in [0, 1] {
            try Data(repeating: 7, count: 4_096).write(to: folder.appending(path: "part-\(index).mp3"))
        }
        let manager = DownloadManager(store: store, sessionIdentifier: "quietcast.tests.part.\(UUID().uuidString)")
        await manager.refresh()

        let item = try #require(await manager.offlineItem(for: id))
        #expect(item.timeline.duration == 200)
        #expect(item.wholeDuration == 400)
        #expect(item.resolvedDuration == 400, "the book ends where its last downloaded file does")
    }
}

/// Next and Previous on a book (§3.91). Next with nothing queued sought to the
/// book's end, which marks it finished; Previous sought to zero. A headset,
/// Android's notification and the Siri intents all reach both.
@Suite("Next and Previous on spoken word", .serialized)
@MainActor
struct SpokenWordSkipTests {
    private let server = UUID()

    private func playing(chapters: [Chapter], at start: TimeInterval) async -> (PlaybackController, [TimeInterval]) {
        let controller = PlaybackController(
            engine: AudioEnginePortTests.FakeEngine(),
            session: AudioEnginePortTests.FakeSession(),
            nowPlaying: AudioEnginePortTests.SilentNowPlaying(),
            remoteCommands: { _ in AudioEnginePortTests.FakeRemoteCommands() }
        )
        let id = MediaID(serverID: server, kind: .audiobook, remoteID: "book")
        let item = PlaybackItem(
            id: id,
            title: "Book",
            timeline: .single(duration: 40_000, source: .remote(URL(string: "https://books.example.test/book.m4b")!)),
            chapters: chapters
        )
        controller.resolveItem = { _ in item }
        await controller.play(entries: [MediaEntry(id: id, role: .book, title: "Book")], startingAt: 0, startAt: start)
        return (controller, [])
    }

    private func chapters() -> [Chapter] {
        (0..<4).map { Chapter(id: $0, title: "Chapter \($0 + 1)", start: TimeInterval($0) * 10_000, end: TimeInterval($0 + 1) * 10_000) }
    }

    @Test("Next on a book goes to the next chapter, not to the end")
    func nextIsTheNextChapter() async {
        let (controller, _) = await playing(chapters: chapters(), at: 12_000)
        await controller.next()
        #expect(controller.itemTime == 20_000)
        #expect(controller.status == .playing)
    }

    @Test("Next on a book with no chapters skips forward, and never finishes it")
    func nextWithoutChaptersSkips() async {
        let (controller, _) = await playing(chapters: [], at: 12_000)
        var finished = false
        controller.onDurablePosition = { _, position, duration in if position >= duration - 60 { finished = true } }
        await controller.next()
        #expect(controller.itemTime > 12_000 && controller.itemTime < 12_200)
        #expect(!finished, "Next sent the book to its end, which marks it finished")
    }

    @Test("Previous on a book goes to the chapter's start, not to zero")
    func previousIsTheChapterStart() async {
        let (controller, _) = await playing(chapters: chapters(), at: 12_000)
        await controller.previous()
        #expect(controller.itemTime == 10_000)
    }

    @Test("Previous on a book with no chapters skips back, and never restarts it")
    func previousWithoutChaptersSkips() async {
        let (controller, _) = await playing(chapters: [], at: 12_000)
        await controller.previous()
        #expect(controller.itemTime < 12_000 && controller.itemTime > 11_800)
    }
}

/// The audio service restarting under the app (§3.91): nothing observed it,
/// so the app went on saying "playing" over a player holding nothing.
@Suite("Media services reset", .serialized)
@MainActor
struct MediaServicesResetTests {
    @Test("The current part is loaded again and playback carries on")
    func reloadsAndResumes() async throws {
        let engine = AudioEnginePortTests.FakeEngine()
        let session = AudioEnginePortTests.FakeSession()
        let controller = PlaybackController(
            engine: engine,
            session: session,
            nowPlaying: AudioEnginePortTests.SilentNowPlaying(),
            remoteCommands: { _ in AudioEnginePortTests.FakeRemoteCommands() }
        )
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book")
        let item = PlaybackItem(
            id: id, title: "Book",
            timeline: .single(duration: 4_000, source: .remote(URL(string: "https://books.example.test/book.m4b")!))
        )
        controller.resolveItem = { _ in item }
        await controller.play(entries: [MediaEntry(id: id, role: .book, title: "Book")], startingAt: 0, startAt: 1_200)
        let before = try #require(engine.queue.first)
        let activations = session.activations

        session.handle?(.mediaServicesReset)

        for _ in 0..<100 where session.activations == activations { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(engine.queue.first !== before, "the orphaned file was kept")
        #expect(engine.pendingSeeks.last?.seconds == 1_200, "the listener's place was not kept")
        #expect(session.activations == activations + 1, "the session was not taken again")
        #expect(controller.status == .playing)
    }
}

@Suite("Finishing a download that was begun")
@MainActor
struct BegunDownloadAdmissionTests {
    @Test("The Pro question is asked of a new download and not of one already begun")
    func begunIsNotAsked() async throws {
        let root = URL.temporaryDirectory.appending(path: "quietcast-begun-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let begun = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "begun")
        var parts = (0..<2).map {
            DownloadPart(index: $0, startOffset: TimeInterval($0) * 100, duration: 100, fileName: "part-\($0).mp3")
        }
        parts[1].state = .failed(reason: "The network connection was lost.")
        await store.save(DownloadManifest(id: begun, title: "Begun", parts: parts))
        let downloads = DownloadManager(store: store, sessionIdentifier: "quietcast.tests.begun.\(UUID().uuidString)")
        await downloads.refresh()
        downloads.admits = { _ in false }

        func toggle(_ id: MediaID) async -> DownloadRequestOutcome {
            let entry = MediaEntry(id: id, role: .book, title: "Book")
            return await downloads.toggle(entry, children: { [] }) { _ in
                PlaybackItem(id: id, title: "Book", timeline: .single(duration: 200, source: .remote(URL(string: "https://books.example.test/b")!)))
            }
        }

        #expect(await toggle(begun) != .needsPro, "finishing a download already begun was put behind the paywall")
        #expect(await toggle(MediaID(serverID: begun.serverID, kind: .audiobook, remoteID: "new")) == .needsPro)
    }
}
