import Foundation
import MediaPlayer
import Testing
import UIKit
@testable import QuietCastCore

/// What reaches the lock screen and CarPlay when the item's cover is an opaque
/// server token rather than a URL.
///
/// `PlaybackController.filling(_:from:)` copies the *queue entry's* artwork onto
/// an offline item whose manifest never captured a cover, and a browse entry's
/// artwork is `.remote` by construction — so `.remote` is the normal case for a
/// downloaded track, not an exotic one.
@Suite("Now Playing artwork")
@MainActor
struct NowPlayingArtworkTests {

    private let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-00000000000C")!

    private func item(artwork: ArtworkRef) -> PlaybackItem {
        PlaybackItem(
            id: MediaID(serverID: server, kind: .music, remoteID: "tr-1"),
            title: "Brooklyn's Here",
            subtitle: "Broadway Cast",
            artwork: artwork,
            duration: 113,
            timeline: .single(
                duration: 113,
                source: .local(URL(fileURLWithPath: "/dev/null"))
            )
        )
    }

    /// Records what it was asked to resolve. Returns nothing, so no request is
    /// ever made — this is about whether the question gets asked at all.
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _asked: [ArtworkRef] = []
        var asked: [ArtworkRef] {
            lock.lock(); defer { lock.unlock() }
            return _asked
        }
        func record(_ reference: ArtworkRef) {
            lock.lock(); defer { lock.unlock() }
            _asked.append(reference)
        }
    }

    private func settle(_ presenter: NowPlayingPresenter) async {
        // The resolver is called from inside the artwork task, which is
        // unstructured by design so the rest of the Now Playing payload does not
        // wait on a network round trip. Waited for itself, not for 120ms:
        // the decode is off the main actor since 1.4, and a fixed wait that
        // was long enough for one hop is a flaky test with two.
        await presenter.artworkSettled()
        await Task.yield()
    }

    /// The phone's player shows the chapter: 22:46 of a 33-minute one. The
    /// car, beside it, showed 4:39:37 of a twelve-hour book (2026-10-04).
    /// Both come from one window now, `PlaybackItem.scrubWindow`.
    @Test("The lock screen and the car are given the chapter, not the whole book")
    func publishesTheChapter() {
        var book = item(artwork: .none)
        book.chapters = [
            Chapter(id: 0, title: "One", start: 0, end: 40),
            Chapter(id: 1, title: "Two", start: 40, end: 113)
        ]
        let presenter = NowPlayingPresenter()

        presenter.update(item: book, itemTime: 50, duration: 113, rate: 1)

        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        #expect(info?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double == 10)
        #expect(info?[MPMediaItemPropertyPlaybackDuration] as? Double == 73)
        #expect(info?[MPNowPlayingInfoPropertyChapterNumber] as? Int == 1)
        #expect(info?[MPNowPlayingInfoPropertyChapterCount] as? Int == 2)

        // And a track, with no chapters, is still the whole of itself.
        presenter.update(item: item(artwork: .none), itemTime: 50, duration: 113, rate: 1)
        let track = MPNowPlayingInfoCenter.default().nowPlayingInfo
        #expect(track?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double == 50)
        #expect(track?[MPMediaItemPropertyPlaybackDuration] as? Double == 113)
        #expect(track?[MPNowPlayingInfoPropertyChapterNumber] == nil)
        presenter.clear()
    }

    @Test("An opaque cover reference is resolved rather than given up on")
    func resolvesRemoteArtwork() async {
        // The bug: this case logged "left unresolved by the adapter" and
        // returned. Every track of a downloaded playlist carries it, so the lock
        // screen sat blank while the in-app player — which resolves `.remote`
        // through the server store — showed the cover perfectly.
        let presenter = NowPlayingPresenter()
        let recorder = Recorder()
        presenter.setArtworkResolver { reference in
            recorder.record(reference)
            return nil
        }

        let coverID = MediaID(serverID: server, kind: .music, remoteID: "cover-99")
        presenter.update(
            item: item(artwork: .remote(coverID)),
            itemTime: 100,
            duration: 113,
            rate: 1
        )
        await settle(presenter)

        // The first thing asked for is the item's own cover token. A second ask
        // follows — this resolver answers `nil`, which is a reference that cannot
        // be used, so the fallback to the track's own id applies for the same
        // reason a stale token does. Asserting the whole list here would pin the
        // fallback's existence to a test about resolution.
        #expect(recorder.asked.first == .remote(coverID))
        presenter.clear()
    }

    @Test("A reference that is already a URL needs no resolver")
    func doesNotResolveAResolvedURL() async {
        // The resolver is a fallback, not a round trip imposed on every track.
        let presenter = NowPlayingPresenter()
        let recorder = Recorder()
        presenter.setArtworkResolver { reference in
            recorder.record(reference)
            return nil
        }

        presenter.update(
            item: item(artwork: .url(URL(string: "https://example.test/cover.jpg")!)),
            itemTime: 100,
            duration: 113,
            rate: 1
        )
        await settle(presenter)

        #expect(recorder.asked.isEmpty)
        presenter.clear()
    }

    @Test("Nothing to draw asks nothing")
    func noArtworkAsksNothing() async {
        let presenter = NowPlayingPresenter()
        let recorder = Recorder()
        presenter.setArtworkResolver { reference in
            recorder.record(reference)
            return nil
        }

        presenter.update(item: item(artwork: .none), itemTime: 100, duration: 113, rate: 1)
        await settle(presenter)

        #expect(recorder.asked.isEmpty)
        presenter.clear()
    }

    // MARK: - A server that answers 200 with something that is not an image

    /// One tiny, real PNG. `MPMediaItemArtwork` needs a decodable image with a
    /// non-zero size, so a made-up `Data` would fail for the wrong reason —
    /// exactly the shape of the bug under test, and indistinguishable from it.
    private static func pngData() throws -> Data {
        let size = CGSize(width: 8, height: 8)
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return try #require(image.pngData())
    }

    /// What Navidrome actually returns for a cover token it cannot satisfy:
    /// **HTTP 200**, 185 bytes, a Subsonic error envelope. The transport looks
    /// perfectly healthy, which is why nothing retried.
    nonisolated private static let notFoundBody = Data("""
    {"subsonic-response":{"status":"failed","version":"1.16.1","type":"navidrome",\
    "serverVersion":"0.54.3","openSubsonic":true,\
    "error":{"code":70,"message":"Artwork not found"}}}
    """.utf8)

    @Test("A stale cover token falls back to the track's own artwork")
    func fallsBackWhenTheAnswerIsNotAnImage() async throws {
        // The reported failure: a downloaded playlist outlived the playlist on
        // the server, so its `pl-<id>` cover token resolved to a URL that
        // answered with an error envelope — and the lock screen stayed blank for
        // the whole track.
        let presenter = NowPlayingPresenter()
        let recorder = Recorder()
        let stale = URL(string: "https://music.example.test/getCoverArt?id=pl-gone")!
        let good = URL(string: "https://music.example.test/getCoverArt?id=tr-1")!

        presenter.setArtworkResolver { reference in
            recorder.record(reference)
            if case let .remote(id) = reference, id.remoteID == "tr-1" { return good }
            return stale
        }
        let png = try Self.pngData()
        presenter.fetchArtworkData = { url in
            url == good ? png : Self.notFoundBody
        }

        let coverID = MediaID(serverID: server, kind: .music, remoteID: "pl-gone")
        presenter.update(item: item(artwork: .remote(coverID)), itemTime: 0, duration: 113, rate: 1)
        await settle(presenter)

        // Asked for the dead playlist cover first, then for the track itself.
        #expect(recorder.asked.count == 2)
        #expect(recorder.asked.last == .remote(MediaID(serverID: server, kind: .music, remoteID: "tr-1")))
        // And something actually reached the lock screen. Waited for, not
        // assumed: in a busy run the picture lands after `settle` (2026-12-25).
        for _ in 0..<40 where MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil {
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] != nil)
        presenter.clear()
    }

    /// A car that connects in the middle of a track was shown no cover
    /// (developer's CarPlay simulator, 2026-10-04). The cover had been
    /// published before the car existed, and `update` carries that same object
    /// forward on every publish, so nothing handed it to the car.
    @Test("A car that connects mid-track is handed the cover again, as a new object")
    func republishesTheCoverForANewScreen() async throws {
        let presenter = NowPlayingPresenter()
        let png = try Self.pngData()
        presenter.fetchArtworkData = { _ in png }
        presenter.update(
            item: item(artwork: .url(URL(string: "https://music.example.test/cover.png")!)),
            itemTime: 0, duration: 113, rate: 1
        )
        await settle(presenter)
        let before = try #require(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork
        )

        presenter.republishArtwork()

        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        let after = try #require(info?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
        #expect(after !== before, "the same object written again is what had not reached the car")
        #expect(after.bounds.size == before.bounds.size)
        // **From a background thread, as MediaPlayer calls it.** The first
        // version of this test drew the cover on the main actor, where a
        // handler isolated to the main actor passes, and the app then died in
        // a car: `_dispatch_assert_queue_fail` (2026-10-04).
        #expect(await Self.drawsOffTheMainThread(Handed(after)), "the republished cover's handler")
        #expect(await Self.drawsOffTheMainThread(Handed(before)), "the fetched cover's handler")
        #expect(info?[MPMediaItemPropertyTitle] as? String == "Brooklyn's Here", "everything else is kept")
        presenter.clear()
    }

    /// The system takes a dictionary's elapsed time as true when it is
    /// written, so a cover that arrives late must not write back the position
    /// the track began at.
    @Test("A cover arriving late carries the position on to when it arrives")
    func lateCoverKeepsThePosition() async throws {
        let presenter = NowPlayingPresenter()
        let png = try Self.pngData()
        presenter.fetchArtworkData = { _ in
            try await Task.sleep(for: .milliseconds(600))
            return png
        }
        presenter.update(
            item: item(artwork: .url(URL(string: "https://music.example.test/late.png")!)),
            itemTime: 10, duration: 113, rate: 1
        )
        for _ in 0..<40 where MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil {
            try await Task.sleep(for: .milliseconds(50))
        }

        let info = try #require(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        #expect(info[MPMediaItemPropertyArtwork] != nil)
        let elapsed = try #require(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval)
        #expect(elapsed >= 10.5, "the cover wrote back \(elapsed)s, the position of 0.6s ago")
        presenter.clear()
    }

    /// A cover was matched to what is playing by its title. Two tracks of an
    /// album can share one ("Intro", "Interlude"), and the first one's cover,
    /// arriving late, was put on the second.
    @Test("A cover that arrives after the next track has started is not put on it, even under the same title")
    func aLateCoverIsNotAnotherTracksCover() async throws {
        let presenter = NowPlayingPresenter()
        presenter.clear()
        let png = try Self.pngData()
        presenter.fetchArtworkData = { _ in
            try await Task.sleep(for: .milliseconds(300))
            return png
        }
        let first = item(artwork: .url(URL(string: "https://music.example.test/one.png")!))
        let second = PlaybackItem(
            id: MediaID(serverID: server, kind: .music, remoteID: "tr-2"),
            title: first.title,
            subtitle: first.subtitle,
            artwork: .none,
            duration: 113,
            timeline: .single(duration: 113, source: .local(URL(fileURLWithPath: "/dev/null")))
        )

        presenter.update(item: first, itemTime: 0, duration: 113, rate: 1)
        presenter.update(item: second, itemTime: 0, duration: 113, rate: 1)
        await settle(presenter)

        let info = try #require(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        #expect(info[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String == second.id.description)
        #expect(info[MPMediaItemPropertyArtwork] == nil, "the first track's cover was put on the second")
        presenter.clear()
    }

    /// **Without an identity of its own, every write was a new item.** The
    /// system gave each dictionary a random content item id, so a play, a
    /// pause or a cover arriving replaced the item anyone was reading. In the
    /// car on 2026-10-20 CarPlay's own Play command landed a write 0.3s before
    /// CarPlay asked for the cover of the item it had just been shown: "Got
    /// nil items for artwork request", cached against the cover's hash, and
    /// a placeholder for the rest of the drive. With the item's id as its
    /// external content identifier, a write for the same item keeps the item
    /// (measured in the Simulator: no `PlaybackQueueInvalidation`), and only a
    /// different item is a new one.
    @Test("Every write for one item names the same item, and another item is another")
    func everyWriteKeepsTheItem() async throws {
        let presenter = NowPlayingPresenter()
        let png = try Self.pngData()
        presenter.fetchArtworkData = { _ in png }
        let book = item(artwork: .url(URL(string: "https://music.example.test/book.png")!))
        func published() -> String? {
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String
        }

        presenter.update(item: book, itemTime: 40, duration: 113, rate: 0)
        #expect(published() == book.id.description, "paused")
        await settle(presenter)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] != nil)
        #expect(published() == book.id.description, "the cover arriving")
        presenter.update(item: book, itemTime: 40, duration: 113, rate: 1)
        #expect(published() == book.id.description, "playing")
        presenter.republishArtwork()
        #expect(published() == book.id.description, "the cover handed over again")

        let other = PlaybackItem(
            id: MediaID(serverID: server, kind: .music, remoteID: "tr-2"),
            title: "Seize the Day",
            artwork: .none,
            duration: 113,
            timeline: .single(duration: 113, source: .local(URL(fileURLWithPath: "/dev/null")))
        )
        presenter.update(item: other, itemTime: 0, duration: 113, rate: 1)
        #expect(published() == other.id.description)
        #expect(published() != book.id.description)
        presenter.clear()
    }

    /// Asks an artwork for its image from a global queue, never the main one.
    /// A handler isolated to the main actor traps here, which is what a car
    /// asking for the cover does to it.
    nonisolated private static func drawsOffTheMainThread(_ handed: Handed) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: handed.artwork.image(at: handed.artwork.bounds.size) != nil)
            }
        }
    }

    /// An artwork carried to another thread, as MediaPlayer carries it.
    private final class Handed: @unchecked Sendable {
        let artwork: MPMediaItemArtwork
        init(_ artwork: MPMediaItemArtwork) { self.artwork = artwork }
    }

    @Test("A cover that works costs exactly one request")
    func doesNotFallBackWhenTheFirstAnswerIsAnImage() async throws {
        let presenter = NowPlayingPresenter()
        let recorder = Recorder()
        presenter.setArtworkResolver { reference in
            recorder.record(reference)
            return URL(string: "https://music.example.test/cover.png")!
        }
        let png = try Self.pngData()
        presenter.fetchArtworkData = { _ in png }

        let coverID = MediaID(serverID: server, kind: .music, remoteID: "cover-99")
        presenter.update(item: item(artwork: .remote(coverID)), itemTime: 0, duration: 113, rate: 1)
        await settle(presenter)

        #expect(recorder.asked == [.remote(coverID)])
        presenter.clear()
    }

    @Test("A network failure does not spend a second request")
    func doesNotFallBackWhenTheRequestThrows() async {
        // A thrown request means the network is unreachable or the fetch was
        // cancelled because something else is playing now. Neither is improved by
        // asking the same server for a different URL, and the next update retries
        // anyway — that is what makes a car connecting before its network comes up
        // recover on its own.
        let presenter = NowPlayingPresenter()
        let recorder = Recorder()
        presenter.setArtworkResolver { reference in
            recorder.record(reference)
            return URL(string: "https://music.example.test/cover.png")!
        }
        presenter.fetchArtworkData = { _ in throw URLError(.notConnectedToInternet) }

        let coverID = MediaID(serverID: server, kind: .music, remoteID: "cover-99")
        presenter.update(item: item(artwork: .remote(coverID)), itemTime: 0, duration: 113, rate: 1)
        await settle(presenter)

        #expect(recorder.asked == [.remote(coverID)])
        presenter.clear()
    }

    @Test("Both answers failing leaves the item retryable rather than marked done")
    func staysRetryableWhenEverythingFails() async {
        let presenter = NowPlayingPresenter()
        let recorder = Recorder()
        presenter.setArtworkResolver { reference in
            recorder.record(reference)
            return URL(string: "https://music.example.test/cover.png")!
        }
        presenter.fetchArtworkData = { _ in Self.notFoundBody }

        let coverID = MediaID(serverID: server, kind: .music, remoteID: "pl-gone")
        let playing = item(artwork: .remote(coverID))
        presenter.update(item: playing, itemTime: 0, duration: 113, rate: 1)
        await settle(presenter)
        #expect(recorder.asked.count == 2)

        // The same item again: because nothing was ever attached, the id is not
        // stamped and the next update asks again rather than giving up for good.
        presenter.update(item: playing, itemTime: 10, duration: 113, rate: 1)
        await settle(presenter)
        #expect(recorder.asked.count == 4)
        presenter.clear()
    }

    @Test("The item's own id is not asked for twice when it is already the cover")
    func doesNotRepeatAnIdenticalRequest() async {
        let presenter = NowPlayingPresenter()
        let recorder = Recorder()
        presenter.setArtworkResolver { reference in
            recorder.record(reference)
            return URL(string: "https://music.example.test/cover.png")!
        }
        presenter.fetchArtworkData = { _ in Self.notFoundBody }

        // Artwork addressed by the track's own id: the fallback would be the
        // identical request, one round trip later, failing identically.
        let trackID = MediaID(serverID: server, kind: .music, remoteID: "tr-1")
        presenter.update(item: item(artwork: .remote(trackID)), itemTime: 0, duration: 113, rate: 1)
        await settle(presenter)

        #expect(recorder.asked == [.remote(trackID)])
        presenter.clear()
    }

    @Test("A server's own words are surfaced instead of a byte count")
    func readsTheServersErrorMessage() {
        // "decoded to nothing, 185 bytes" is a mystery to go and measure;
        // "Artwork not found" is a stale token to go and fix.
        #expect(NowPlayingPresenter.serverMessage(in: Self.notFoundBody) == "Artwork not found")
        #expect(NowPlayingPresenter.serverMessage(in: Data("not json".utf8)) == nil)
        // A whole HTML error page is not worth parsing as JSON.
        #expect(NowPlayingPresenter.serverMessage(in: Data(repeating: 0x7B, count: 8_192)) == nil)
    }

    @Test("The controller passes its resolver down to the presenter")
    func controllerWiresTheResolver() async {
        // The failure this guards is the one this project has already had twice:
        // a closure that exists, is correct, and is never connected to anything.
        // `beginPlayback`/`endPlayback` had no callers at all, and the lock
        // screen's skip buttons were once drawn with no handler behind them.
        let presenter = NowPlayingPresenter()
        let controller = PlaybackController(nowPlaying: presenter)
        let recorder = Recorder()

        controller.resolveArtworkURL = { reference in
            recorder.record(reference)
            return nil
        }

        let coverID = MediaID(serverID: server, kind: .music, remoteID: "cover-99")
        presenter.update(
            item: item(artwork: .remote(coverID)),
            itemTime: 100,
            duration: 113,
            rate: 1
        )
        await settle(presenter)

        // As above: the question reaching the resolver at all is what this
        // guards, not how many times it is asked.
        #expect(recorder.asked.first == .remote(coverID))
        presenter.clear()
    }
}
