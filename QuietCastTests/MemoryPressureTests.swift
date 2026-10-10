import Foundation
import Testing
@testable import QuietCast
@testable import QuietCastCore

/// Guards the three bounds added after a device build was killed with
/// "Terminated due to memory issue" — the recurrence of the unexplained
/// `SIGKILL` in state-of-the-app.md's outstanding item 15.
///
/// Each of these was unbounded rather than large: nothing here holds much on
/// its own, and that is exactly why none of it was noticed. What matters is
/// that the ceiling exists at all.
struct MemoryPressureTests {

    // MARK: - ArtworkCache: how many fetches may run at once

    /// Counts how many fetches are inside the closure simultaneously, and
    /// holds each one until it is let go.
    ///
    /// A gate rather than a sleep: timing out how long "at once" means is how a
    /// concurrency test passes on a fast machine and fails on a loaded one.
    /// Every fetch here blocks until the test explicitly releases it, so the
    /// peak is whatever the cache allowed and nothing else.
    private actor FetchProbe {
        private var active = 0
        private(set) var peak = 0
        private var held: [CheckedContinuation<Void, Never>] = []
        private var arrivals: [CheckedContinuation<Void, Never>] = []
        private(set) var arrivedCount = 0
        private(set) var cancelled = 0
        /// Once released, everything that arrives later passes straight
        /// through. Without this the fetches let in *after* the gate opened —
        /// the ones the cap was making wait — would suspend on a `release` that
        /// had already happened and never come back, hanging the test rather
        /// than failing it.
        private var isOpen = false

        func enter() {
            active += 1
            peak = max(peak, active)
            arrivedCount += 1
            for continuation in arrivals { continuation.resume() }
            arrivals.removeAll()
        }

        func leave() {
            active -= 1
        }

        func noteCancelled() {
            cancelled += 1
        }

        /// Suspends the caller until `release()` is called.
        func hold() async {
            guard !isOpen else { return }
            await withCheckedContinuation { continuation in
                held.append(continuation)
            }
        }

        func release() {
            isOpen = true
            for continuation in held { continuation.resume() }
            held.removeAll()
        }

        /// Waits until at least `count` fetches have started.
        func waitForArrivals(atLeast count: Int) async {
            while arrivedCount < count {
                await withCheckedContinuation { continuation in
                    arrivals.append(continuation)
                }
            }
        }
    }

