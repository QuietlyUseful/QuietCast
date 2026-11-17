import Foundation
import Testing
@testable import QuietCastCore

/// A downloaded audiobook that is missing a part or two must still play, from
/// disk, with no server — the parts it has, at the right positions.
///
/// Reported (again) 2026-11-13: a Harry Potter audiobook downloaded over wifi,
/// two of its thirty-eight parts gone from disk by the time it was resumed in
/// the car. The listener was eleven hours in, at a part that *was* present, yet
/// the book "showed blank in the resuming page", "nothing happened" when
/// tapped, and it was "clearly trying to connect to the server" — in a tunnel,
/// where that waits two minutes on `waitsForConnectivity` and never answers.
///
/// The cause was that the whole offline stack asked `state.isPlayableOffline`,
/// which is true only for a *fully* downloaded `.completed` book. One missing
/// part turned `.partial`, and `offlineItem` returned `nil`, so playback fell
/// through to the server, resume awaited `connectAll()`, and the book dropped
/// out of the Resume list. The audio on the phone was never touched. This is
/// the same class as §3.51/§3.58, which fixed resolver *order* but left the
/// all-or-nothing gate in place.
private let bookID = MediaID(
    serverID: UUID(uuidString: "B6F69D46-02A9-4B89-8931-0787A08DCB25")!,
    kind: .audiobook,
    remoteID: "5f11f5a5-1ae7-4371-8bf9-fc30c35a84ef"
)

private func temporaryRoot() -> URL {
    URL.temporaryDirectory.appending(path: "quietcast-partial-\(UUID().uuidString)")
}

/// Installs a four-part book with part 2 missing: parts 0, 1 and 3 are on disk,
/// part 2 failed and has no file. `reconcile`/a failed transfer leaves exactly
/// this shape, and part 3 sits *after* the hole — the case that strands the
/// listener if "offline" means "contiguous from the start".
@MainActor
private func installPartialBook(in store: DownloadStore) async throws {
    let durations: [TimeInterval] = [100, 100, 100, 100]
    var offset: TimeInterval = 0
    var parts: [DownloadPart] = []
    for (index, duration) in durations.enumerated() {
        parts.append(DownloadPart(
            index: index,
            startOffset: offset,
            duration: duration,
            fileName: "part-\(index).mp3"
        ))
        offset += duration
    }
    parts[0].state = .completed
    parts[0].downloadedBytes = 4_096
    parts[1].state = .completed
    parts[1].downloadedBytes = 4_096
    parts[2].state = .failed(reason: "Server unreachable")
    parts[3].state = .completed
    parts[3].downloadedBytes = 4_096

    let manifest = DownloadManifest(id: bookID, title: "Harry Potter", parts: parts)
    await store.save(manifest)

    let folder = store.directory(for: bookID)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for index in [0, 1, 3] {
        try Data(repeating: 7, count: 4_096).write(to: folder.appending(path: "part-\(index).mp3"))
    }
}

@Suite("A partially-downloaded book plays offline")
@MainActor
struct PartialDownloadOfflineTests {

    @Test("offlineItem builds from the parts on disk, not only from a whole book")
    func partialBookResolvesOffline() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        try await installPartialBook(in: store)

        // The precondition the old code hinged on, so the regression is legible:
        // the book is NOT fully downloaded.
        #expect(await store.manifest(for: bookID)?.state == .partial(completedParts: 3, totalParts: 4))

        let manager = DownloadManager(
            store: store,
            sessionIdentifier: "quietcast.tests.partial.\(UUID().uuidString)"
        )
        await manager.refresh()

        // The whole point: a server is never asked, and an item comes back.
        let item = await manager.offlineItem(for: bookID)
        let offline = try #require(item, "a partial book must still resolve from disk")

        // Only the present parts, each from disk, at their real offsets — so the
        // part after the hole (index 3, at 300s) is reachable, not stranded.
        #expect(offline.timeline.parts.map(\.index) == [0, 1, 3])
        let allLocal = offline.timeline.parts.allSatisfy { $0.source.isLocal }
        #expect(allLocal)
        #expect(offline.timeline.duration == 400)

        // Resuming eleven-hours-in lands on a present part, from disk.
        let located = try #require(offline.timeline.locate(350))
        #expect(located.part.index == 3)
        #expect(located.part.source.isLocal)
    }

    @Test("canPlayOffline is true for a partial book, so resume does not wait on a server")
    func partialBookCountsAsPlayableOffline() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        try await installPartialBook(in: store)

        let manager = DownloadManager(
            store: store,
            sessionIdentifier: "quietcast.tests.partial.\(UUID().uuidString)"
        )
        await manager.refresh()

        // Not "fully downloaded", but "has audio to start from" — the two the
        // resume gate must tell apart.
        #expect(manager.isDownloaded(bookID) == false)
        #expect(manager.canPlayOffline(bookID) == true)
    }

    @Test("A completed part whose file has vanished is not handed to the player")
    func missingFileIsNotOffered() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        try await installPartialBook(in: store)

        // The exact state that stranded the drive: the manifest says part 1 is
        // completed, but its file is gone from disk — iOS swept it, a write
        // never landed. (Part 2 was already missing; mark it "completed" too so
        // the ONLY thing keeping it out is the absent file, not its state.)
        await store.update(bookID) { manifest in
            manifest.parts[2].state = .completed
            return true
        }
        try FileManager.default.removeItem(at: store.directory(for: bookID).appending(path: "part-1.mp3"))

        let manager = DownloadManager(
            store: store,
            sessionIdentifier: "quietcast.tests.partial.\(UUID().uuidString)"
        )
        await manager.refresh()

        let item = try #require(await manager.offlineItem(for: bookID))
        // Parts 1 and 2 are "completed" in the manifest but have no file on
        // disk, so neither is handed to the player — it never opens a dead URL.
        // Only parts 0 and 3, which really are on disk, remain.
        #expect(item.timeline.parts.map(\.index) == [0, 3])
    }
}
