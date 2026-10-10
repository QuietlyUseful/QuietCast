import Foundation
import Testing
@testable import QuietCastCore

@Suite("Playback queue")
struct PlaybackQueueTests {

    private let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-000000000001")!

    private func entries(_ titles: [String]) -> [MediaEntry] {
        titles.enumerated().map { index, title in
            MediaEntry(
                id: MediaID(serverID: server, kind: .music, remoteID: "tr-\(index)"),
                role: .track,
                title: title
            )
        }
    }

    private var album: [MediaEntry] {
        entries(["One", "Two", "Three", "Four"])
    }

    // MARK: - Basics

    @Test("Starts where it was told to")
    func startsAtIndex() {
        let queue = PlaybackQueue(entries: album, startingAt: 2)
        #expect(queue.current?.title == "Three")
        #expect(queue.upNext.map(\.title) == ["Four"])
    }

    @Test("A start index outside the list is clamped")
    func clampsStartIndex() {
        #expect(PlaybackQueue(entries: album, startingAt: 99).current?.title == "Four")
        #expect(PlaybackQueue(entries: album, startingAt: -5).current?.title == "One")
    }

    @Test("An empty queue reports nothing rather than crashing")
    func empty() {
        var queue = PlaybackQueue()
        #expect(queue.current == nil)
        #expect(queue.isEmpty)
        #expect(queue.advance() == nil)
        #expect(queue.goBack() == nil)
        #expect(queue.peekNext == nil)
    }

    // MARK: - Advancing

    @Test("Advances through the list then stops")
    func advancesThenStops() {
        var queue = PlaybackQueue(entries: album, startingAt: 2)

        #expect(queue.advance()?.title == "Four")
        // Repeat off: the end of the queue is the end.
        #expect(queue.advance() == nil)
        #expect(queue.current?.title == "Four")
    }

    @Test("Repeat all wraps to the top")
    func repeatAllWraps() {
        var queue = PlaybackQueue(entries: album, startingAt: 3, repeatMode: .all)
        #expect(queue.advance()?.title == "One")
    }

    @Test("Repeat one stays put")
    func repeatOneStays() {
        var queue = PlaybackQueue(entries: album, startingAt: 1, repeatMode: .one)
        #expect(queue.advance()?.title == "Two")
        #expect(queue.peekNext?.title == "Two")
    }

