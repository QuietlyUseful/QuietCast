import Foundation
import Testing
@testable import QuietCastCore

/// A store file this build cannot use is kept, not written over
/// (pre-submission hardening CC9).
///
/// Each store read its file with `try?` and started empty on any failure, so
/// the next save replaced a file it had not understood: every download
/// record, every unsent position, or `last-played.json`, the only record of
/// where a listener was in an album.
@Suite("Unreadable store files")
@MainActor
struct StoreFileTests {

    private let garbage = Data("{\"version\": 999, \"from\": \"a newer build\", \"manifests\": {}}".utf8)

    private func directory() throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "qc-storefile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Every file beside `url` that was set aside, with its bytes.
    private func setAside(beside url: URL) throws -> [Data] {
        try FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(url.lastPathComponent + ".unreadable-") }
            .map { try Data(contentsOf: $0) }
    }

    @Test("Saved queues from a file this build cannot read are kept beside the new one")
    func lastPlayedKept() throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "last-played.json")
        try garbage.write(to: file)

        let store = PlaybackSnapshotStore(directory: folder)
        let entry = MediaEntry(id: MediaID(serverID: UUID(), kind: .music, remoteID: "tr-1"), role: .track, title: "Halflight")
        store.save(PlaybackSnapshot(queue: PlaybackQueue(entries: [entry], startingAt: 0), itemTime: 12, updatedAt: Date()))

        #expect(try setAside(beside: file) == [garbage], "the file was written over")
        #expect(PlaybackSnapshotStore(directory: folder).snapshot(for: .music) != nil, "the new save was lost")
    }

    @Test("Positions from a file this build cannot read are kept beside the new one")
    func progressKept() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "quietcast-progress.json")
        try garbage.write(to: file)

        let store = ProgressStore(directory: folder)
        await store.record(MediaID(serverID: UUID(), kind: .audiobook, remoteID: "bk"), position: 60, duration: 600)

        #expect(try setAside(beside: file) == [garbage], "the file was written over")
        #expect(await ProgressStore(directory: folder).all().count == 1)
    }

    @Test("Download records from a file this build cannot read are kept beside the new one")
    func downloadsKept() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "QuietCastDownloads/manifests.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try garbage.write(to: file)

        let store = DownloadStore(rootDirectory: folder)
        let manifest = DownloadManifest(
            id: MediaID(serverID: UUID(), kind: .music, remoteID: "album"),
            title: "Album",
            parts: [DownloadPart(index: 0, startOffset: 0, duration: 60, fileName: "0.mp3")]
        )
        await store.save(manifest)

        #expect(try setAside(beside: file) == [garbage], "the file was written over")
        #expect(await DownloadStore(rootDirectory: folder).manifest(for: manifest.id) != nil)
    }

    @Test("A file that is simply not there is a first launch, and nothing is set aside")
    func missingIsNotUnreadable() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ProgressStore(directory: folder)
        await store.record(MediaID(serverID: UUID(), kind: .audiobook, remoteID: "bk"), position: 60, duration: 600)
        #expect(try setAside(beside: folder.appending(path: "quietcast-progress.json")).isEmpty)
    }
}
