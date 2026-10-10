import Foundation
import Testing
@testable import QuietCastCore

/// The two rules behind Home's Continue listening shelf once "Pick up where you
/// left off" was folded into it as that shelf's first card.
///
/// Both used to be computed in `HomeView`, which put them out of reach of
/// `swift test` — and the first of them is the kind that is invisible when it
/// goes wrong: a duplicate card reads as a design choice, not a fault.
@Suite("Continue listening shelf")
struct ContinueListeningShelfTests {

    private let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-000000000003")!

    private func entry(_ remoteID: String, kind: MediaKind = .podcast) -> MediaEntry {
        MediaEntry(
            id: MediaID(serverID: server, kind: kind, remoteID: remoteID),
            role: kind == .music ? .track : .episode,
            title: "Item \(remoteID)"
        )
    }

    private func snapshot(_ entries: [MediaEntry], index: Int, itemTime: TimeInterval = 0) -> PlaybackSnapshot {
        PlaybackSnapshot(entries: entries, index: index, itemTime: itemTime, updatedAt: Date())
    }

    private func progress(
        _ entry: MediaEntry, position: TimeInterval, duration: TimeInterval?
    ) -> LocalProgress {
        LocalProgress(
            id: entry.id, position: position, duration: duration,
            isFinished: false, updatedAt: Date()
        )
    }

    // MARK: - Which saved queues get offered

    /// The launch case, and the one that was reported.
    ///
    /// `AppServices.restoreLastPlayed` cues the newest snapshot at startup, so
    /// after a cold launch the album is *loaded in the player*. An earlier cut
    /// hid the card for whatever the player held, which meant the album was on
    /// the shelf every time except the one time a listener had just opened the
    /// app to find it — and then appeared as soon as they played a podcast.
    /// Reported as "the album stays in the mini player but not on the home
    /// page… when you then play a podcast, only then does it appear".
    ///
    /// Expressed as "nothing about the transport is an argument": there is no
    /// way to tell this function what is playing, which is the guarantee.
    @Test("A cued album is still offered on the shelf")
    func offersTheCuedItem() {
        let album = (1...12).map { entry("tr-\($0)", kind: .music) }
        let cued = snapshot(album, index: 5)

        let offered = HomeStore.ContinueListening.resumables([cued]) { _ in false }

        #expect(offered.count == 1)
        #expect(offered.first?.current?.id == album[5].id)
    }

    @Test("Every kind's saved queue is offered, in the order given")
    func offersEveryKind() {
        let album = snapshot((1...4).map { entry("tr-\($0)", kind: .music) }, index: 1)
        let show = snapshot([entry("ep-1")], index: 0)

        let offered = HomeStore.ContinueListening.resumables([show, album]) { _ in false }

        #expect(offered.map { $0.current?.id.kind } == [.podcast, .music])
    }

    /// A shelf called Continue listening should not offer something there is
    /// nothing left of — the same rule the shelf's own rows already follow.
    @Test("Something already finished is not offered")
    func dropsFinishedItems() {
        let album = (1...4).map { entry("tr-\($0)", kind: .music) }
        let show = [entry("ep-1")]
        let finishedEpisode = snapshot(show, index: 0)
        let unfinishedAlbum = snapshot(album, index: 2)

        let offered = HomeStore.ContinueListening.resumables(
            [finishedEpisode, unfinishedAlbum]
        ) { $0 == show[0].id }

        #expect(offered.map { $0.current?.id.kind } == [.music])
    }

    @Test("A snapshot with nothing addressable is not offered")
    func dropsUnusableSnapshots() {
        let offered = HomeStore.ContinueListening.resumables([snapshot([], index: 0)]) { _ in false }
        #expect(offered.isEmpty)
    }

    // MARK: - Not showing the same thing twice

