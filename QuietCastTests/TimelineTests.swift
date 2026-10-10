import Foundation
import Testing
@testable import QuietCastCore

@Suite("Timeline")
struct TimelineTests {

    private func source(_ name: String) -> SourceRef {
        .remote(URL(string: "https://example.test/\(name)")!)
    }

    private func localSource(_ name: String) -> SourceRef {
        .local(URL(fileURLWithPath: "/tmp/\(name)"))
    }

    /// A three-part book: 100s, 200s, 50s — total 350s.
    private var book: Timeline {
        Timeline(sequentialDurations: [
            (100, source("part0")),
            (200, source("part1")),
            (50, source("part2"))
        ])
    }

    // MARK: - Construction

    @Test("Sequential durations lay parts end to end")
    func sequentialOffsets() {
        let timeline = book
        #expect(timeline.parts.map(\.startOffset) == [0, 100, 300])
        #expect(timeline.parts.map(\.index) == [0, 1, 2])
        #expect(timeline.duration == 350)
    }

    @Test("A single-part timeline is the degenerate case music and podcasts use")
    func singlePart() {
        let timeline = Timeline.single(duration: 214, source: source("track"))
        #expect(timeline.isSinglePart)
        #expect(timeline.duration == 214)
        #expect(timeline.locate(100)?.part.index == 0)
        #expect(timeline.locate(100)?.offsetInPart == 100)
    }

    @Test("Parts supplied out of order are sorted, so the search stays valid")
    func sortsUnorderedParts() {
        let timeline = Timeline(parts: [
            .init(index: 1, startOffset: 100, duration: 200, source: source("b")),
            .init(index: 0, startOffset: 0, duration: 100, source: source("a"))
        ])
        #expect(timeline.parts.map(\.startOffset) == [0, 100])
    }

    // MARK: - locate

    @Test("Locates a time inside each part")
    func locatesWithinParts() {
        let timeline = book

        let inFirst = timeline.locate(50)
        #expect(inFirst?.part.index == 0)
        #expect(inFirst?.offsetInPart == 50)

        let inSecond = timeline.locate(150)
        #expect(inSecond?.part.index == 1)
        #expect(inSecond?.offsetInPart == 50)

        let inThird = timeline.locate(320)
        #expect(inThird?.part.index == 2)
        #expect(inThird?.offsetInPart == 20)
    }

    @Test("A time exactly on a boundary belongs to the later part")
    func boundaryBelongsToLaterPart() {
        let timeline = book

        let atFirstBoundary = timeline.locate(100)
        #expect(atFirstBoundary?.part.index == 1)
        #expect(atFirstBoundary?.offsetInPart == 0)

        let atSecondBoundary = timeline.locate(300)
        #expect(atSecondBoundary?.part.index == 2)
        #expect(atSecondBoundary?.offsetInPart == 0)
    }

    @Test("The very end clamps to the last frame rather than falling off")
    func endClampsToLastPart() {
        let timeline = book
        let atEnd = timeline.locate(350)
        #expect(atEnd?.part.index == 2)
        #expect(atEnd?.offsetInPart == 50)
    }

    @Test("Out-of-range times clamp instead of failing")
    func clampsOutOfRange() {
        let timeline = book

        #expect(timeline.locate(-30)?.part.index == 0)
        #expect(timeline.locate(-30)?.offsetInPart == 0)

        // A stale resume position from another device can exceed the duration.
        #expect(timeline.locate(9_999)?.part.index == 2)
        #expect(timeline.locate(9_999)?.offsetInPart == 50)
    }

    @Test("An empty timeline locates nothing")
    func emptyTimeline() {
        let timeline = Timeline(parts: [])
        #expect(timeline.locate(0) == nil)
        #expect(timeline.duration == 0)
        #expect(timeline.isEmpty)
    }

    @Test("Zero-length parts are skipped rather than returned")
    func skipsZeroLengthParts() {
        // Servers do occasionally report a zero-duration track.
        let timeline = Timeline(sequentialDurations: [
            (100, source("a")),
            (0, source("empty")),
            (100, source("b"))
        ])

        let atBoundary = timeline.locate(100)
        #expect(atBoundary?.part.index == 2)
        #expect(atBoundary?.offsetInPart == 0)
    }

    // MARK: - Round trip

    @Test("itemTime is the exact inverse of locate")
    func roundTrip() {
        let timeline = book
        for time in stride(from: 0.0, through: 350.0, by: 7.0) {
            guard let located = timeline.locate(time) else {
                Issue.record("Expected to locate \(time)")
                continue
            }
            let recovered = timeline.itemTime(part: located.part, offsetInPart: located.offsetInPart)
            #expect(abs(recovered - time) < 0.0001, "Round trip failed at \(time)")
        }
    }

