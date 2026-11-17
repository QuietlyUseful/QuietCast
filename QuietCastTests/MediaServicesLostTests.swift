import Foundation
import Testing
@testable import QuietCastCore

/// §3.98, from the developer's phone on 2026-11-17: iOS restarted its audio
/// service under the app twice in an afternoon. The app deleted the part of a
/// downloaded book that was loaded at the time, and went on handing files to a
/// player that could no longer play anything.
@Suite("The audio service going away", .serialized)
@MainActor
struct MediaServicesLostTests {
    typealias FakeEngine = AudioEnginePortTests.FakeEngine
    typealias FakeSession = AudioEnginePortTests.FakeSession

    private func make() -> (PlaybackController, FakeEngine, FakeSession) {
        let engine = FakeEngine()
        let session = FakeSession()
        let controller = PlaybackController(
            engine: engine,
            session: session,
            nowPlaying: AudioEnginePortTests.SilentNowPlaying(),
            remoteCommands: { _ in AudioEnginePortTests.FakeRemoteCommands() }
        )
        return (controller, engine, session)
    }

    private func playDownloadedBook(_ controller: PlaybackController, at start: TimeInterval) async -> MediaID {
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book")
        let item = PlaybackItem(
            id: id, title: "Book",
            timeline: .single(duration: 4_000, source: .local(URL(fileURLWithPath: "/tmp/quietcast-test/part-21.mp3")))
        )
        controller.resolveItem = { _ in item }
        await controller.play(entries: [MediaEntry(id: id, role: .book, title: "Book")], startingAt: 0, startAt: start)
        return id
    }

    @Test("A reset makes the player again, once for one restart")
    func resetRebuildsOnce() async throws {
        let (controller, engine, session) = make()
        _ = await playDownloadedBook(controller, at: 1_200)

        // Three in 23 ms, as the phone posted them.
        session.handle?(.mediaServicesReset)
        session.handle?(.mediaServicesReset)
        session.handle?(.mediaServicesReset)

        #expect(engine.rebuilds == 1, "the player was made again \(engine.rebuilds) times")
        #expect(engine.queue.count >= 1, "nothing was loaded into the new player")
        #expect(engine.pendingSeeks.last?.seconds == 1_200, "the listener's place was not kept")
    }

    @Test("A reset with nothing loaded still makes the player again")
    func resetWithNothingLoaded() {
        // Held: the session's handler holds the controller weakly.
        let (controller, engine, session) = make()
        session.handle?(.mediaServicesReset)
        #expect(engine.rebuilds == 1, "the next thing played would have gone into the dead player")
        #expect(controller.item == nil)
    }

    @Test("A downloaded file is not blamed when the audio service goes")
    func lostServicesIsNotTheFilesFault() async throws {
        let (controller, engine, _) = make()
        _ = await playDownloadedBook(controller, at: 2_742)
        var condemned: [Int] = []
        controller.onPartUnplayable = { _, part in condemned.append(part) }

        controller.engineLostMediaServices(engine)

        #expect(condemned.isEmpty, "a good download was reported unplayable, which deletes it")
        #expect(engine.rebuilds == 1)
        #expect(controller.item?.timeline.parts[0].source.isLocal == true, "playback left the downloaded file")
        #expect(engine.pendingSeeks.last?.seconds == 2_742)
        #expect(controller.status != .failed("This file couldn't be played."))
    }

    @Test("A play the player does not take is answered with a new player")
    func deadPlayerIsReplaced() async throws {
        let (controller, engine, _) = make()
        _ = await playDownloadedBook(controller, at: 0)
        controller.pause()

        // The service went while the app was suspended and nothing said so.
        engine.isDead = true
        controller.resume()
        #expect(engine.rate == 0, "the stand-in is not dead")

        for _ in 0..<400 where engine.rebuilds == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(engine.rebuilds == 1, "nothing acted on a play that made no sound")
        for _ in 0..<100 where engine.rate == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(engine.rate > 0, "the new player was not set playing")
        #expect(controller.status == .playing)
    }
}

@Suite("A downloaded file that did not play")
@MainActor
struct UnplayableVerdictTests {
    private func fixture(
        fileBytes: Data?,
        expectedBytes: Int64?,
        completed: Bool = true
    ) async throws -> (DownloadManager, DownloadStore, MediaID, URL, URL) {
        let root = URL.temporaryDirectory.appending(path: "quietcast-verdict-\(UUID().uuidString)")
        let store = DownloadStore(rootDirectory: root)
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book")
        let part = DownloadPart(
            index: 0, startOffset: 0, duration: 1, fileName: "part-0.wav",
            state: completed ? .completed : .failed(reason: "This device couldn't play the downloaded file."),
            expectedBytes: expectedBytes, downloadedBytes: completed ? Int64(fileBytes?.count ?? 0) : 0
        )
        await store.save(DownloadManifest(id: id, title: "Book", parts: [part], completedAt: Date()))
        let url = store.fileURL(for: id, part: part)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let fileBytes { try fileBytes.write(to: url) }
        let downloads = DownloadManager(store: store, sessionIdentifier: "quietcast.tests.verdict.\(UUID().uuidString)")
        await downloads.refresh()
        return (downloads, store, id, url, root)
    }

