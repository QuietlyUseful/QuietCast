import AVFoundation
import Foundation
import Testing
@testable import QuietCastCore

/// The Watch's two skip buttons, and the feed that keeps them current.
///
/// The Watch target does not link `QuietCastCore`, so it hard-coded 15 and 30 —
/// verbatim the bug `ListeningSettings` was written to fix, reintroduced in the
/// one place that could not see it. The fix carries the listener's own numbers
/// on `WatchNowPlayingPayload`, which is compiled into both targets, and shares
/// the glyph rule through `WatchSkip` rather than restating it.
@Suite("The Watch's skip intervals")
@MainActor
struct WatchSkipTests {

    private final class SilentSession: AudioSessionControlling, @unchecked Sendable {
        func activate(forSpokenWord: Bool) throws {}
        func deactivate() throws {}
    }

    private final class SilentNowPlaying: NowPlayingPresenting, @unchecked Sendable {
        @MainActor func update(item: PlaybackItem, itemTime: TimeInterval, duration: TimeInterval, rate: Double) {}
        @MainActor func clear() {}
    }

    private let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-000000000009")!

    // MARK: - The glyphs

    @Test("A skip button's glyph matches its own number")
    func glyphFollowsTheInterval() {
        #expect(WatchSkip.backSymbol(15) == "gobackward.15")
        #expect(WatchSkip.forwardSymbol(30) == "goforward.30")
        #expect(WatchSkip.backSymbol(10) == "gobackward.10")
        #expect(WatchSkip.forwardSymbol(90) == "goforward.90")
    }

    @Test("An interval SF Symbols has no glyph for falls back to the plain arrow")
    func unnumberedIntervalsFallBack() {
        // Not "gobackward.20", which renders as a missing-glyph box.
        #expect(WatchSkip.backSymbol(20) == "gobackward")
        #expect(WatchSkip.forwardSymbol(7) == "goforward")
    }

    @Test("ListeningSettings and the Watch share one rule, not two copies")
    func oneImplementation() {
        for seconds in [5.0, 10, 15, 20, 30, 45, 60, 75, 90, 120] {
            #expect(ListeningSettings.forwardSymbol(seconds) == WatchSkip.forwardSymbol(seconds))
            #expect(ListeningSettings.backSymbol(seconds) == WatchSkip.backSymbol(seconds))
        }
    }

    // MARK: - Surviving a mismatched pair of builds

    @Test("A payload from a build before these fields existed still decodes")
    func decodesAnOlderPayload() throws {
        // A Watch app and its phone app are installed and updated separately,
        // so either side can be the older one. Synthesised `Codable` would
        // reject this outright and blank the whole screen rather than show two
        // buttons with the previous defaults.
        let json = """
        {
          "title": "Dune",
          "itemTime": 120,
          "duration": 3600,
          "rate": 1,
          "updatedAt": 760000000
        }
        """.data(using: .utf8)!

        let payload = try JSONDecoder().decode(WatchNowPlayingPayload.self, from: json)

        #expect(payload.title == "Dune")
        #expect(payload.skipBackSeconds == WatchSkip.defaultBack)
        #expect(payload.skipForwardSeconds == WatchSkip.defaultForward)
    }

    @Test("A payload round-trips the listener's own intervals")
    func carriesChosenIntervals() throws {
        let payload = WatchNowPlayingPayload(
            title: "Dune",
            subtitle: nil,
            chapterTitle: nil,
            artworkJPEG: nil,
            itemTime: 120,
            duration: 3600,
            rate: 1,
            updatedAt: Date(timeIntervalSince1970: 760_000_000),
            skipBackSeconds: 10,
            skipForwardSeconds: 45
        )

        let decoded = try JSONDecoder().decode(
            WatchNowPlayingPayload.self,
            from: JSONEncoder().encode(payload)
        )

        #expect(decoded.skipBackSeconds == 10)
        #expect(decoded.skipForwardSeconds == 45)
        // Which is the whole point: the glyph is derived from the number that
        // travelled, so the button cannot say one thing and do another.
        #expect(WatchSkip.backSymbol(decoded.skipBackSeconds) == "gobackward.10")
        #expect(WatchSkip.forwardSymbol(decoded.skipForwardSeconds) == "goforward.45")
    }

    // MARK: - The feed that replaced the one-second poll

    /// **Pause and resume are the cases that matter here.** The old comment on
    /// the poll said it existed because "pause/resume fire neither of them" —
    /// meaning `onActiveItemChanged` and `onDurablePosition`, the two single-slot
    /// closures `AppServices` had already claimed. `observeNowPlaying` runs on
    /// exactly the set `updateNowPlaying()` publishes for, which includes both.
    @Test("Pause and resume reach an observer with no polling", .timeLimit(.minutes(1)))
    func publishesOnPauseAndResume() async throws {
        let made = try TestAudio.makeFiles(count: 1, seconds: 2)
        defer { try? FileManager.default.removeItem(at: made.directory) }

        let controller = PlaybackController(session: SilentSession(), nowPlaying: SilentNowPlaying())
        let entry = MediaEntry(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-1"),
            role: .book,
            title: "Dune"
        )
        controller.resolveItem = { _ in
            PlaybackItem(
                id: entry.id,
                title: "Dune",
                duration: 2,
                timeline: .single(duration: 2, source: .local(made.urls[0]))
            )
        }

        await controller.play(entries: [entry], startingAt: 0)

        var publishes = 0
        let token = controller.observeNowPlaying { publishes += 1 }

        controller.pause()
        #expect(publishes >= 1, "a pause has to reach the Watch without waiting for a tick")

        let afterPause = publishes
        controller.resume()
        #expect(publishes > afterPause, "and so does a resume")

        controller.removeNowPlayingObserver(token)
        let afterRemoval = publishes
        controller.pause()
        #expect(publishes == afterRemoval, "a withdrawn observer stops being called")

        controller.stop()
    }

    @Test("An observer can withdraw itself from inside its own callback")
    func selfRemovingObserverDoesNotTrap() async throws {
        let controller = PlaybackController(session: SilentSession(), nowPlaying: SilentNowPlaying())
        var token: UUID?
        var calls = 0

        // Mutating the dictionary while `updateNowPlaying` iterates it is the
        // crash this guards; the fan-out copies the values before calling them.
        token = controller.observeNowPlaying {
            calls += 1
            if let token { controller.removeNowPlayingObserver(token) }
        }
        #expect(token != nil)
        #expect(controller.nowPlayingObserverCount == 1)

        let made = try TestAudio.makeFiles(count: 1, seconds: 1)
        defer { try? FileManager.default.removeItem(at: made.directory) }
        let entry = MediaEntry(
            id: MediaID(serverID: server, kind: .audiobook, remoteID: "bk-2"),
            role: .book,
            title: "Dune"
        )
        controller.resolveItem = { _ in
            PlaybackItem(
                id: entry.id,
                title: "Dune",
                duration: 1,
                timeline: .single(duration: 1, source: .local(made.urls[0]))
            )
        }
        await controller.play(entries: [entry], startingAt: 0)

        #expect(calls >= 1)
        #expect(controller.nowPlayingObserverCount == 0)
        controller.stop()
    }
}