    @Test("peekNext agrees with what advance will do")
    func peekMatchesAdvance() {
        // The controller pre-loads peekNext, so a disagreement would queue the
        // wrong audio and play the wrong track gaplessly.
        for mode in RepeatMode.allCases {
            for start in album.indices {
                var queue = PlaybackQueue(entries: album, startingAt: start, repeatMode: mode)
                let peeked = queue.peekNext
                let advanced = queue.advance()
                #expect(
                    peeked?.id == advanced?.id,
                    "peekNext disagreed with advance at \(start) under \(mode)"
                )
            }
        }
    }

    // MARK: - Going back

    @Test("Steps back through the list")
    func goesBack() {
        var queue = PlaybackQueue(entries: album, startingAt: 2)
        #expect(queue.goBack()?.title == "Two")
        #expect(queue.goBack()?.title == "One")
        // At the top with repeat off, the caller restarts the item instead.
        #expect(queue.goBack() == nil)
    }

    @Test("Repeat all wraps backwards to the end")
    func goesBackWithRepeat() {
        var queue = PlaybackQueue(entries: album, startingAt: 0, repeatMode: .all)
        #expect(queue.goBack()?.title == "Four")
    }

    // MARK: - Shuffle

    @Test("Shuffling keeps the current track playing")
    func shuffleKeepsCurrent() {
        // Reshuffling from the top would restart what the user is listening to,
        // which is never what pressing shuffle means.
        var queue = PlaybackQueue(entries: album, startingAt: 2)
        let playing = queue.current

        queue.setShuffled(true)

        #expect(queue.isShuffled)
        #expect(queue.current?.id == playing?.id)
        #expect(queue.upNext.count == 3)
    }

    @Test("Unshuffling restores the original order and position")
    func unshuffleRestoresOrder() {
        var queue = PlaybackQueue(entries: album, startingAt: 1)
        queue.setShuffled(true)
        queue.setShuffled(false)

        #expect(!queue.isShuffled)
        #expect(queue.current?.title == "Two")
        #expect(queue.upNext.map(\.title) == ["Three", "Four"])
    }

    @Test("Shuffle keeps every track exactly once")
    func shuffleLosesNothing() {
        var queue = PlaybackQueue(entries: album, startingAt: 0)
        queue.setShuffled(true)

        let seen = [queue.current!] + queue.upNext
        #expect(Set(seen.map(\.id)).count == album.count)
    }

    // MARK: - Editing

    @Test("Play next inserts directly after what is playing")
    func playNext() {
        var queue = PlaybackQueue(entries: album, startingAt: 0)
        let extra = entries(["Interrupt"])[0]

        queue.playNext(extra)

        #expect(queue.upNext.first?.title == "Interrupt")
        #expect(queue.advance()?.title == "Interrupt")
        // The rest of the album is still behind it.
        #expect(queue.upNext.map(\.title) == ["Two", "Three", "Four"])
    }

    @Test("Appending puts an entry at the end")
    func append() {
        var queue = PlaybackQueue(entries: album, startingAt: 0)
        queue.append(entries(["Last"])[0])
        #expect(queue.upNext.last?.title == "Last")
    }

    @Test("Jumping moves to a chosen entry")
    func jump() {
        var queue = PlaybackQueue(entries: album, startingAt: 0)
        #expect(queue.jump(to: 3)?.title == "Four")
        #expect(queue.jump(to: 99) == nil)
    }


    // MARK: - Editing Up Next

    @Test("Removing from Up Next drops the right entry")
    func removeUpNext() {
        var queue = PlaybackQueue(entries: album, startingAt: 0)
        queue.removeFromUpNext(at: 1)          // "Three"
        #expect(queue.current?.title == "One")
        #expect(queue.upNext.map(\.title) == ["Two", "Four"])
        #expect(queue.count == 3)
    }

    /// The bookkeeping this is really testing: `order` holds indices into
    /// `entries`, so deleting an entry invalidates every index above it. Get the
    /// remap wrong and the queue keeps playing but hands back the wrong tracks.
    @Test("Removing remaps the indices above the hole")
    func removeRemapsOrder() {
        var queue = PlaybackQueue(entries: album, startingAt: 0)
        queue.removeFromUpNext(at: 0)          // "Two", entries index 1
        #expect(queue.upNext.map(\.title) == ["Three", "Four"])

        // Everything still resolves after the removal, including advancing
        // through what is left.
        #expect(queue.advance()?.title == "Three")
        #expect(queue.advance()?.title == "Four")
        #expect(queue.advance() == nil)
    }

    @Test("Removing works when shuffled, which is when order and entries disagree")
    func removeWhileShuffled() {
        var queue = PlaybackQueue(entries: album, startingAt: 0)
        queue.setShuffled(true)
        let doomed = queue.upNext[0].title
        queue.removeFromUpNext(at: 0)
        #expect(queue.count == 3)
        #expect(!queue.upNext.contains { $0.title == doomed })
        #expect(queue.current?.title == "One")
    }

    @Test("Removing out of range does nothing")
    func removeOutOfRange() {
        var queue = PlaybackQueue(entries: album, startingAt: 0)
        queue.removeFromUpNext(at: 99)
        queue.removeFromUpNext(at: -1)
        #expect(queue.count == 4)
    }

    @Test("The current item cannot be removed through Up Next")
    func cannotRemoveCurrent() {
        var queue = PlaybackQueue(entries: album, startingAt: 2)
        queue.removeFromUpNext(at: 0)          // "Four", the only thing after
        #expect(queue.current?.title == "Three")
        #expect(queue.upNext.isEmpty)
        // A second removal has nothing left to take and must not reach backwards
        // into what is playing.
        queue.removeFromUpNext(at: 0)
        #expect(queue.current?.title == "Three")
        #expect(queue.count == 3)
    }

    @Test("Moving reorders Up Next without touching what is playing")
    func moveUpNext() {
        var queue = PlaybackQueue(entries: album, startingAt: 0)
        queue.moveUpNext(from: 2, to: 0)       // "Four" to the front
        #expect(queue.current?.title == "One")
        #expect(queue.upNext.map(\.title) == ["Four", "Two", "Three"])
    }

    @Test("Moving down accounts for the row leaving its old position")
    func moveDown() {
        var queue = PlaybackQueue(entries: album, startingAt: 0)
        // SwiftUI's onMove hands back an insertion point past the end.
        queue.moveUpNext(from: 0, to: 3)
        #expect(queue.upNext.map(\.title) == ["Three", "Four", "Two"])
    }

    @Test("Moving does not change what plays, only the order it plays in")
    func moveKeepsEntries() {
        var queue = PlaybackQueue(entries: album, startingAt: 0)
        queue.moveUpNext(from: 2, to: 0)
        #expect(queue.count == 4)
        #expect(Set(queue.entries.map(\.title)) == ["One", "Two", "Three", "Four"])
        #expect(queue.advance()?.title == "Four")
    }

    @Test("Play next lands immediately after the current item")
    func playNextOrdering() {
        var queue = PlaybackQueue(entries: album, startingAt: 0)
        let extra = entries(["Interloper"])[0]
        queue.playNext(extra)
        #expect(queue.upNext.map(\.title) == ["Interloper", "Two", "Three", "Four"])
        #expect(queue.advance()?.title == "Interloper")
    }
}


