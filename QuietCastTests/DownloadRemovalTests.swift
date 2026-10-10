import Foundation
import Observation
import Testing
@testable import QuietCastCore

private let serverID = UUID(uuidString: "DDDDDDDD-1111-2222-3333-444444444444")!

private func trackManifest(_ index: Int, groupID: String?, bytes: Int64) -> DownloadManifest {
    var part = DownloadPart(
        index: 0,
        startOffset: 0,
        duration: 200,
        fileName: "part-0.mp3",
        state: .completed
    )
    part.downloadedBytes = bytes
    return DownloadManifest(
        id: MediaID(serverID: serverID, kind: .music, remoteID: "track-\(index)"),
        title: "Track \(index)",
        subtitle: "A Band",
        parts: [part],
        completedAt: Date(),
        groupID: groupID,
        groupTitle: "Long Drive",
        groupIndex: index,
        groupIsPlaylist: true
    )
}

/// Records every time `manifests` is published, and what it held just before.
///
/// `@Observable`'s `onChange` runs synchronously, from inside the mutation, and
/// before it lands — so the value read there is the *previous* one. That is
/// exactly what is wanted here: the question is what a list would have been
/// asked to draw, and the answer is one entry per publish. No `Task` hop, so
/// nothing can coalesce and hide the very thing being counted.
@MainActor
private final class ManifestWatcher {
    private(set) var publishedCounts: [Int] = []
    private let manager: DownloadManager

    init(_ manager: DownloadManager) {
        self.manager = manager
        observe()
    }

    private func observe() {
        withObservationTracking {
            _ = manager.manifests
        } onChange: { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.publishedCounts.append(self.manager.manifests.count)
                self.observe()
            }
        }
    }
}

@Suite("Removing downloads")
@MainActor
struct DownloadRemovalTests {

    private func makeManager(
        _ label: String,
        manifests: [DownloadManifest]
    ) async -> (DownloadManager, DownloadStore, URL) {
        let root = URL.temporaryDirectory.appending(path: "qc-\(label)-\(UUID().uuidString)")
        let store = DownloadStore(rootDirectory: root)
        for manifest in manifests {
            await store.save(manifest)
            try? await store.prepareDirectory(for: manifest.id)
            // Real bytes on disk, so `reconcile()` does not quietly mark every
            // part pending again and change the counts underneath the test.
            let file = store.directory(for: manifest.id).appending(path: "part-0.mp3")
            try? Data(repeating: 0, count: 8_192).write(to: file)
        }
        let downloads = DownloadManager(
            store: store,
            sessionIdentifier: "quietcast.tests.\(label).\(UUID().uuidString)"
        )
        await downloads.refresh()
        return (downloads, store, root)
    }

    /// The report this was written from: *"If I delete a playlist, there is a
    /// brief moment where you can see the track count decrease very quickly as
    /// it removes the playlist and it's not a good visual experience."*
    ///
    /// The cause was one publish per track. `manifests` is what
    /// `DownloadGrouping` runs over, so every publish redrew the album's row
    /// with one fewer track in it — the row counting itself down in front of
    /// somebody who had just asked for it to go.
    @Test("Removing a playlist redraws the list once, not once per track")
    func removalPublishesOnce() async {
        let tracks = (1...12).map { trackManifest($0, groupID: "playlist-1", bytes: 8_192) }
        let (downloads, _, root) = await makeManager("batch", manifests: tracks)
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(downloads.manifests.count == 12)
        let watcher = ManifestWatcher(downloads)

        await downloads.remove(tracks.map(\.id))

        // One publish takes the rows away; one more lands when `refresh()`
        // reconciles against the disk. What must never appear is a publish
        // holding 11, or 10, or 9 — a row still on screen with fewer tracks in
        // it than it had a moment ago.
        #expect(
            watcher.publishedCounts.allSatisfy { $0 == 12 || $0 == 0 },
            "the list was redrawn with a partly-removed playlist: \(watcher.publishedCounts)"
        )
        #expect(watcher.publishedCounts.count <= 2)
        #expect(downloads.manifests.isEmpty)
    }

    /// The optimistic half, on its own. Synchronous, so a view can put it inside
    /// `withAnimation` — a mutation on the far side of an `await` cannot be
    /// animated by the view that asked for it.
    @Test("Forgetting a group takes its rows and its bytes in the same step")
    func forgetIsAllOrNothing() async {
        let album = (1...5).map { trackManifest($0, groupID: "album-1", bytes: 1_000) }
        let loose = trackManifest(99, groupID: nil, bytes: 500)
        let (downloads, _, root) = await makeManager("forget", manifests: album + [loose])
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(downloads.bytesOnDisk == 5_500)

        downloads.forget(album.map(\.id))

        #expect(downloads.manifests.map(\.id) == [loose.id])
        // Exact, not an estimate: `totalBytesOnDisk` is this same sum, so the
        // footer does not visibly snap when `refresh()` lands behind it.
        #expect(downloads.bytesOnDisk == 500)
        #expect(DownloadGrouping.groups(from: downloads.manifests).count == 1)
    }

    /// Deleting a playlist must not take the track sitting next to it.
    @Test("Only what was asked for is removed")
    func leavesEverythingElseAlone() async {
        let album = (1...4).map { trackManifest($0, groupID: "album-1", bytes: 1_000) }
        let other = (5...6).map { trackManifest($0, groupID: "album-2", bytes: 1_000) }
        let (downloads, store, root) = await makeManager("scoped", manifests: album + other)
        defer { try? FileManager.default.removeItem(at: root) }

        await downloads.remove(album.map(\.id))

        let remaining = downloads.manifests.map(\.id.description).sorted()
        let expected = other.map(\.id.description).sorted()
        #expect(remaining == expected)
        #expect(await store.all().count == 2)
        // The files went with the manifests, not just the record of them.
        for manifest in album {
            let directory = store.directory(for: manifest.id)
            #expect(!FileManager.default.fileExists(atPath: directory.path))
        }
        for manifest in other {
            let directory = store.directory(for: manifest.id)
            #expect(FileManager.default.fileExists(atPath: directory.path))
        }
    }

    @Test("Removing nothing does nothing")
    func emptyRemovalIsANoOp() async {
        let album = (1...3).map { trackManifest($0, groupID: "album-1", bytes: 1_000) }
        let (downloads, _, root) = await makeManager("empty", manifests: album)
        defer { try? FileManager.default.removeItem(at: root) }

        await downloads.remove([])
        downloads.forget([])

        #expect(downloads.manifests.count == 3)
        #expect(downloads.bytesOnDisk == 3_000)
    }
}