    private func wav() throws -> Data {
        let (directory, urls) = try TestAudio.makeFiles(count: 1, seconds: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        return try Data(contentsOf: urls[0])
    }

    @Test("A whole, playable file is kept, and stays downloaded")
    func wholeFileIsKept() async throws {
        let audio = try wav()
        let (downloads, store, id, url, root) = try await fixture(fileBytes: audio, expectedBytes: Int64(audio.count))
        defer { try? FileManager.default.removeItem(at: root) }

        await downloads.markUnplayable(part: 0, of: id)

        #expect(FileManager.default.fileExists(atPath: url.path), "a good download was deleted because a play failed")
        let state = await store.manifest(for: id)?.parts[0].state
        #expect(state == .completed, "a good download was marked \(String(describing: state))")
    }

    @Test("A file shorter than the server said is deleted and marked failed")
    func shortFileIsCondemned() async throws {
        let audio = try wav()
        let (downloads, store, id, url, root) = try await fixture(
            fileBytes: audio.prefix(audio.count / 2), expectedBytes: Int64(audio.count)
        )
        defer { try? FileManager.default.removeItem(at: root) }

        await downloads.markUnplayable(part: 0, of: id)

        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(await store.manifest(for: id)?.parts[0].state.isFailed == true)
    }

    @Test("A file that is not audio at all is deleted and marked failed")
    func notAudioIsCondemned() async throws {
        let page = Data(String(repeating: "<html>Bad gateway</html>", count: 200).utf8)
        let (downloads, store, id, url, root) = try await fixture(fileBytes: page, expectedBytes: Int64(page.count))
        defer { try? FileManager.default.removeItem(at: root) }

        await downloads.markUnplayable(part: 0, of: id)

        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(await store.manifest(for: id)?.parts[0].state.isFailed == true)
    }

    @Test("Parts already deleted by the fault are put back in line, once")
    func condemnedPartsAreRepaired() async throws {
        let (downloads, store, id, _, root) = try await fixture(fileBytes: nil, expectedBytes: 71_315_240, completed: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = FileKeyValueStore(at: root.appending(path: "defaults.json"))
        #expect(await store.manifest(for: id)?.parts[0].retriesLater == false)

        await downloads.repairCondemnedParts(defaults: defaults)

        #expect(await store.manifest(for: id)?.parts[0].retriesLater == true, "the deleted part would never be fetched again")
        #expect(defaults.bool(forKey: DownloadManager.repairedCondemnedPartsKey))
    }
}

#if canImport(AVFoundation)
import AVFoundation

/// The same, through a real `AVQueuePlayer` and real files: what the suite
/// above cannot show is that the player made in place of the dead one is
/// wired as the first was, its ticks, its boundaries and its failures.
///
/// **What this does not do is kill the audio service**, which no test can:
/// the Simulator has none of its own (it uses the Mac's). That half is checked
/// on a phone, with Settings › Developer › Reset Media Services.
@Suite("A player made again, live", .serialized)
@MainActor
struct RebuiltPlayerLiveTests {
    private final class SilentSession: AudioSessionControlling, @unchecked Sendable {
        func activate(forSpokenWord: Bool) throws {}
        func deactivate() throws {}
    }

    private final class SilentNowPlaying: NowPlayingPresenting, @unchecked Sendable {
        @MainActor func update(item: PlaybackItem, itemTime: TimeInterval, duration: TimeInterval, rate: Double) {}
        @MainActor func clear() {}
    }

    private func waitUntil(_ label: String, timeout: Duration = .seconds(20), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("timed out waiting for \(label)")
        return false
    }

    @Test("Playback carries on in the new player, from the same place, and across the next boundary", .timeLimit(.minutes(1)))
    func carriesOnInANewPlayer() async throws {
        let made = try TestAudio.makeFiles(count: 2, seconds: 3)
        defer { try? FileManager.default.removeItem(at: made.directory) }
        let server = UUID()
        let controller = PlaybackController(session: SilentSession(), nowPlaying: SilentNowPlaying())
        let entries = (1...2).map { (number: Int) in
            MediaEntry(id: MediaID(serverID: server, kind: .music, remoteID: "tr-\(number)"), role: .track, title: "Track \(number)", ordinal: number)
        }
        controller.resolveItem = { entry in
            let number = entry.ordinal ?? 1
            return PlaybackItem(
                id: entry.id, title: "Track \(number)", duration: 3,
                timeline: .single(duration: 3, source: .local(made.urls[number - 1]))
            )
        }
        var condemned: [Int] = []
        controller.onPartUnplayable = { _, part in condemned.append(part) }

        await controller.play(entries: entries, startingAt: 0)
        #expect(await waitUntil("track 1 to be a second in") { controller.itemTime > 1 })
        let old = controller.player
        let place = controller.itemTime

        controller.engineLostMediaServices(controller.engine)

        #expect(controller.player !== old, "the dead player was kept")
        #expect(old.items().isEmpty, "the dead player was left holding the files")
        #expect(await waitUntil("the new player to play on") {
            controller.player.timeControlStatus == .playing && controller.itemTime > place + 0.3
        })
        #expect(controller.item?.title == "Track 1", "the listener's place was lost")
        #expect(await waitUntil("the boundary, seen by the new player's observers") { controller.item?.title == "Track 2" })
        #expect(await waitUntil("track 2 to play") { controller.itemTime > 0.5 && controller.status == .playing })
        #expect(condemned.isEmpty, "a file was reported unplayable")
        controller.stop()
    }
}
#endif