@Suite("Naming a queue slot")
struct QueueSlotTests {

    private func entry(_ index: Int) -> MediaEntry {
        MediaEntry(
            id: MediaID(
                serverID: UUID(uuidString: "44444444-5555-6666-7777-888888888888")!,
                kind: .music,
                remoteID: "tr-\(index)"
            ),
            role: .track,
            title: "Track \(index)"
        )
    }

    /// **The bug this pins.** CarPlay's Up Next template is built once and
    /// pushed, and its handlers captured each row's *offset* into `upNext`.
    /// `jumpToUpNext` resolves an offset as `position + 1 + offset`, so every
    /// track boundary while the driver reads the list shifts what each row
    /// means. Read the fourth, tap it, get the fifth.
    @Test("A slot still names the same track after the queue advances")
    func slotsSurviveAdvancing() {
        var queue = PlaybackQueue(entries: (0..<6).map(entry), startingAt: 0)

        let before = queue.upNextSlots
        #expect(before.map(\.entry.title) == ["Track 1", "Track 2", "Track 3", "Track 4", "Track 5"])

        // The driver reads the list; the track ends underneath them.
        let fourthRow = before[3]
        #expect(fourthRow.entry.title == "Track 4")
        queue.advance()

        // The offset that named it now names something else...
        #expect(queue.upNext[3].title == "Track 5", "an offset moved, which is the fault")
        // ...while the slot still names what was read.
        #expect(queue.jump(to: fourthRow.index)?.title == "Track 4")
    }

    /// An id cannot do this job either: a queue can hold the same track twice —
    /// added twice while a playlist was built, or a song that recurs — so an id
    /// names a track while only an `entries` index names a position.
    @Test("Slots tell two copies of one track apart")
    func slotsDisambiguateDuplicates() {
        let repeated = entry(1)
        var queue = PlaybackQueue(entries: [entry(0), repeated, entry(2), repeated], startingAt: 0)

        let slots = queue.upNextSlots
        #expect(slots.count == 3)
        // Two rows, same id, different slots.
        #expect(slots[0].entry.id == slots[2].entry.id)
        #expect(slots[0].index != slots[2].index)

        #expect(queue.jump(to: slots[2].index) != nil)
        #expect(queue.position == 3, "the second copy, not the first")
    }

    @Test("Slots and upNext always agree")
    func slotsMatchUpNext() {
        var queue = PlaybackQueue(entries: (0..<5).map(entry), startingAt: 1)
        #expect(queue.upNextSlots.map(\.entry) == queue.upNext)
        queue.setShuffled(true)
        #expect(queue.upNextSlots.map(\.entry) == queue.upNext)
        queue.advance()
        #expect(queue.upNextSlots.map(\.entry) == queue.upNext)
    }
}
