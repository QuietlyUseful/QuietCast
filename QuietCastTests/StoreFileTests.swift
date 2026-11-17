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

/// A store file the system will not let the app read **yet** (§3.91): a
/// background launch before the phone's first unlock. It used to be moved
/// aside like a damaged one, and nothing reads a set-aside file back.
@Suite("Store files that are locked at launch")
@MainActor
struct LockedStoreFileTests {
    private func directory() throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "qc-locked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func lock(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
    }

    private func unlock(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    }

    private func names(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path)
    }

    @Test("Positions locked at launch are left in place, and read once they can be")
    func progressSurvivesALockedLaunch() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let book = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book")
        let episode = MediaID(serverID: book.serverID, kind: .podcast, remoteID: "show", subID: "ep")
        await ProgressStore(directory: folder).record(book, position: 4_000, duration: 40_000)
        let file = folder.appending(path: "quietcast-progress.json")

        try lock(file)
        let launched = ProgressStore(directory: folder)
        #expect(try names(in: folder) == ["quietcast-progress.json"], "the locked file was moved aside")
        // Recorded while locked: kept in memory, not written over the file.
        await launched.record(episode, position: 30, duration: 600)

        try unlock(file)
        #expect(await launched.progress(for: book)?.position == 4_000, "the book's place was lost")
        #expect(await launched.progress(for: episode)?.position == 30)
        await launched.record(episode, position: 40, duration: 600)

        let relaunched = ProgressStore(directory: folder)
        #expect(await relaunched.progress(for: book)?.position == 4_000)
        #expect(await relaunched.progress(for: episode)?.position == 40)
    }

    @Test("Download records locked at launch are left in place, and read once they can be")
    func downloadsSurviveALockedLaunch() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book")
        let part = DownloadPart(index: 0, startOffset: 0, duration: 100, fileName: "part-0.mp3")
        await DownloadStore(rootDirectory: folder).save(DownloadManifest(id: id, title: "Book", parts: [part]))
        let file = folder.appending(path: "QuietCastDownloads/manifests.json")

        try lock(file)
        let launched = DownloadStore(rootDirectory: folder)
        #expect(await launched.all().isEmpty)
        #expect(try names(in: file.deletingLastPathComponent()).allSatisfy { !$0.contains("unreadable") })

        try unlock(file)
        await launched.reconcile()
        #expect(await launched.manifest(for: id) != nil, "every download record was lost to a locked launch")
    }

    @Test("Saved queues locked at launch are left in place, and read once they can be")
    func queuesSurviveALockedLaunch() throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let track = MediaEntry(id: MediaID(serverID: UUID(), kind: .music, remoteID: "tr-1"), role: .track, title: "Halflight")
        PlaybackSnapshotStore(directory: folder)
            .save(PlaybackSnapshot(queue: PlaybackQueue(entries: [track], startingAt: 0), itemTime: 91, updatedAt: Date()))
        let file = folder.appending(path: "last-played.json")

        try lock(file)
        let launched = PlaybackSnapshotStore(directory: folder)
        #expect(launched.snapshot(for: .music) == nil)

        try unlock(file)
        #expect(launched.resumables.first?.itemTime == 91, "the album's place was lost to a locked launch")
        #expect(try names(in: folder) == ["last-played.json"])
    }
}
