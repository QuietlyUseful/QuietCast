import Testing
import Foundation
@testable import QuietCastCore

@Suite("What the widgets draw (1.3 F6)")
struct WidgetSnapshotTests {
    private let server = UUID()

    private func saved(_ kind: MediaKind, _ name: String, at time: TimeInterval = 0, updated: TimeInterval) -> PlaybackSnapshot {
        let role: MediaEntry.Role = switch kind {
        case .music: .track
        case .audiobook: .book
        case .podcast: .episode
        }
        let entry = MediaEntry(
            id: MediaID(serverID: server, kind: kind, remoteID: name),
            role: role, title: name, subtitle: "By someone", duration: 3_600
        )
        return PlaybackSnapshot(entries: [entry], index: 0, itemTime: time, updatedAt: Date(timeIntervalSince1970: updated))
    }

    private func place(_ snapshot: PlaybackSnapshot, _ position: TimeInterval, finished: Bool = false) -> LocalProgress {
        LocalProgress(id: snapshot.current!.id, position: position, duration: 3_600, isFinished: finished, updatedAt: Date())
    }

    @Test("Continue listening is the saved queues, newest first, with how far through each is")
    func listsSavedQueues() {
        let book = saved(.audiobook, "Book", updated: 100)
        let album = saved(.music, "Track", at: 42, updated: 300)
        let snapshot = WidgetPublisher.snapshot(
            snapshots: [book, album],
            progress: { $0 == book.current?.id ? place(book, 900) : nil },
            loaded: nil,
            isPlaying: false
        )
        #expect(snapshot.continueListening.map(\.kind) == ["music", "audiobook"])
        #expect(snapshot.continueListening[1].fraction == 0.25)
        #expect(snapshot.continueListening[1].secondsLeft == 2_700)
        #expect(snapshot.continueListening[0].fraction == nil, "music keeps no place, and was drawn with a bar")
        #expect(snapshot.nowPlaying == nil)
        #expect(!snapshot.isPlaying)
        #expect(snapshot.headline?.kind == "music")
    }

    @Test("Something finished is not offered, as on Home")
    func leavesOutTheFinished() {
        let book = saved(.audiobook, "Book", updated: 100)
        let snapshot = WidgetPublisher.snapshot(
            snapshots: [book],
            progress: { _ in place(book, 3_600, finished: true) },
            loaded: nil,
            isPlaying: false
        )
        #expect(snapshot.continueListening.isEmpty)
        #expect(snapshot.headline == nil)
    }

    @Test("What is loaded is drawn from the player's clock, not the saved file's")
    func loadedItemUsesThePlayersClock() {
        let book = saved(.audiobook, "Book", at: 10, updated: 100)
        let item = PlaybackItem(
            id: book.current!.id, title: "Book", subtitle: "By someone", duration: 3_600,
            timeline: .single(duration: 3_600, source: .remote(URL(string: "https://example.test/b.mp3")!))
        )
        let snapshot = WidgetPublisher.snapshot(
            snapshots: [book],
            progress: { _ in place(book, 10) },
            loaded: (item, 1_800, 3_600),
            isPlaying: true,
            coverFile: { WidgetPublisher.coverFileName(for: $0) }
        )
        #expect(snapshot.nowPlaying?.elapsed == 1_800)
        #expect(snapshot.continueListening.first?.elapsed == 1_800, "the same book, at two different places")
        #expect(snapshot.isPlaying)
        #expect(snapshot.nowPlaying?.coverFile?.hasPrefix("cover-") == true)
        #expect(snapshot.nowPlaying?.coverFile?.contains(book.current!.id.remoteID) == false, "the server's id is in a file name")
    }

    @Test("A bar that moves while playing runs from the item's start to its end at the speed playing")
    func playingInterval() {
        var snapshot = WidgetSnapshot(
            nowPlaying: .init(kind: "audiobook", title: "Book", elapsed: 600, duration: 3_600),
            isPlaying: true
        )
        let now = Date(timeIntervalSince1970: 10_000)
        snapshot.writtenAt = now
        snapshot.speed = 2
        let interval = snapshot.playingInterval
        #expect(interval?.lowerBound == now.addingTimeInterval(-300))
        #expect(interval?.upperBound == now.addingTimeInterval(1_500))

        snapshot.isPlaying = false
        #expect(snapshot.playingInterval == nil, "paused, and the bar would have kept moving")
    }

    @Test("The file a widget reads is the file the app wrote; none at all reads as nothing to show")
    func roundTripsThroughTheSharedFolder() throws {
        let directory = URL.temporaryDirectory.appending(path: "qc-widget-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(WidgetSnapshot.load(from: directory) == WidgetSnapshot())
        #expect(WidgetSnapshot.load(from: nil) == WidgetSnapshot())

        var written = WidgetSnapshot(
            continueListening: [.init(kind: "podcast", title: "Episode", subtitle: "Show", elapsed: 5, duration: 50, coverFile: "cover-1.jpg")],
            isPlaying: false
        )
        written.writtenAt = Date(timeIntervalSince1970: 1_000)
        try written.write(to: directory)
        #expect(WidgetSnapshot.load(from: directory) == written)
    }

    @Test("A widget's link names a kind, and nothing else is taken for one")
    func links() throws {
        for kind in MediaKind.allCases {
            #expect(WidgetSnapshot.resumeKind(from: WidgetSnapshot.resumeURL(kind: kind.rawValue)) == kind.rawValue)
        }
        for other in ["quietcast://resume/video", "quietcast://settings/music", "https://resume/music", "quietcast://resume/"] {
            #expect(WidgetSnapshot.resumeKind(from: try #require(URL(string: other))) == nil, "\(other)")
        }
    }
}
