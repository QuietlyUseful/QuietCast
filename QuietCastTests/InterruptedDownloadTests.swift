import Foundation
import Testing
@testable import QuietCastCore

/// A part that failed because the connection did (state-of-the-app §3.91).
/// It was stamped `.failed`, which the retry pass leaves alone, so one blip
/// on a many-file book left a hole for good.
@Suite("A download part that failed for the connection's sake")
@MainActor
struct InterruptedDownloadTests {
    private func setUp() async -> (DownloadManager, DownloadStore, MediaID, URL) {
        let root = URL.temporaryDirectory.appending(path: "quietcast-interrupted-\(UUID().uuidString)")
        let store = DownloadStore(rootDirectory: root)
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book")
        var parts = (0..<3).map {
            DownloadPart(index: $0, startOffset: TimeInterval($0) * 100, duration: 100, fileName: "part-\($0).mp3")
        }
        parts[0].state = .completed
        parts[1].state = .downloading(fractionCompleted: 0.4)
        parts[2].state = .completed
        await store.save(DownloadManifest(id: id, title: "Book", parts: parts))
        let manager = DownloadManager(store: store, sessionIdentifier: "quietcast.tests.interrupted.\(UUID().uuidString)")
        return (manager, store, id, root)
    }

    private func part(_ index: Int, of id: MediaID, in store: DownloadStore) async -> DownloadPart? {
        await store.manifest(for: id)?.parts.first { $0.index == index }
    }

    @Test("A broken transfer with nothing to resume is marked to come back to, and comes back")
    func brokenTransferIsRevived() async throws {
        let (downloads, store, id, root) = await setUp()
        defer { try? FileManager.default.removeItem(at: root) }

        await downloads.fail(
            taskID: 4,
            taskDescription: DownloadManager.taskDescription(for: id, part: 1),
            reason: "The network connection was lost.",
            retriesLater: true
        )
        let failed = try #require(await part(1, of: id, in: store))
        #expect(failed.state.isFailed)
        #expect(failed.retriesLater)

        #expect(await store.reviveInterruptedParts() == 1)
        let revived = try #require(await part(1, of: id, in: store))
        #expect(revived.state == .pending, "the part stayed failed, which nothing retries")
        #expect(revived.attemptCount == 0)
        #expect(!revived.retriesLater)
    }

    @Test("The server's own refusal is not retried")
    func refusalStaysFailed() async throws {
        let (downloads, store, id, root) = await setUp()
        defer { try? FileManager.default.removeItem(at: root) }

        await downloads.fail(
            taskID: 5,
            taskDescription: DownloadManager.taskDescription(for: id, part: 1),
            reason: "Server returned 404.",
            retriesLater: DownloadManager.isTransientStatus(404)
        )
        #expect(await store.reviveInterruptedParts() == 0)
        #expect(await part(1, of: id, in: store)?.state.isFailed == true)
    }

    @Test("A cancelled download stays cancelled")
    func cancelledIsNotRevived() async throws {
        let (downloads, store, id, root) = await setUp()
        defer { try? FileManager.default.removeItem(at: root) }
        await downloads.cancel(id)
        #expect(await store.reviveInterruptedParts() == 0)
        #expect(await part(1, of: id, in: store)?.state == .failed(reason: DownloadManager.cancelledReason))
    }

    @Test("A proxy's 502 and an expired sign-in are worth another go; a 403 and a 404 are not")
    func whichStatusesAreTransient() {
        #expect(DownloadManager.isTransientStatus(502))
        #expect(DownloadManager.isTransientStatus(401))
        #expect(!DownloadManager.isTransientStatus(403))
        #expect(!DownloadManager.isTransientStatus(404))
    }

    @Test("A part saved before the mark existed reads as not marked")
    func olderPartsDecode() throws {
        let json = #"{"index":0,"startOffset":0,"duration":10,"fileName":"part-0.mp3","state":{"pending":{}},"downloadedBytes":0}"#
        let part = try JSONDecoder().decode(DownloadPart.self, from: Data(json.utf8))
        #expect(!part.retriesLater)
    }
}

/// A book missing a file, everywhere a download is listed with no server
/// (§3.91). Each of these asked "is all of it here" and left the book out.
@Suite("A book missing a file is still listed offline")
struct PartDownloadedListingTests {
    private let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book")

    private func book(completed: Set<Int>) -> DownloadManifest {
        var parts = (0..<4).map {
            DownloadPart(index: $0, startOffset: TimeInterval($0) * 100, duration: 100, fileName: "part-\($0).mp3")
        }
        for index in parts.indices {
            parts[index].state = completed.contains(index) ? .completed : .failed(reason: "The network connection was lost.")
        }
        return DownloadManifest(id: id, title: "Order of the Phoenix", parts: parts)
    }

    @Test("It is on the offline shelves, in offline search, in the car and for Siri")
    func listedEverywhere() {
        let manifests = [book(completed: [0, 1, 3])]
        #expect(OfflineLibrary.shelves(from: manifests).flatMap(\.entries).map(\.id) == [id])
        #expect(OfflineLibrary.search("phoenix", in: manifests).flatMap(\.entries).map(\.id) == [id])
        #expect(NoServerContent(manifests: manifests, hasAnyServer: true) == .downloads)
        #expect(CarPlayContent.downloaded(from: manifests, kind: .audiobook).count == 1)
        let entry = manifests[0].asMediaEntry
        #expect(MediaLookup.offlineQueue(for: entry, downloads: manifests).map(\.id) == [id])
    }

    @Test("A download with nothing fetched yet is not")
    func nothingFetchedIsNotListed() {
        let manifests = [book(completed: [])]
        #expect(OfflineLibrary.shelves(from: manifests).isEmpty)
        #expect(CarPlayContent.downloaded(from: manifests, kind: .audiobook).isEmpty)
    }

    @Test("Only missing files at the end make 'plays offline to' true")
    func whereTheMissingFilesAre() {
        #expect(book(completed: [0, 1]).missingPartsAreAtTheEnd)
        #expect(!book(completed: [0, 1, 3]).missingPartsAreAtTheEnd)
    }
}
