import Foundation
import Testing
@testable import QuietCastCore

/// A server's local `UUID` is the first field of every `MediaID` it mints, so it
/// is also the first field of the key every download on the device is filed
/// under. It used to change on every sign-in.
///
/// The visible result was reported as "even though I downloaded the album, it
/// was streaming it": the Downloads tab still listed 4.6GB of music, because it
/// reads manifests directly and never needs a server, while Library, Home,
/// Search and CarPlay all looked the tracks up under an id no manifest carried
/// any more. So every downloaded album quietly streamed, the player said
/// "Streaming from …", and the album screen offered to download tracks that
/// were already on the phone. Nothing failed; nothing said anything.
///
/// Two halves, and both are needed. `ServerStore` must stop changing the id, and
/// a device already in that state has to be put back — a fix that only helped
/// downloads made *after* it would leave this listener's library exactly as
/// broken as it was.
private let firstIdentity = UUID(uuidString: "AAAAAAAA-1111-2222-3333-444444444444")!
private let secondIdentity = UUID(uuidString: "BBBBBBBB-1111-2222-3333-444444444444")!

private func musicID(_ server: UUID, remote: String = "track-42") -> MediaID {
    MediaID(serverID: server, kind: .music, remoteID: remote)
}

private func temporaryRoot() -> URL {
    URL.temporaryDirectory.appending(path: "quietcast-identity-\(UUID().uuidString)")
}

/// A completed one-part download, with its audio actually on disk.
@discardableResult
private func installDownload(
    _ id: MediaID,
    in store: DownloadStore,
    title: String = "Exit Music",
    bytes: Int = 4_096
) async throws -> URL {
    var manifest = DownloadManifest(
        id: id,
        title: title,
        parts: [DownloadPart(index: 0, startOffset: 0, duration: 160, fileName: "part-0.flac")]
    )
    manifest.parts[0].state = .completed
    manifest.parts[0].downloadedBytes = Int64(bytes)
    manifest.completedAt = Date()
    await store.save(manifest)

    let folder = store.directory(for: id)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "part-0.flac")
    try Data(repeating: 3, count: bytes).write(to: file)
    return file
}

@Suite("Server identity migration")
struct ServerIdentityMigrationTests {

    // MARK: - The bug as it was reported

