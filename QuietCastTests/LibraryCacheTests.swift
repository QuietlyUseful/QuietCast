import Foundation
import Testing
@testable import QuietCastCore

@Suite("Derived pages go stale sooner")
struct LibraryCacheStalenessTests {

    /// A shelf whose membership the listener changes by *listening* must not be
    /// held for an hour. Recently played and In progress move on every track;
    /// a Navidrome smart playlist is a query re-run against the library, so it
    /// gains and loses tracks with nobody touching it.
    @Test("Derived targets use the short window")
    func derivedTargetsAreShortLived() {
        let derived: [BrowseRequest.Target] = [
            .playlists,
            .playlist(id: "pl-1"),
            .favourites(kind: .music),
            .inProgress(kind: .podcast),
            .recentlyPlayed(kind: .music),
            .recentlyAdded(kind: .music),
            .latestEpisodes
        ]
        for target in derived {
            #expect(
                LibraryCache.staleness(for: target) == LibraryCache.derivedStaleness,
                "\(target) is computed, not authored"
            )
        }
    }

    /// And a library that only changes when its owner adds files keeps the long
    /// one — the short window everywhere would be a request per screen per two
    /// minutes for nothing.
    @Test("An authored library keeps the long window")
    func authoredTargetsKeepTheLongWindow() {
        let authored: [BrowseRequest.Target] = [
            .artists,
            .artist(id: "ar-1"),
            .album(id: "al-1"),
            .authors,
            .author(id: "au-1"),
            .series,
            .seriesBooks(id: "se-1"),
            .podcast(id: "po-1"),
            .libraryRoot(libraryID: "lib-1")
        ]
        for target in authored {
            #expect(LibraryCache.staleness(for: target) == LibraryCache.defaultStaleness)
        }
    }

    @Test("The short window is genuinely shorter")
    func windowsDiffer() {
        #expect(LibraryCache.derivedStaleness < LibraryCache.defaultStaleness)
    }
}

@Suite("Library cache")
struct LibraryCacheTests {