    private static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "ArtworkCacheTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private static func response(for url: URL) -> URLResponse {
        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
    }

    /// The first twelve bytes of a JPEG (JFIF). The cache keeps only what is
    /// recognisably a picture (§3.73), and three bytes of a JPEG's magic
    /// number are not enough for `ArtworkData.looksLikeAnImage` to say so.
    private static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01])

    @Test("No more covers are on the network at once than the cap allows")
    func fetchesAreCappedAtTheConcurrencyLimit() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let probe = FetchProbe()
        let cache = ArtworkCache(directory: directory) { url in
            await probe.enter()
            // Held open, so every fetch the cache was willing to start
            // simultaneously is still inside this closure when the peak is read.
            await probe.hold()
            await probe.leave()
            return (Self.jpeg, Self.response(for: url))
        }

        // Forty distinct covers asked for on the same frame, which is a grid
        // being flung rather than anything exotic.
        let requested = 40
        let callers = (0..<requested).map { index in
            Task {
                _ = try? await cache.data(for: URL(string: "https://example.test/cover-\(index).jpg")!)
            }
        }

        // Every caller has reached the cache and been given a fetch. Waited for
        // rather than slept through: reading the peak before an *ungated* cache
        // had finished starting everything would let the unfixed code pass.
        while await cache.inFlightCount < requested {
            try await Task.sleep(for: .milliseconds(5))
        }
        // And a beat on top, so any fetch that was going to reach the network
        // has had the chance to.
        try await Task.sleep(for: .milliseconds(150))
        let peak = await probe.peak
        await probe.release()
        for caller in callers { await caller.value }

        // Against the unfixed cache this is 40: nothing gated the fetches, and
        // over HTTP/2 or HTTP/3 — which is what a server behind any modern
        // reverse proxy speaks — they all go on the wire together, each holding
        // its whole response in memory.
        #expect(peak <= ArtworkCache.maximumConcurrentFetches)
        #expect(peak > 0)
    }

    @Test("A cover nobody is waiting for any more stops being fetched")
    func cancellingTheOnlyCallerCancelsTheFetch() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let probe = FetchProbe()
        let cache = ArtworkCache(directory: directory) { url in
            await probe.enter()
            do {
                // `Task.sleep` rather than the probe's gate: this one has to be
                // interruptible, because being interrupted is the whole claim.
                try await Task.sleep(for: .seconds(5))
            } catch {
                await probe.noteCancelled()
                await probe.leave()
                throw error
            }
            await probe.leave()
            return (Self.jpeg, Self.response(for: url))
        }

        let url = URL(string: "https://example.test/abandoned.jpg")!
        let caller = Task { _ = try? await cache.data(for: url) }
        await probe.waitForArrivals(atLeast: 1)

        // The cell scrolled off. SwiftUI cancels the `.task`, and nothing else.
        caller.cancel()
        await caller.value

        // The fetch runs on its own unstructured task, so it can finish being
        // cancelled slightly after its caller returns. Bounded well under the
        // five seconds the closure sleeps for, so an uncancelled fetch is a
        // failure rather than a wait.
        var waited = 0
        while await probe.cancelled == 0, waited < 100 {
            try await Task.sleep(for: .milliseconds(20))
            waited += 1
        }

        // Against the unfixed cache this is 0 and the test takes five seconds:
        // cancelling the caller of `await task.value` does not cancel an
        // unstructured task, so every abandoned cover ran to completion.
        #expect(await probe.cancelled == 1)
    }

    /// **CC10.** A fetch every caller abandoned is cancelled, but one still
    /// queued for a slot stays in the in-flight map until it gets one, and a
    /// cell scrolled back into view joined it and was handed its
    /// `CancellationError`.
    @Test("A cover asked for again after it was abandoned in the queue arrives", .timeLimit(.minutes(1)))
    func rejoiningAnAbandonedQueuedFetch() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let probe = FetchProbe()
        let target = URL(string: "https://example.test/scrolled-back.jpg")!
        let cache = ArtworkCache(directory: directory) { url in
            if url != target {
                await probe.enter()
                await probe.hold()
            }
            return (Self.jpeg, Self.response(for: url))
        }

        // Every slot taken.
        let blockers = (0..<ArtworkCache.maximumConcurrentFetches).map { index in
            Task { _ = try? await cache.data(for: URL(string: "https://example.test/blocker-\(index).jpg")!) }
        }
        await probe.waitForArrivals(atLeast: ArtworkCache.maximumConcurrentFetches)

        // The cell asks, waits for a slot, and scrolls away.
        let abandoned = Task { try await cache.data(for: target) }
        while await cache.waiterCount(for: target) == 0 { await Task.yield() }
        abandoned.cancel()
        while await cache.fetchIsCancelled(for: target) != true { await Task.yield() }

        // It scrolls back.
        // Until it has joined something: the abandoned fetch (two waiters on
        // it) or a fresh one in its place (not cancelled).
        let returning = Task { try await cache.data(for: target) }
        while await cache.fetchIsCancelled(for: target) == true, await cache.waiterCount(for: target) < 2 {
            await Task.yield()
        }
        await probe.release()

        let data = try await returning.value
        #expect(data == Self.jpeg)
        _ = try? await abandoned.value
        for blocker in blockers { await blocker.value }
    }

    @Test("A cover two views share is not cancelled when one of them goes")
    func cancellingOneOfTwoCallersLeavesTheFetchRunning() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let probe = FetchProbe()
        let payload = Self.jpeg
        let cache = ArtworkCache(directory: directory) { url in
            await probe.enter()
            do {
                try await Task.sleep(for: .milliseconds(400))
            } catch {
                await probe.noteCancelled()
                await probe.leave()
                throw error
            }
            await probe.leave()
            return (payload, Self.response(for: url))
        }

        // One cover, two views — a compilation's tracks, or the mini player
        // over a list showing the same album.
        let url = URL(string: "https://example.test/shared.jpg")!
        let leaving = Task { _ = try? await cache.data(for: url) }
        let staying = Task { try await cache.data(for: url) }

        // **Both must have joined before either is cancelled.** Waiting only on
        // the fetch having started would leave the second caller racing the
        // cancellation — and if it lost, the cache would be entitled to stop a
        // fetch nobody was waiting on yet, which is correct behaviour failing a
        // test that had timed itself wrong.
        while await cache.waiterCount(for: url) < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }

        leaving.cancel()
        await leaving.value

        // The guard against the naive fix — cancelling the shared fetch as soon
        // as *any* caller goes away, which would blank the cover for the view
        // that is still on screen.
        let delivered = try await staying.value
        #expect(delivered == payload)
        #expect(await probe.cancelled == 0)
        // Asked for by two views, fetched once.
        #expect(await probe.peak == 1)
    }

    // MARK: - DownloadProgressInbox: collapsing the callback storm

    @Test("Only the newest byte count per transfer survives to be shown")
    func progressInboxKeepsOnlyTheLatestSample() {
        let inbox = DownloadProgressInbox()

        // One transfer's worth of `didWriteData` between two publish ticks. On
        // a local network this is what a quarter of a second actually looks
        // like, and every one of these used to be a `Task`, two actor hops and
        // a SwiftUI update pass.
        for written in stride(from: Int64(1_000), through: 400_000, by: 1_000) {
            inbox.record(taskID: 7, written: written, expected: 400_000)
        }
        inbox.record(taskID: 9, written: 25, expected: nil)

        let drained = inbox.drain()
        #expect(drained.count == 2)
        #expect(drained[7]?.written == 400_000)
        #expect(drained[7]?.expected == 400_000)
        // A transcode sends no length, and `nil` has to survive as "not known"
        // rather than becoming a zero that would draw a full progress bar.
        #expect(drained[9]?.written == 25)
        #expect(drained[9]?.expected == nil)
    }

    @Test("Draining leaves the inbox empty, so an idle tick publishes nothing")
    func progressInboxEmptiesOnDrain() {
        let inbox = DownloadProgressInbox()
        inbox.record(taskID: 1, written: 10, expected: 100)

        #expect(inbox.drain().count == 1)
        #expect(inbox.drain().isEmpty)

        inbox.record(taskID: 1, written: 20, expected: 100)
        #expect(inbox.drain()[1]?.written == 20)
    }

    // MARK: - ArtworkPaletteCache: a ceiling on remembered covers

    @Test("Remembered palettes stop at the cap, oldest first")
    @MainActor
    func paletteCacheEvictsOldestPastTheCap() {
        ArtworkPaletteCache.removeAll()
        defer { ArtworkPaletteCache.removeAll() }

        let overflow = 40
        let total = ArtworkPaletteCache.maximumCachedPalettes + overflow
        for index in 0..<total {
            ArtworkPaletteCache.remember(
                ArtworkPalette(hue: Double(index % 360) / 360, saturation: 0.5),
                for: "cover-\(index)"
            )
        }

        // Against the unfixed cache this is `total`, and would go on being
        // `total` for every cover the app ever grounded a screen in.
        #expect(ArtworkPaletteCache.cachedCount == ArtworkPaletteCache.maximumCachedPalettes)
    }

    @Test("Re-storing a key already held does not evict a live entry early")
    @MainActor
    func paletteCacheDoesNotDoubleCountARepeatedKey() {
        ArtworkPaletteCache.removeAll()
        defer { ArtworkPaletteCache.removeAll() }

        // The same cover resolved twice — the player and the collection header
        // asking on either side of an eviction. Appending to the order list
        // unconditionally would record the key twice and throw away a live
        // entry one slot early for every repeat.
        for _ in 0..<10 {
            ArtworkPaletteCache.remember(ArtworkPalette(hue: 0.5, saturation: 0.4), for: "same")
        }
        #expect(ArtworkPaletteCache.cachedCount == 1)

        for index in 0..<(ArtworkPaletteCache.maximumCachedPalettes - 1) {
            ArtworkPaletteCache.remember(
                ArtworkPalette(hue: 0.1, saturation: 0.2),
                for: "other-\(index)"
            )
        }
        // Exactly at the cap, with nothing evicted: the ten repeats took one
        // slot between them, not ten.
        #expect(ArtworkPaletteCache.cachedCount == ArtworkPaletteCache.maximumCachedPalettes)
    }
}
