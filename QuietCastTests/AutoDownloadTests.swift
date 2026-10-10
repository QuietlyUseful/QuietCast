import Foundation
import Testing
@testable import QuietCastCore

@Suite("Podcast auto-download")
@MainActor
struct AutoDownloadTests {

    private let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-000000000001")!

    private func episode(
        _ id: String = "ep-1",
        published: Date? = Date()
    ) -> MediaEntry {
        MediaEntry(
            id: MediaID(serverID: server, kind: .podcast, remoteID: "show", subID: id),
            role: .episode,
            title: "Episode",
            duration: 1_800,
            publishedAt: published
        )
    }

    private func progress(position: TimeInterval, isFinished: Bool = false) -> LocalProgress {
        LocalProgress(
            id: episode().id,
            position: position,
            duration: 1_800,
            isFinished: isFinished,
            updatedAt: Date()
        )
    }

    @Test("Takes episodes published since the last sweep")
    func takesNewEpisodes() {
        let lastWeek = Date().addingTimeInterval(-7 * 86_400)
        #expect(
            PodcastAutoDownloader.shouldDownload(
                episode(published: Date()),
                since: lastWeek,
                progress: nil,
                isDownloaded: false
            )
        )
    }

    @Test("Leaves episodes older than the last sweep")
    func skipsOldEpisodes() {
        // Otherwise switching this on would pull an entire back catalogue.
        let yesterday = Date().addingTimeInterval(-86_400)
        #expect(
            !PodcastAutoDownloader.shouldDownload(
                episode(published: Date().addingTimeInterval(-30 * 86_400)),
                since: yesterday,
                progress: nil,
                isDownloaded: false
            )
        )
    }

    @Test("Skips anything already downloaded")
    func skipsDownloaded() {
        #expect(
            !PodcastAutoDownloader.shouldDownload(
                episode(),
                since: nil,
                progress: nil,
                isDownloaded: true
            )
        )
    }

    @Test("Skips anything played or started")
    func skipsListened() {
        // Marking an episode played should stop it coming back.
        #expect(
            !PodcastAutoDownloader.shouldDownload(
                episode(),
                since: nil,
                progress: progress(position: 1_800, isFinished: true),
                isDownloaded: false
            )
        )
        #expect(
            !PodcastAutoDownloader.shouldDownload(
                episode(),
                since: nil,
                progress: progress(position: 600),
                isDownloaded: false
            )
        )
        // A few seconds in is a mis-tap, not listening.
        #expect(
            PodcastAutoDownloader.shouldDownload(
                episode(),
                since: nil,
                progress: progress(position: 5),
                isDownloaded: false
            )
        )
    }

    @Test("An episode with no date is taken only on a first sweep")
    func undatedEpisodes() {
        // With no date there is no way to tell new from old, so taking it every
        // sweep would re-queue for ever.
        #expect(
            PodcastAutoDownloader.shouldDownload(
                episode(published: nil), since: nil, progress: nil, isDownloaded: false
            )
        )
        #expect(
            !PodcastAutoDownloader.shouldDownload(
                episode(published: nil),
                since: Date().addingTimeInterval(-86_400),
                progress: nil,
                isDownloaded: false
            )
        )
    }

    @Test("Shows themselves are never downloaded")
    func skipsNonPlayable() {
        let show = MediaEntry(
            id: MediaID(serverID: server, kind: .podcast, remoteID: "show"),
            role: .podcast,
            title: "Field Notes"
        )
        #expect(
            !PodcastAutoDownloader.shouldDownload(
                show, since: nil, progress: nil, isDownloaded: false
            )
        )
    }
}
