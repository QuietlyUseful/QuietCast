import Foundation
import Testing
@testable import QuietCastCore

private func entry(_ title: String, kind: MediaKind) -> MediaEntry {
    MediaEntry(
        id: MediaID(serverID: UUID(), kind: kind, remoteID: title),
        role: kind == .music ? .track : .book,
        title: title
    )
}

private func snapshot(
    kind: MediaKind,
    count: Int = 11,
    index: Int = 5,
    itemTime: TimeInterval = 252
) -> PlaybackSnapshot {
    PlaybackSnapshot(
        entries: (1...count).map { entry("Track \($0)", kind: kind) },
        index: index,
        itemTime: itemTime,
        updatedAt: Date()
    )
}

/// Picking an album back up the morning after.
///
/// Navidrome stores no playback position and never will, so `last-played.json`
/// is the only record that exists of where an album got to. Every restore path
/// used to discard the position half of it and restart the track.
@Suite("Resuming a music position")
struct ResumeMusicPositionTests {

    /// The bug this was written for. Against the old code `resumeOffset` did not
    /// exist and every caller passed nothing, so this is 0 rather than 252.
    @Test("Music resumes at the saved position in the track")
    func musicKeepsItsPosition() {
        let music = snapshot(kind: .music, itemTime: 252)
        #expect(music.resumeOffset == 252)
    }

    /// The other half, and the one that would be a regression rather than a fix.
    ///
    /// Books and podcasts have a real server-side position that
    /// `ProgressCoordinator` pulls, possibly set on another device since this
    /// phone last saw the item. Handing the coordinator this snapshot's local
    /// `itemTime` instead would override that newer value with an older one —
    /// turning a working cross-device resume into a rewind. `nil` means "you
    /// decide".
    @Test("Spoken word defers to the server, not to this snapshot", arguments: [MediaKind.audiobook, .podcast])
    func spokenWordDefersToTheCoordinator(kind: MediaKind) {
        let spoken = snapshot(kind: kind, itemTime: 4_200)
        #expect(spoken.resumeOffset == nil)
    }

    @Test("An unusable snapshot offers no offset at all")
    func unusableSnapshotHasNoOffset() {
        let empty = PlaybackSnapshot(entries: [], index: 0, itemTime: 90, updatedAt: Date())
        #expect(empty.resumeOffset == nil)
    }

    @Test("Track position is 1-based and counted against the restored queue")
    func trackNumbering() {
        let album = snapshot(kind: .music, count: 11, index: 5)
        #expect(album.trackNumber == 5 + 1)
        #expect(album.trackCount == 11)
    }

    /// "Track 1 of 1" is noise, so a single-item queue says nothing.
    @Test("A single-item queue has no track number to show")
    func singleItemHasNoNumber() {
        let one = snapshot(kind: .music, count: 1, index: 0)
        #expect(one.trackNumber == nil)
    }

    /// The card prints "4:12 in" only when that means something.
    @Test(
        "A position is only worth showing once it is past the top of the track",
        arguments: [
            (0.0, false),
            (5.0, false),
            (29.0, false),
            (30.0, true),
            (252.0, true)
        ]
    )
    func significantOffsets(itemTime: TimeInterval, expected: Bool) {
        let music = snapshot(kind: .music, itemTime: itemTime)
        #expect(music.hasSignificantOffset == expected)
    }

    /// Spoken word never shows one, whatever the number, because `resumeOffset`
    /// is `nil` for it and the card would be quoting a figure the app is about
    /// to disagree with.
    @Test("Spoken word never shows a position on the card")
    func spokenWordShowsNoOffset() {
        #expect(snapshot(kind: .audiobook, itemTime: 4_200).hasSignificantOffset == false)
    }

    /// Trimming a long queue keeps the position pointing at the same track, so
    /// the offset still belongs to the item it was recorded against.
    @Test("A trimmed queue still resumes the track it was saved on")
    func trimmingKeepsTheRightTrack() {
        let long = PlaybackSnapshot(
            entries: (1...900).map { entry("Track \($0)", kind: .music) },
            index: 700,
            itemTime: 61,
            updatedAt: Date()
        )
        #expect(long.entries.count == PlaybackSnapshot.maximumEntries)
        #expect(long.current?.title == "Track 701")
        #expect(long.resumeOffset == 61)
    }
}