    /// The case that makes this rule necessary: a podcast episode is in the
    /// shelf because it has a stored position *and* in the snapshot because it
    /// was the last thing playing. Two identical covers side by side, one
    /// restoring the saved queue and one starting the episode alone.
    @Test("The resumed item is not also drawn as an ordinary row")
    func dropsTheResumedRow() {
        let episodes = [entry("ep-1"), entry("ep-2"), entry("ep-3")]
        let resumed = snapshot(episodes, index: 1)

        let rows = HomeStore.ContinueListening.entries(episodes, excluding: [resumed])

        #expect(rows.map(\.id.remoteID) == ["ep-1", "ep-3"])
    }

    @Test("With nothing to resume the shelf is untouched")
    func keepsEverythingWithoutASnapshot() {
        let episodes = [entry("ep-1"), entry("ep-2")]
        #expect(
            HomeStore.ContinueListening.entries(episodes, excluding: []).map(\.id.remoteID)
                == ["ep-1", "ep-2"]
        )
    }

    /// The ordinary music case: what is being resumed is not on this shelf at
    /// all, because the shelf is spoken word only. Nothing should be removed.
    @Test("Resuming music removes nothing from a spoken-word shelf")
    func keepsEverythingWhenResumingSomethingElse() {
        let episodes = [entry("ep-1"), entry("ep-2")]
        let album = (1...5).map { entry("tr-\($0)", kind: .music) }
        let resumed = snapshot(album, index: 2)

        #expect(
            HomeStore.ContinueListening.entries(episodes, excluding: [resumed]).map(\.id.remoteID)
                == ["ep-1", "ep-2"]
        )
    }

    /// A snapshot whose index no longer addresses anything has no current item,
    /// so there is nothing to match against and nothing to drop.
    @Test("An unusable snapshot removes nothing")
    func keepsEverythingForAnUnusableSnapshot() {
        let episodes = [entry("ep-1")]
        let broken = snapshot([], index: 0)
        #expect(broken.current == nil)
        #expect(HomeStore.ContinueListening.entries(episodes, excluding: [broken]).count == 1)
    }

    // MARK: - What the card's third line says

    @Test("A resumed album says where in the album it is")
    func showsTrackPositionForMusic() {
        let album = (1...36).map { entry("tr-\($0)", kind: .music) }
        let resumed = snapshot(album, index: 16)

        #expect(
            HomeStore.ContinueListening.detail(for: resumed, progress: nil) == "Track 17 of 36"
        )
    }

    /// `trackNumber` is set for **any** queue of more than one item, not just an
    /// album — so without this the shelf would have replaced a podcast's
    /// "2h 50m left" with "Track 3 of 8", which is both less useful and unlike
    /// every card beside it.
    @Test("A stored position beats the queue position")
    func defersToRemainingTimeWhenThereIsAPosition() {
        let episodes = (1...8).map { entry("ep-\($0)") }
        let resumed = snapshot(episodes, index: 2)
        let stored = progress(episodes[2], position: 600, duration: 10_800)

        #expect(HomeStore.ContinueListening.detail(for: resumed, progress: stored) == nil)
    }

    /// A position with no duration cannot produce a remaining time, so the card
    /// would show nothing useful — the queue position is better than silence.
    @Test("A position with no duration still falls back to the queue position")
    func usesQueuePositionWhenDurationIsUnknown() {
        let episodes = (1...8).map { entry("ep-\($0)") }
        let resumed = snapshot(episodes, index: 2)
        let stored = progress(episodes[2], position: 600, duration: nil)

        #expect(
            HomeStore.ContinueListening.detail(for: resumed, progress: stored) == "Track 3 of 8"
        )
    }

    /// One item is not a queue, and "Track 1 of 1" is noise.
    @Test("A single item says nothing about its position")
    func saysNothingForASingleItem() {
        let resumed = snapshot([entry("tr-1", kind: .music)], index: 0)
        #expect(HomeStore.ContinueListening.detail(for: resumed, progress: nil) == nil)
    }
}
