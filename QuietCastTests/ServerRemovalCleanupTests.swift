import Foundation
import Testing
@testable import QuietCastCore

/// Removing or replacing a server leaves nothing of its sign-in behind
/// (pre-submission hardening CR1, CR6).
@Suite("What a removed server leaves behind", .serialized)
@MainActor
struct ServerRemovalCleanupTests {

    @Test("A transfer that fails after its server is removed keeps no signed resume data")
    func noResumeDataAfterRemoval() async throws {
        let root = URL.temporaryDirectory.appending(path: "qc-removal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DownloadStore(rootDirectory: root)
        let manager = DownloadManager(store: store, sessionIdentifier: "quietcast.tests.removal.\(UUID().uuidString)")
        let id = MediaID(serverID: UUID(), kind: .audiobook, remoteID: "li-1")
        await store.save(DownloadManifest(
            id: id, title: "A book",
            parts: [DownloadPart(index: 0, startOffset: 0, duration: 60, fileName: "part-0.pending")]
        ))

        await manager.discardResumeData(forServer: id.serverID)
        // A transfer's failure arriving after the removal, as the system
        // delivers it, with the bytes it fetched.
        await manager.fail(
            taskID: 41,
            taskDescription: DownloadManager.taskDescription(for: id, part: 0),
            reason: "The network connection was lost.",
            resumeData: Data("GET /api/items/li-1/file/7?token=eyJSECRET".utf8)
        )

        #expect(await store.resumeData(forPart: 0, of: id) == nil, "the resume data is the request, signed with the forgotten sign-in")
    }

    /// Records the ids `onServerRemoved` was told about.
    private final class Removed {
        var ids: [UUID] = []
    }

    @Test("Signing in to another server of the same kind cleans up after the one it replaces")
    func replacementCleansUp() async throws {
        let credentials = InMemoryCredentialStore()
        let store = ServerStore(credentials: credentials, defaults: UserDefaults(suiteName: "qc.removal.\(UUID().uuidString)")!)
        let captured = CapturedRenewal()
        store.serverFactory = { descriptor, _, updated in
            captured.renew = updated
            return RenewingStubServer(descriptor: descriptor)
        }
        let removed = Removed()
        store.onServerRemoved = { removed.ids.append($0) }

        let first = try await store.test(kind: .audiobookshelf, baseURL: URL(string: "https://old.example.test")!, username: "jacob", password: "a")
        try await store.commit(first)
        let renewFirst = try #require(captured.renew)
        let second = try await store.test(kind: .audiobookshelf, baseURL: URL(string: "https://new.example.test")!, username: "jacob", password: "b")
        try await store.commit(second)

        #expect(removed.ids == [first.descriptor.id], "its transfers and resume data hold its sign-in")

        // A renewal the replaced server finishes afterwards must not put its
        // Keychain item back.
        renewFirst(.audiobookshelfTokens(access: "late", refresh: "late"))
        #expect(try credentials.credential(for: first.descriptor.id) == nil)
    }

    @Test("A renewal that finishes after a server is removed does not bring its sign-in back")
    func renewalAfterRemovalIsDropped() async throws {
        let credentials = InMemoryCredentialStore()
        let store = ServerStore(credentials: credentials, defaults: UserDefaults(suiteName: "qc.removal.\(UUID().uuidString)")!)
        let captured = CapturedRenewal()
        store.serverFactory = { descriptor, _, updated in
            captured.renew = updated
            return RenewingStubServer(descriptor: descriptor)
        }
        let pending = try await store.test(kind: .audiobookshelf, baseURL: URL(string: "https://books.example.test")!, username: "jacob", password: "a")
        try await store.commit(pending)
        let renew = try #require(captured.renew)

        store.remove(id: pending.descriptor.id)
        renew(.audiobookshelfTokens(access: "late", refresh: "late"))

        #expect(try credentials.credential(for: pending.descriptor.id) == nil)
    }
}