    @Test("A downloaded track plays from disk after the server's id changed under it")
    @MainActor
    func downloadSurvivesANewServerIdentity() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)

        // Downloaded under the identity the server had at the time.
        try await installDownload(musicID(firstIdentity), in: store)

        let manager = DownloadManager(
            store: store,
            sessionIdentifier: "quietcast.tests.identity.\(UUID().uuidString)"
        )

        // Signing in again gave the same server a new identity, so this is the
        // id Library now hands the player for the very same track.
        let current = musicID(secondIdentity)
        let streamed = PlaybackItem(
            id: current,
            title: "Exit Music",
            timeline: .single(
                duration: 160,
                source: .remote(URL(string: "https://music.example.test/rest/stream.view?id=track-42")!)
            )
        )

        await manager.adoptOrphanedServerIdentities(
            knownServerIDs: [secondIdentity],
            currentByKind: [.music: secondIdentity]
        )
        await manager.refresh()

        // The two things every screen asks, and the two that silently said no.
        #expect(manager.isDownloaded(current))
        let localised = await manager.localise(streamed)
        #expect(localised.timeline.parts[0].source.isLocal)
        #expect(await manager.offlineItem(for: current) != nil)

        // And the audio really is where the manifest now says it is — a
        // re-filed manifest pointing at a folder that never moved would be
        // worse than an orphaned one, because `reconcile` would blank every
        // part back to pending and fetch the lot again.
        let moved = store.directory(for: current).appending(path: "part-0.flac")
        #expect(FileManager.default.fileExists(atPath: moved.path))
        #expect(await store.manifest(for: current)?.parts[0].state == .completed)
        #expect(await store.manifest(for: musicID(firstIdentity)) == nil)
    }

    @Test("Re-filing survives the reconcile that follows it")
    func refiledDownloadSurvivesReconcile() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        try await installDownload(musicID(firstIdentity), in: store)

        await store.adoptOrphanedServerIdentities(
            knownServerIDs: [secondIdentity],
            currentByKind: [.music: secondIdentity]
        )
        // `refresh()` runs this immediately afterwards on every launch. It marks
        // a completed part pending when its file is missing, which is exactly
        // what a re-file that forgot the folder would look like.
        await store.reconcile()

        #expect(await store.manifest(for: musicID(secondIdentity))?.state.isPlayableOffline == true)
    }

    // MARK: - What it must refuse to do

    @Test("A download is left alone when its kind has more than one candidate server")
    func refusesWhenTheKindIsAmbiguous() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        try await installDownload(musicID(firstIdentity), in: store)

        // `soleServerIDByKind` reports nothing for an ambiguous kind, so the
        // store is never asked to choose. Attaching a listener's audio to the
        // wrong library is worse than leaving it where it is.
        let adopted = await store.adoptOrphanedServerIdentities(
            knownServerIDs: [secondIdentity],
            currentByKind: [:]
        )

        #expect(adopted == 0)
        #expect(await store.manifest(for: musicID(firstIdentity)) != nil)
    }

    @Test("A download whose server is still saved is not touched")
    func leavesLiveDownloadsAlone() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        try await installDownload(musicID(firstIdentity), in: store)

        let adopted = await store.adoptOrphanedServerIdentities(
            knownServerIDs: [firstIdentity, secondIdentity],
            currentByKind: [.music: secondIdentity]
        )

        #expect(adopted == 0)
        #expect(await store.manifest(for: musicID(firstIdentity)) != nil)
    }

    @Test("An orphan never overwrites a download the app has been maintaining")
    func refusesToOverwriteALiveManifest() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)

        // The same track, downloaded again after the orphaning. That copy is
        // the one the app has been keeping current; the orphan is stale.
        try await installDownload(musicID(firstIdentity), in: store, title: "Stale copy")
        try await installDownload(musicID(secondIdentity), in: store, title: "Exit Music")

        let adopted = await store.adoptOrphanedServerIdentities(
            knownServerIDs: [secondIdentity],
            currentByKind: [.music: secondIdentity]
        )

        #expect(adopted == 0)
        #expect(await store.manifest(for: musicID(secondIdentity))?.title == "Exit Music")
    }

    // MARK: - The other two stores keyed the same way

    @Test("A local position survives the server's id changing under it")
    func positionSurvivesANewServerIdentity() async throws {
        let directory = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProgressStore(directory: directory)

        let orphaned = MediaID(serverID: firstIdentity, kind: .audiobook, remoteID: "book-1")
        await store.record(orphaned, position: 4_820, duration: 39_000)

        await store.adoptOrphanedServerIdentities(
            knownServerIDs: [secondIdentity],
            currentByKind: [.audiobook: secondIdentity]
        )

        let current = orphaned.onServer(secondIdentity)
        #expect(await store.progress(for: current)?.position == 4_820)
        #expect(await store.progress(for: orphaned) == nil)
        // The outbox holds keys too. Left behind, it owes a push for an item
        // that cannot be addressed — the position recorded on a plane, never
        // sent.
        #expect(await store.pending().map(\.id) == [current])
    }

    @Test("A position already recorded under the live identity is not overwritten")
    func positionRefusesToOverwriteALiveEntry() async throws {
        let directory = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProgressStore(directory: directory)

        let orphaned = MediaID(serverID: firstIdentity, kind: .audiobook, remoteID: "book-1")
        let current = orphaned.onServer(secondIdentity)
        await store.record(orphaned, position: 60, duration: 39_000)
        await store.record(current, position: 4_820, duration: 39_000)

        let adopted = await store.adoptOrphanedServerIdentities(
            knownServerIDs: [secondIdentity],
            currentByKind: [.audiobook: secondIdentity]
        )

        #expect(adopted == 0)
        #expect(await store.progress(for: current)?.position == 4_820)
    }

    @Test("A saved queue comes back, covers and all")
    @MainActor
    func savedQueueSurvivesANewServerIdentity() throws {
        let directory = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PlaybackSnapshotStore(directory: directory)

        // §3.34: for music this file is the only record of where the album had
        // got to. An orphaned snapshot cannot resume at all — `resolveItem`
        // asks the live server for an id under a dead identity, and
        // `resolveOffline` finds no manifest.
        let cover = MediaID(serverID: firstIdentity, kind: .music, remoteID: "album-7")
        let entries = (1...3).map { number in
            MediaEntry(
                id: musicID(firstIdentity, remote: "track-\(number)"),
                role: .track,
                title: "Track \(number)",
                artwork: .remote(cover)
            )
        }
        store.save(PlaybackSnapshot(entries: entries, index: 1, itemTime: 79, updatedAt: Date()))

        store.adoptOrphanedServerIdentities(
            knownServerIDs: [secondIdentity],
            currentByKind: [.music: secondIdentity]
        )

        let restored = try #require(store.snapshot(for: .music))
        #expect(restored.entries.allSatisfy { $0.id.serverID == secondIdentity })
        #expect(restored.index == 1)
        #expect(restored.itemTime == 79)
        #expect(restored.current?.id.remoteID == "track-2")
        // The cover reference carries a `MediaID` of its own. Re-filing only
        // `id` would give a queue that plays and shows no artwork, because
        // `ServerStore.artworkURL` resolves `.remote` through its `serverID`.
        #expect(restored.current?.artwork == .remote(cover.onServer(secondIdentity)))
    }

    @Test("A saved queue is left alone when its server is still saved")
    @MainActor
    func savedQueueIsLeftAlone() throws {
        let directory = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PlaybackSnapshotStore(directory: directory)

        let entries = [
            MediaEntry(id: musicID(firstIdentity), role: .track, title: "Exit Music")
        ]
        store.save(PlaybackSnapshot(entries: entries, index: 0, itemTime: 79, updatedAt: Date()))

        let adopted = store.adoptOrphanedServerIdentities(
            knownServerIDs: [firstIdentity, secondIdentity],
            currentByKind: [.music: secondIdentity]
        )

        #expect(adopted == 0)
        #expect(store.snapshot(for: .music)?.current?.id.serverID == firstIdentity)
    }

    @Test("Only the kinds with a current server move")
    func movesOnlyTheKindsItCanPlace() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)

        let orphanedBook = MediaID(serverID: firstIdentity, kind: .audiobook, remoteID: "book-1")
        try await installDownload(musicID(firstIdentity), in: store)
        try await installDownload(orphanedBook, in: store, title: "Project Hail Mary")

        // Music has a server now; the audiobook server has not been signed in
        // to again, so its downloads stay where they are and stay listed.
        let adopted = await store.adoptOrphanedServerIdentities(
            knownServerIDs: [secondIdentity],
            currentByKind: [.music: secondIdentity]
        )

        #expect(adopted == 1)
        #expect(await store.manifest(for: musicID(secondIdentity)) != nil)
        #expect(await store.manifest(for: orphanedBook)?.title == "Project Hail Mary")
    }
}