    private func makeCache() -> (LibraryCache, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "quietcast-cache-tests/\(UUID().uuidString)", directoryHint: .isDirectory)
        return (LibraryCache(directory: directory), directory)
    }

    private func page(_ titles: [String], hasMore: Bool = false) -> BrowsePage {
        let server = UUID(uuidString: "5B3F2C1A-0000-4000-8000-000000000001")!
        return BrowsePage(
            entries: titles.enumerated().map { index, title in
                MediaEntry(
                    id: MediaID(serverID: server, kind: .music, remoteID: "al-\(index)"),
                    role: .album,
                    title: title,
                    subtitle: "Mono Atlas"
                )
            },
            offset: 0,
            totalCount: titles.count,
            hasMore: hasMore
        )
    }

    @Test("Round-trips a browse page")
    func roundTrip() async {
        let (cache, _) = makeCache()
        await cache.store(page(["Night Drive", "Halflight"], hasMore: true), forKey: "k")

        let cached = await cache.page(forKey: "k")
        #expect(cached?.entries.map(\.title) == ["Night Drive", "Halflight"])
        #expect(cached?.hasMore == true)
    }

    @Test("A key that was never written reads as nothing")
    func missReturnsNil() async {
        let (cache, _) = makeCache()
        #expect(await cache.page(forKey: "absent") == nil)
    }

    @Test("Staleness is measured from when it was stored")
    func staleness() async {
        let (cache, _) = makeCache()
        let storedAt = Date().addingTimeInterval(-7_200)
        await cache.store(page(["Night Drive"]), forKey: "k", now: storedAt)

        let cached = await cache.page(forKey: "k")
        #expect(cached?.isStale(after: 3_600) == true)
        #expect(cached?.isStale(after: 10_800) == false)
    }

    /// A count on a row ("3 albums") is written by the adapter, in the
    /// reader's language, when the page is fetched, and then stored here. A
    /// phone switched to German went on reading "3 albums" for up to an hour,
    /// beside playlists that had already refreshed into "12 Titel" (seen on
    /// screen, 2026-10-02).
    @Test("A page written in another language is stale at once, however new it is")
    func anotherLanguageIsStale() async {
        let (cache, _) = makeCache()
        let storedAt = Date()
        await cache.store(page(["Night Drive"]), forKey: "k", now: storedAt, language: "en")

        let cached = await cache.page(forKey: "k")
        let aMomentLater = storedAt.addingTimeInterval(1)
        #expect(cached?.isStale(after: 3_600, now: aMomentLater, language: "de") == true)
        #expect(cached?.isStale(after: 3_600, now: aMomentLater, language: "en") == false)
    }

    /// A page from before pages carried a language. It decodes, so the screen
    /// has something to show at once, and it is refreshed behind that.
    @Test("A page stored before languages were recorded is kept, and is stale")
    func unknownLanguageIsStale() async throws {
        let (cache, directory) = makeCache()
        await cache.store(page(["Night Drive"]), forKey: "k")

        // Strip the field, leaving the file as an earlier build wrote it.
        let url = directory.appending(path: "k.json")
        var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        object.removeValue(forKey: "language")
        try JSONSerialization.data(withJSONObject: object).write(to: url)

        let cached = await cache.page(forKey: "k")
        #expect(cached?.entries.count == 1)
        #expect(cached?.language == nil)
        #expect(cached?.isStale(after: 3_600, language: "en") == true)
    }

    @Test("Corrupt data is discarded rather than returned")
    func discardsCorruptEntries() async throws {
        let (cache, directory) = makeCache()
        await cache.store(page(["Night Drive"]), forKey: "k")

        try Data("this is not json".utf8).write(to: directory.appending(path: "k.json"))

        #expect(await cache.page(forKey: "k") == nil)
        // And the unreadable file is removed, so it cannot be re-read forever.
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "k.json").path))
    }

    @Test("Removing one server's cache leaves another's alone")
    func removesPerServer() async {
        let (cache, _) = makeCache()
        let first = UUID()
        let second = UUID()
        let firstKey = LibraryCache.key(serverID: first, target: .artists)
        let secondKey = LibraryCache.key(serverID: second, target: .artists)

        await cache.store(page(["A"]), forKey: firstKey)
        await cache.store(page(["B"]), forKey: secondKey)

        await cache.removeAll(forServer: first)

        #expect(await cache.page(forKey: firstKey) == nil)
        #expect(await cache.page(forKey: secondKey)?.entries.map(\.title) == ["B"])
    }

    @Test("Removing one key leaves another alone")
    func removesOneKey() async {
        // A mutation — adding a track to a playlist, say — makes exactly one
        // page wrong (that playlist) and possibly a second (the playlists
        // list, whose track counts just changed). Everything else cached
        // stays correct and must not be discarded along with it.
        let (cache, _) = makeCache()
        await cache.store(page(["Evening Wind Down"]), forKey: "playlist-1")
        await cache.store(page(["Focus, No Words"]), forKey: "playlist-2")

        await cache.remove(forKey: "playlist-1")

        #expect(await cache.page(forKey: "playlist-1") == nil)
        #expect(await cache.page(forKey: "playlist-2")?.entries.map(\.title) == ["Focus, No Words"])
    }

    @Test("Removing a key that was never written does nothing")
    func removingAbsentKeyIsHarmless() async {
        let (cache, _) = makeCache()
        await cache.remove(forKey: "absent")
        #expect(await cache.page(forKey: "absent") == nil)
    }

    // MARK: - Keys

    @Test("Each browse target gets its own key")
    func keysAreDistinctPerTarget() {
        let server = UUID()
        let targets: [BrowseRequest.Target] = [
            .artists, .playlists,
            .artist(id: "1"), .artist(id: "2"),
            .album(id: "1"), .playlist(id: "1"),
            .recentlyAdded(kind: .music), .recentlyPlayed(kind: .music),
            .favourites(kind: .music), .favourites(kind: .audiobook),
            .inProgress(kind: .podcast), .podcast(id: "1"),
            .authors, .author(id: "1"),
            .series, .seriesBooks(id: "1"),
            .latestEpisodes
        ]
        let keys = Set(targets.map { LibraryCache.key(serverID: server, target: $0) })
        #expect(keys.count == targets.count, "Two targets collided onto one cache key")
    }

    @Test("The same target on two servers gets two keys")
    func keysAreScopedByServer() {
        let target = BrowseRequest.Target.artists
        #expect(
            LibraryCache.key(serverID: UUID(), target: target)
                != LibraryCache.key(serverID: UUID(), target: target)
        )
    }

    @Test("Keys stay safe as filenames even when a server ID is not")
    func keysAreFilesystemSafe() async {
        // Remote IDs are opaque strings we do not control; one containing a
        // slash would otherwise write outside the cache directory.
        let (cache, _) = makeCache()
        let nasty = LibraryCache.key(serverID: UUID(), target: .album(id: "../../etc/passwd"))

        #expect(!nasty.contains("/"))
        #expect(!nasty.contains(".."))

        await cache.store(page(["Safe"]), forKey: nasty)
        #expect(await cache.page(forKey: nasty)?.entries.map(\.title) == ["Safe"])
    }

    @Test("Two ids that sanitise alike still get different keys")
    func sanitisedKeysDoNotCollide() {
        let server = UUID()
        let first = LibraryCache.key(serverID: server, target: .album(id: "a/b"))
        let second = LibraryCache.key(serverID: server, target: .album(id: "a:b"))
        #expect(first != second)
    }

    @Test("A key for an awkward id is the same one on the next launch")
    func keysSurviveRelaunch() {
        // These name files that outlive the process that wrote them, and
        // `String.hashValue` is seeded per launch: with it, every id needing a
        // hash suffix — which is every id containing an awkward character —
        // got a new filename each launch. The cache never hit, and each launch
        // left another orphan behind. Pinned to FNV-1a's published vectors so
        // the algorithm cannot be swapped for a seeded one unnoticed.
        #expect(StableHash.of("") == 0xcbf2_9ce4_8422_2325)
        #expect(StableHash.of("a") == 0xaf63_dc4c_8601_ec8c)
        #expect(StableHash.of("foobar") == 0x8594_4171_f739_67e8)
    }
}
