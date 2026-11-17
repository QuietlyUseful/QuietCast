import Foundation
import Observation

/// Add songs from a playlist's own page: a search over the music server,
/// each result with an Add of its own, as many as the listener likes before
/// Done. Spotify's "Add to this playlist"; the page had nothing of the kind,
/// and a listener who had just made a playlist found no way into it from
/// there (the developer, 2026-10-25).
///
/// One class for both apps' sheets: what is searched, what a result is, what
/// adding does and what is said are decided here. Every add goes straight to
/// the server (`AppServices.add(_:to:)`), so the playlist every other client
/// sees grows with each tap.
@MainActor
@Observable
public final class PlaylistSongSearch {
    public let playlist: MediaEntry
    @ObservationIgnored private let services: AppServices
    @ObservationIgnored private var search: Task<Void, Never>?

    public private(set) var query = ""
    /// Songs first, then albums: a whole album goes in with one tap too.
    public private(set) var results: [MediaEntry] = []
    public private(set) var isSearching = false
    /// Why the last search failed, in words, or nil.
    public private(set) var failure: String?
    /// What has been added this time, for the tick beside it; an entry can
    /// be added twice on purpose (a playlist may hold a track twice).
    public private(set) var addedIDs: Set<MediaID> = []
    public private(set) var addedCount = 0
    /// The result an add is in flight for; its row shows a spinner.
    public private(set) var workingID: MediaID?

    public init(playlist: MediaEntry, services: AppServices) {
        self.playlist = playlist
        self.services = services
    }

    // MARK: - Words

    /// The sheet's title and the button that opens it.
    nonisolated public static var title: String { CoreStrings.text("Add songs") }
    nonisolated public static var prompt: String { CoreStrings.text("Search for a song or an album") }
    /// Under an empty search: what the sheet is for.
    nonisolated public static func hint(for playlist: MediaEntry) -> String {
        CoreStrings.text("Anything you add goes straight into \(playlist.title).")
    }
    nonisolated public static func nothingFound(for query: String) -> String {
        CoreStrings.text("Nothing found for \(query)")
    }
    nonisolated public static var doneTitle: String { CoreStrings.text("Done") }
    nonisolated public static var addLabel: String { CoreStrings.text("Add") }
    nonisolated public static var addedLabel: String { CoreStrings.text("Added") }

    // MARK: - Searching

    /// Searches after a pause, so a letter at a time is not a request at a
    /// time. A cleared field clears the results at once.
    public func setQuery(_ text: String) {
        query = text
        search?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            results = []
            isSearching = false
            failure = nil
            return
        }
        isSearching = true
        search = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self else { return }
            await self.run(trimmed)
        }
    }

    private func run(_ trimmed: String) async {
        guard let server = services.servers.server(providing: playlist.id.kind) else {
            results = []
            failure = AppServices.couldNotReachServer
            isSearching = false
            return
        }
        do {
            let found = try await server.search(trimmed, scope: .kind(playlist.id.kind))
            guard !Task.isCancelled, trimmed == query.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            results = Self.results(from: found.entries)
            failure = nil
        } catch {
            guard !Task.isCancelled else { return }
            results = []
            failure = ServerErrorText.message(for: (error as? ServerError) ?? .network(detail: error.localizedDescription))
        }
        isSearching = false
    }

    /// What a search gives the sheet: the songs, then the albums. Artists
    /// and playlists cannot be added, so they are not shown as if they could.
    nonisolated public static func results(from entries: [MediaEntry]) -> [MediaEntry] {
        entries.filter { $0.role == .track } + entries.filter { $0.role == .album }
    }

    // MARK: - Adding

    /// Adds one result (`AppServices.add`), and says so. A second tap while
    /// one add is running waits its turn rather than racing it.
    public func add(_ entry: MediaEntry) async -> PlaylistAdding.Outcome {
        guard workingID == nil else {
            return .init(message: CoreStrings.text("Adding \(entry.title)"), added: false)
        }
        workingID = entry.id
        let outcome = await services.add(entry, to: playlist)
        workingID = nil
        if outcome.added {
            addedIDs.insert(entry.id)
            addedCount += 1
        }
        return outcome
    }
}
