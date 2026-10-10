import Foundation
import Testing
@testable import QuietCastCore

@Suite("Timeline cursor")
struct TimelineCursorTests {

    private func source(_ name: String) -> SourceRef {
        .remote(URL(string: "https://example.test/\(name)")!)
    }

    /// A three-part book: 100s, 200s, 50s — 350s total.
    private var book: Timeline {
        Timeline(sequentialDurations: [
            (100, source("p0")), (200, source("p1")), (50, source("p2"))
        ])
    }

    @Test("Reports item time from a position inside a later part")
    func itemTimeAcrossParts() {
        var cursor = TimelineCursor(timeline: book, partIndex: 1, offsetInPart: 50)
        #expect(cursor.itemTime == 150)

        cursor.update(offsetInPart: 200)
        #expect(cursor.itemTime == 300)
    }

    @Test("A single-part timeline behaves like plain playback")
    func singlePart() {
        var cursor = TimelineCursor(timeline: .single(duration: 214, source: source("track")))
        cursor.update(offsetInPart: 90)

        #expect(cursor.itemTime == 90)
        #expect(cursor.duration == 214)
        #expect(!cursor.needsAdvance())
    }

    @Test("Seeking across a part boundary reports the part changed")
    func seekAcrossParts() {
        var cursor = TimelineCursor(timeline: book)

        let movedPart = cursor.seek(toItemTime: 150)
        #expect(movedPart)
        #expect(cursor.partIndex == 1)
        #expect(cursor.offsetInPart == 50)

        // Within the same part, nothing needs reloading.
        let stayedInPart = cursor.seek(toItemTime: 200)
        #expect(!stayedInPart)
        #expect(cursor.partIndex == 1)
    }

    @Test("Skipping back crosses into the previous part rather than clamping")
    func skipBackCrossesParts() {
        // The behaviour that matters for audiobooks: 30 seconds back from ten
        // seconds into part two lands in part one, not at part two's start.
        var cursor = TimelineCursor(timeline: book, partIndex: 1, offsetInPart: 10)
        #expect(cursor.itemTime == 110)

        let crossedBack = cursor.skip(by: -30)
        #expect(crossedBack)
        #expect(cursor.partIndex == 0)
        #expect(cursor.itemTime == 80)
    }

    @Test("Skipping forward crosses into the next part")
    func skipForwardCrossesParts() {
        var cursor = TimelineCursor(timeline: book, partIndex: 0, offsetInPart: 90)
        let crossedForward = cursor.skip(by: 30)
        #expect(crossedForward)
        #expect(cursor.partIndex == 1)
        #expect(cursor.itemTime == 120)
    }

    @Test("Skipping past either end clamps instead of failing")
    func skipClamps() {
        var cursor = TimelineCursor(timeline: book, partIndex: 0, offsetInPart: 5)
        cursor.skip(by: -600)
        #expect(cursor.itemTime == 0)
        #expect(cursor.partIndex == 0)

        cursor.skip(by: 10_000)
        #expect(cursor.itemTime == 350)
        #expect(cursor.partIndex == 2)
    }

    @Test("Knows when the player has reached the end of a part that has a successor")
    func detectsPartEnd() {
        var cursor = TimelineCursor(timeline: book, partIndex: 0, offsetInPart: 99.9)
        #expect(cursor.needsAdvance())

        cursor.update(offsetInPart: 50)
        #expect(!cursor.needsAdvance())
    }

    @Test("The end of the final part is the end of the item, not an advance")
    func lastPartDoesNotAdvance() {
        let cursor = TimelineCursor(timeline: book, partIndex: 2, offsetInPart: 50)
        #expect(!cursor.needsAdvance())
    }

    @Test("Advancing steps to the next part's start, and stops at the last")
    func advance() {
        var cursor = TimelineCursor(timeline: book)

        let toSecond = cursor.advanceToNextPart()
        #expect(toSecond)
        #expect(cursor.partIndex == 1)
        #expect(cursor.offsetInPart == 0)
        #expect(cursor.itemTime == 100)

        let toThird = cursor.advanceToNextPart()
        #expect(toThird)
        let pastEnd = cursor.advanceToNextPart()
        #expect(!pastEnd)
        #expect(cursor.partIndex == 2)
    }

    @Test("Progress is measured over the whole item")
    func progress() {
        var cursor = TimelineCursor(timeline: book)
        cursor.seek(toItemTime: 175)
        #expect(abs(cursor.progress - 0.5) < 0.001)
    }

    @Test("Swapping in a downloaded file keeps the listener's position")
    func replaceTimelineKeepsPosition() {
        // A download completing mid-playback must be invisible to the user.
        var cursor = TimelineCursor(timeline: book)
        cursor.seek(toItemTime: 150)

        let downloaded = book.replacingSource(
            atIndex: 1,
            with: .local(URL(fileURLWithPath: "/tmp/p1"))
        )
        cursor.replaceTimeline(downloaded)

        #expect(cursor.itemTime == 150)
        #expect(cursor.partIndex == 1)
        #expect(cursor.currentPart?.source.isLocal == true)
    }

    @Test("An empty timeline reports nothing rather than crashing")
    func emptyTimeline() {
        var cursor = TimelineCursor(timeline: Timeline(parts: []))
        #expect(cursor.itemTime == 0)
        #expect(cursor.progress == 0)
        let seekedEmpty = cursor.seek(toItemTime: 10)
        #expect(!seekedEmpty)
        #expect(!cursor.needsAdvance())
    }
}
