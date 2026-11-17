import Foundation
import Testing
@testable import QuietCastCore

/// A book's page lists its chapters, because a book has no children: the
/// Android page asked `children(of:)` for one and showed "Couldn't load this
/// page" over every book in the Library (2026-10-16).
@Suite("A book's page")
@MainActor
struct BookPageTests {

    private func isolatedDefaults() -> any KeyValueStore {
        let name = "quietcast.tests.\(UUID().uuidString)"
        let defaults = TestDefaults.named(name)
        return defaults
    }

    @Test("A book is not browsed, and its chapters come from the server")
    func chaptersInPlaceOfChildren() async throws {
        let books = ShowcaseServer(descriptor: ServerDescriptor(
            id: Showcase.booksServerID, kind: .audiobookshelf, displayName: "Books",
            baseURL: URL(fileURLWithPath: "/"), username: "listener"
        ))
        let store = MusicLibraryStore(
            cache: LibraryCache(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)),
            defaults: isolatedDefaults()
        )
        store.attach(servers: [.audiobook: books])
        await store.load()
        let book = try #require(store.entries.first { $0.role == .book })

        await #expect(throws: ServerError.self) { try await store.children(of: book) }
        let chapters = try await store.chapters(of: book)
        #expect(!chapters.isEmpty)
        #expect(chapters.map(\.start) == chapters.map(\.start).sorted(), "in the order they play")
    }

    @Test("A length splits into hours and minutes, and nonsense into none")
    func hoursAndMinutes() {
        #expect(Timecode.hoursAndMinutes(4_804)! == (1, 20))
        #expect(Timecode.hoursAndMinutes(59)! == (0, 0))
        #expect(Timecode.hoursAndMinutes(0) == nil)
        #expect(Timecode.hoursAndMinutes(.nan) == nil)
        #expect(Timecode.hoursAndMinutes(1e300) != nil, "a server's absurd length is clamped, not a trap")
    }
}