    @Test("itemTime by part index resolves the same way")
    func itemTimeByIndex() {
        let timeline = book
        #expect(timeline.itemTime(partIndex: 1, offsetInPart: 50) == 150)
        #expect(timeline.itemTime(partIndex: 2, offsetInPart: 0) == 300)
        #expect(timeline.itemTime(partIndex: 99, offsetInPart: 0) == nil)
    }

    @Test("itemTime clamps rather than exceeding the item duration")
    func itemTimeClamps() {
        let timeline = book
        let last = timeline.parts[2]
        #expect(timeline.itemTime(part: last, offsetInPart: 5_000) == 350)
        #expect(timeline.itemTime(part: last, offsetInPart: -20) == 300)
    }

    // MARK: - Navigation

    @Test("Finds the next part for pre-loading")
    func nextPart() {
        let timeline = book
        #expect(timeline.part(after: 0)?.index == 1)
        #expect(timeline.part(after: 1)?.index == 2)
        #expect(timeline.part(after: 2) == nil)
    }

    // MARK: - Offline

    @Test("A partly downloaded book is not offline-playable, and says where it stops")
    func partialDownload() {
        let timeline = Timeline(sequentialDurations: [
            (100, localSource("part0")),
            (200, localSource("part1")),
            (50, source("part2"))
        ])

        #expect(!timeline.isFullyLocal)
        // Offline playback runs out at the start of the first remote part.
        #expect(timeline.localPlaybackLimit == 300)
    }

    @Test("A fully downloaded book has no offline limit")
    func fullDownload() {
        let timeline = Timeline(sequentialDurations: [
            (100, localSource("part0")),
            (50, localSource("part1"))
        ])

        #expect(timeline.isFullyLocal)
        #expect(timeline.localPlaybackLimit == nil)
    }

    @Test("An empty timeline is not considered fully local")
    func emptyIsNotLocal() {
        #expect(!Timeline(parts: []).isFullyLocal)
    }

    @Test("Swapping a source when a download lands keeps every offset intact")
    func replacingSource() {
        let timeline = book
        let updated = timeline.replacingSource(atIndex: 1, with: localSource("part1"))

        #expect(updated.parts[1].source.isLocal)
        #expect(updated.parts.map(\.startOffset) == timeline.parts.map(\.startOffset))
        #expect(updated.duration == timeline.duration)
        #expect(!updated.parts[0].source.isLocal)
    }

    /// A downloaded part has to remember the stream it replaced.
    ///
    /// "Downloaded successfully" only ever meant the bytes arrived. The stream
    /// was transcoded to something this device asked for and the download is
    /// whatever container the server held, so a file can complete perfectly and
    /// still not open — and when it does not, the audio that would play is the
    /// one this call threw away.
    @Test("A downloaded part remembers the stream it replaced")
    func replacingSourceKeepsAFallback() {
        let updated = book.replacingSource(atIndex: 1, with: localSource("part1"))

        #expect(updated.parts[1].fallback == book.parts[1].source)
        #expect(updated.parts[0].fallback == nil, "untouched parts gain nothing")
    }

    @Test("Falling back returns the part to the source it replaced")
    func fallingBackReturnsToTheStream() {
        let downloaded = book.replacingSource(atIndex: 1, with: localSource("part1"))
        let recovered = downloaded.fallingBack(atIndex: 1)

        #expect(recovered?.parts[1].source == book.parts[1].source)
        #expect(recovered?.parts.map(\.startOffset) == book.parts.map(\.startOffset))
    }

    /// Recovery must not be able to loop. Falling back off a file that would not
    /// open must never leave that file as the thing to fall back *to*.
    @Test("Falling back twice gives up rather than returning to the broken file")
    func fallbackDoesNotPingPong() {
        let downloaded = book.replacingSource(atIndex: 1, with: localSource("part1"))
        let recovered = downloaded.fallingBack(atIndex: 1)

        #expect(recovered?.parts[1].fallback == nil)
        #expect(recovered?.fallingBack(atIndex: 1) == nil)
    }

    @Test("A part with nothing behind it has nothing to fall back to")
    func noFallbackWithoutASwap() {
        #expect(book.fallingBack(atIndex: 1) == nil)
    }

    /// `localise` runs on every play, so a part already on disk is swapped for
    /// the same URL it already has. That must not overwrite the remote source
    /// it is holding as its fallback.
    @Test("Re-applying the same source leaves the fallback alone")
    func idempotentSwapKeepsTheFallback() {
        let local = localSource("part1")
        let once = book.replacingSource(atIndex: 1, with: local)
        let twice = once.replacingSource(atIndex: 1, with: local)

        #expect(twice.parts[1].fallback == book.parts[1].source)
    }
}
