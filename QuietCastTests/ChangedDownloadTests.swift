import Foundation
import Testing
@testable import QuietCastCore

/// A download whose book has different files on the server now
/// (state-of-the-app §3.91). Parts are fetched and swapped in by index, so
/// once the server's files change, an index names different audio.
@Suite("A download whose files changed on the server")
@MainActor
struct ChangedDownloadTests {
    private let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book")

    private func timeline(_ durations: [TimeInterval]) -> Timeline {
        Timeline(sequentialDurations: durations.enumerated().map { index, duration in
            (duration, SourceRef.remote(URL(string: "https://books.example.test/\(index).mp3")!))
        })
    }

    private func manifest(_ durations: [TimeInterval]) -> DownloadManifest {
        var manifest = DownloadManifest.make(
            for: PlaybackItem(id: id, title: "Book", timeline: timeline(durations))
        )
        for index in manifest.parts.indices {
            manifest.parts[index].state = .completed
            manifest.parts[index].fileName = "part-\(index).mp3"
            manifest.parts[index].downloadedBytes = 4_096
        }
        return manifest
    }

    private func install(_ manifest: DownloadManifest, in store: DownloadStore) async throws {
        await store.save(manifest)
        let folder = store.directory(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for part in manifest.parts {
            try Data(repeating: 7, count: 4_096).write(to: folder.appending(path: part.fileName))
        }
    }

    @Test("The same files match, give or take a server's rounding")
    func sameFilesMatch() {
        #expect(manifest([100, 200, 300]).matches(timeline([100.4, 199.8, 300])))
    }

    @Test("A file removed, or a different length, does not match")
    func changedFilesDoNotMatch() {
        #expect(!manifest([100, 100, 200, 300]).matches(timeline([100, 200, 300])))
        #expect(!manifest([100, 200, 300]).matches(timeline([100, 260, 300])))
    }

    @Test("Downloaded files are not played in the slots of a book that has changed")
    func changedBookIsNotLocalised() async throws {
        let root = URL.temporaryDirectory.appending(path: "quietcast-changed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        // Downloaded when the book had a duplicate first file.
        try await install(manifest([100, 100, 200, 300]), in: store)
        let manager = DownloadManager(store: store, sessionIdentifier: "quietcast.tests.changed.\(UUID().uuidString)")
        await manager.refresh()

        let now = PlaybackItem(id: id, title: "Book", timeline: timeline([100, 200, 300]))
        let localised = await manager.localise(now)

        #expect(localised.timeline.parts.allSatisfy { !$0.source.isLocal },
                "a file from the old layout was put where the new layout has a different one")
    }

    @Test("A book that has not changed still plays from its files")
    func unchangedBookIsLocalised() async throws {
        let root = URL.temporaryDirectory.appending(path: "quietcast-changed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        try await install(manifest([100, 200, 300]), in: store)
        let manager = DownloadManager(store: store, sessionIdentifier: "quietcast.tests.changed.\(UUID().uuidString)")
        await manager.refresh()

        let localised = await manager.localise(PlaybackItem(id: id, title: "Book", timeline: timeline([100, 200, 300])))
        #expect(localised.timeline.isFullyLocal)
    }

    @Test("Starting it again keeps the listener's Keep and removes the old audio")
    func replacingStartsAfresh() async throws {
        let root = URL.temporaryDirectory.appending(path: "quietcast-changed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        var old = manifest([100, 100, 200, 300])
        old.isKept = true
        try await install(old, in: store)
        let folder = store.directory(for: id)

        var fresh = DownloadManifest.make(for: PlaybackItem(id: id, title: "Book", timeline: timeline([100, 200, 300])))
        fresh.isKept = old.isKept
        await store.replaceChanged(fresh)

        let stored = try #require(await store.manifest(for: id))
        #expect(stored.parts.count == 3)
        #expect(stored.parts.allSatisfy { !$0.state.isCompleted })
        #expect(stored.isKept)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "part-3.mp3").path),
                "audio from the old layout was left to be taken for the new one's")
    }
}
