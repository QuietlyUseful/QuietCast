import Foundation
import Testing
@testable import QuietCastCore

/// The Watch's cover is found the way the lock screen's is (pre-submission
/// hardening R6).
///
/// The Watch had a resolver of its own that left `.remote` unresolved,
/// "exactly as `NowPlayingPresenter` does", which stopped being true when
/// §3.45 gave the presenter the server store's resolver. A downloaded
/// playlist's tracks carry `.remote`, so the Watch showed its grey square for
/// them while the lock screen and the car drew the cover: the §3.45 fault in
/// a third place.
@Suite("Watch cover")
struct WatchCoverTests {
    private let serverID = UUID()
    private let picture = Data([0xFF, 0xD8, 0xFF])

    private func item(_ artwork: ArtworkRef) -> PlaybackItem {
        PlaybackItem(
            id: MediaID(serverID: serverID, kind: .music, remoteID: "track-1"),
            title: "A track",
            artwork: artwork,
            timeline: .single(duration: 60, source: .remote(URL(string: "https://music.example.test/s")!))
        )
    }

    @Test("A cover token is resolved through the app's resolver, as on the lock screen")
    func resolvesACoverToken() async {
        let album = MediaID(serverID: serverID, kind: .music, remoteID: "al-7")
        let cover = URL(string: "https://music.example.test/rest/getCoverArt.view?id=al-7")!
        let picture = picture
        let found = await PhoneWatchConnectivityCoordinator.firstCover(
            for: item(.remote(album)),
            resolve: { $0 == .remote(album) ? cover : nil },
            fetch: { $0 == cover ? picture : nil }
        )
        #expect(found == picture)
    }

    @Test("A playlist cover that gives nothing falls back to the track's own, as on the lock screen")
    func fallsBackToTheTracksOwnCover() async {
        let playlist = MediaID(serverID: serverID, kind: .music, remoteID: "pl-1")
        let track = item(.remote(playlist))
        let dead = URL(string: "https://music.example.test/rest/getCoverArt.view?id=pl-1")!
        let sleeve = URL(string: "https://music.example.test/rest/getCoverArt.view?id=track-1")!
        let picture = picture
        let found = await PhoneWatchConnectivityCoordinator.firstCover(
            for: track,
            resolve: { $0 == .remote(playlist) ? dead : ($0 == .remote(track.id) ? sleeve : nil) },
            fetch: { $0 == sleeve ? picture : nil }
        )
        #expect(found == picture)
    }

    @Test("A cover already on the device is used, and nothing else is asked")
    func usesALocalCoverFirst() async {
        let file = URL(filePath: "/tmp/cover.jpg")
        let picture = picture
        let found = await PhoneWatchConnectivityCoordinator.firstCover(
            for: item(.local(file)),
            resolve: { _ in
                Issue.record("asked to resolve a fallback when the first cover was there")
                return nil
            },
            fetch: { $0 == file ? picture : nil }
        )
        #expect(found == picture)
        #expect(await PhoneWatchConnectivityCoordinator.firstCover(
            for: item(.none), resolve: { _ in nil }, fetch: { _ in Data() }
        ) == nil)
    }
}
