import Foundation
import Testing
@testable import QuietCastCore

/// What happens to a cached library when its server goes away.
///
/// `LibraryCache.removeAll(forServer:)` was written with a doc comment saying
/// "for when it is disconnected" and was then called from nowhere at all — so
/// signing out left every cached page on disk for good. `LibraryCache` has no
/// eviction of its own; the staleness check only runs when something asks for a
/// page, so a page nobody asks for is never refreshed *and* never dropped.
///
/// That matters more than clutter, because a `ServerDescriptor.id` is the
/// library's identity and is deliberately preserved across a re-sign-in
/// (§3.53). Point the same entry at a different server and the old library's
/// pages are still filed under the id it reuses.
@Suite("A cached library outliving its server")
struct LibraryCacheLifecycleTests {

    private func makeCache() -> (LibraryCache, URL) {
        let directory = URL.temporaryDirectory
            .appending(path: "quietcast-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        return (LibraryCache(directory: directory), directory)
    }

    private func entry(_ id: String, server: UUID) -> MediaEntry {
        MediaEntry(
            id: MediaID(serverID: server, kind: .music, remoteID: id),
            role: .album,
            title: "Album \(id)"
        )
    }

    private func page(_ entries: [MediaEntry]) -> BrowsePage {
        BrowsePage(entries: entries, offset: 0, totalCount: entries.count, hasMore: false)
    }

    @Test("Removing one server's pages leaves the other server's alone")
    func removesOnlyTheServerAskedFor() async throws {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }

        let going = UUID()
        let staying = UUID()
        let goingKey = LibraryCache.key(serverID: going, target: .artists)
        let stayingKey = LibraryCache.key(serverID: staying, target: .artists)

        await cache.store(page([entry("a", server: going)]), forKey: goingKey)
        await cache.store(page([entry("b", server: staying)]), forKey: stayingKey)

        // The probe before the assertion, because an empty cache and a
        // correctly-swept one are indistinguishable from the assertion alone —
        // which is exactly how the first draft of this test "passed" against
        // nothing at all.
        #expect(await cache.pageCount() == 2, "precondition: both pages are cached")

        await cache.removeAll(forServer: going)

        #expect(await cache.page(forKey: goingKey) == nil, "the disconnected server's pages have to go")
        #expect(
            await cache.page(forKey: stayingKey)?.entries.count == 1,
            "and the other server's must not"
        )
    }

    @Test("Signing a server out drops its cached pages")
    func removalClearsTheCache() async throws {
        // The real path, through `ServerStore.remove(id:)` rather than the
        // cache API directly — which is the half that was missing. The store
        // clears the shared cache directory, so this uses that one and cleans
        // up after itself rather than injecting a directory the store has no
        // way to be told about.
        let cache = LibraryCache()
        let server = UUID()
        let key = LibraryCache.key(serverID: server, target: .artists)
        defer { Task { await cache.remove(forKey: key) } }

        await cache.store(page([entry("a", server: server)]), forKey: key)
        #expect(await cache.page(forKey: key) != nil, "precondition: the page is cached")

        // Its own defaults, never `.standard`: the test host's standard
        // defaults are the app's, and a saved (even empty) server list there is
        // what `qc devices` reads as somebody having signed in.
        let store = await ServerStore(
            credentials: InMemoryCredentialStore(),
            defaults: UserDefaults(suiteName: "quietcast.tests.\(UUID().uuidString)")!
        )
        await store.remove(id: server)

        // `remove` sweeps unstructured — nothing waits on a directory walk — so
        // this polls rather than asserting on the next line and racing it.
        var cleared = false
        for _ in 0..<40 {
            if await cache.page(forKey: key) == nil { cleared = true; break }
            try? await Task.sleep(for: .milliseconds(25))
        }

        #expect(cleared, "signing out has to drop what was cached for that server")
    }

    @Test("The cache can report what it is using, so the Settings row can say")
    func reportsItsOwnSize() async throws {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(await cache.pageCount() == 0)
        #expect(await cache.bytesOnDisk() == 0)

        await cache.store(page((1...20).map { entry("\($0)", server: UUID()) }), forKey: "sizing")

        #expect(await cache.pageCount() == 1)
        #expect(await cache.bytesOnDisk() > 0, "a row offering to free 0 bytes is not information")

        await cache.removeAll()
        #expect(await cache.pageCount() == 0)
    }
}
