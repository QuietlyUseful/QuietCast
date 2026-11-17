import Foundation
import Observation

/// Finding a podcast and subscribing to it (1.3 F10): one class for the
/// sheet on both apps.
///
/// **A subscription is a show added to the listener's Audiobookshelf
/// server.** The server searches the directory, reads the feed and fetches
/// the audio; QuietCast asks it to. So the phone still talks to nothing but
/// the listener's own servers, and the show is on every device, the Watch
/// and the car the moment it is added.
///
/// Three things follow, and each is a rule here rather than in a view:
///
/// - **Only the server's admin can add one** (Audiobookshelf refuses
///   everyone else), so `access` is read first and a screen offers nothing
///   it would be refused.
/// - **The directory is searched when the listener asks, not as they type.**
///   Their server passes the words on to Apple's directory, and a letter at a
///   time would pass on every half-typed thought.
/// - **Nothing here asks about QuietCast Pro.** The server does the work.
///   Pro's automatic downloads put episodes on the phone, which is a
///   different thing and is worded differently (`newEpisodesFootnote`).
@MainActor
@Observable
public final class PodcastSubscribing {

    /// What a subscribe or a remove came to, in words to say.
    public struct Outcome: Equatable, Sendable {
        public let message: String
        public let succeeded: Bool
        /// The show as the server now has it, so the screen can open it.
        public var show: MediaEntry? = nil

        public init(message: String, succeeded: Bool, show: MediaEntry? = nil) {
            self.message = message
            self.succeeded = succeeded
            self.show = show
        }
    }

    /// A show being looked at before subscribing.
    public struct Preview: Equatable, Sendable {
        /// The directory's entry; nil for a feed address typed in.
        public var result: PodcastDirectoryResult?
        public var feed: PodcastFeed?
        public var isLoading = false
        public var failure: String?
        /// The show already in the chosen library, when it is.
        public var existing: SubscribedPodcast?

        public var title: String { result?.title ?? feed?.title ?? "" }
        public var author: String? { result?.author ?? feed?.author }

        /// The cover to draw: the directory's, or the feed's own for an
        /// address typed in (`PodcastArtwork`).
        public var artworkURL: URL? {
            result?.artworkURL ?? PodcastArtwork.url(feed?.imageURL)
        }

        /// "1,012 episodes · History": how much there is and what kind,
        /// under the title. Whatever of it is known.
        public var facts: String {
            var parts: [String] = []
            if let count = result?.episodeCount ?? feed.map(\.episodes.count), count > 0 {
                parts.append(CoreStrings.text("\(count) episodes"))
            }
            // The directory files everything under "Podcasts" as well.
            let genres = (result?.genres ?? feed?.categories ?? []).filter { $0.caseInsensitiveCompare("Podcasts") != .orderedSame }
            if let genre = genres.first, !genre.isEmpty { parts.append(genre) }
            return parts.joined(separator: " · ")
        }
    }

    @ObservationIgnored private let server: @MainActor () -> (any MediaServer)?
    @ObservationIgnored private let defaults: any KeyValueStore
    @ObservationIgnored private let cache: LibraryCache
    @ObservationIgnored private var searching: Task<Void, Never>?

    /// Nil until the server has said; `.none` when it will not allow it.
    public private(set) var access: PodcastAccess?
    public private(set) var accessFailure: String?

    public private(set) var searchedTerm = ""
    public private(set) var results: [PodcastDirectoryResult] = []
    public private(set) var isSearching = false
    public private(set) var failure: String?
    /// The shows already in the chosen library.
    public private(set) var subscribed: [SubscribedPodcast] = []

    public private(set) var preview: Preview?
    public private(set) var isSubscribing = false

    /// On unless the listener says otherwise (decided 2026-10-23).
    public var getsLatestEpisode = true
    /// Whether the server goes on fetching new episodes. On: a subscription
    /// that never receives another episode is not what the word means.
    public var fetchesNewEpisodes = true

    /// The library a show goes into: the last one chosen, or the first.
    public var libraryID: String? {
        didSet {
            guard libraryID != oldValue else { return }
            if let libraryID { defaults.set(libraryID, forKey: Self.libraryKey) }
            // `load()` asks for the shows itself, and waits for them.
            guard !isLoadingAccess else { return }
            Task { await loadSubscribed() }
        }
    }
    @ObservationIgnored private var isLoadingAccess = false

    public convenience init(services: AppServices) {
        self.init(server: { [weak services] in services?.servers.server(providing: .podcast) })
    }

    public init(
        server: @escaping @MainActor () -> (any MediaServer)?,
        defaults: any KeyValueStore = PlatformDefaults.standard,
        cache: LibraryCache = LibraryCache()
    ) {
        self.server = server
        self.defaults = defaults
        self.cache = cache
    }

    static let libraryKey = "quietcast.podcasts.subscribeLibrary"

    public var library: PodcastLibrary? {
        let libraries = access?.addableLibraries ?? []
        return libraries.first { $0.id == libraryID } ?? libraries.first
    }

    /// More than one place a show could go, so the listener is asked which.
    public var choosesLibrary: Bool { (access?.addableLibraries.count ?? 0) > 1 }

    // MARK: - Words

    nonisolated public static var title: String { CoreStrings.text("Add a podcast") }
    nonisolated public static var prompt: String { CoreStrings.text("Podcast name or feed address") }
    /// Over the hint, before anything has been searched for.
    nonisolated public static var introTitle: String { CoreStrings.text("Find a podcast") }
    /// Under "Nothing found for …".
    nonisolated public static var nothingFoundAdvice: String {
        CoreStrings.text("Check the spelling, or paste the address of the podcast's feed.")
    }
    nonisolated public static var feedFailureTitle: String { CoreStrings.text("Couldn't read this podcast") }
    nonisolated public static var aboutHeading: String { CoreStrings.text("About") }
    /// Under the tile that leads the Library's Shows.
    nonisolated public static var tileSubtitle: String { CoreStrings.text("From the podcast directory") }
    /// Under an empty field: what happens to what is typed.
    nonisolated public static var hint: String {
        CoreStrings.text("Your Audiobookshelf server searches the podcast directory for you and keeps the shows you add, so they appear on all your devices.")
    }
    nonisolated public static func nothingFound(for term: String) -> String {
        CoreStrings.text("Nothing found for \(term)")
    }
    /// Where a listener who is not the admin would look for the button.
    nonisolated public static var adminOnly: String {
        CoreStrings.text("Podcasts are added by your Audiobookshelf server's admin.")
    }
    /// The server has a podcast library with no folder, or none at all.
    nonisolated public static var nowhereToAdd: String {
        CoreStrings.text("Your Audiobookshelf server has no podcast library to add to. Make one on the server first.")
    }
    nonisolated public static var subscribeTitle: String { CoreStrings.text("Subscribe") }
    nonisolated public static var subscribedLabel: String { CoreStrings.text("Subscribed") }
    nonisolated public static var latestEpisodeTitle: String { CoreStrings.text("Get the latest episode now") }
    nonisolated public static var newEpisodesTitle: String { CoreStrings.text("Keep getting new episodes") }
    /// Says whose disk the episodes land on, so nobody takes this for
    /// QuietCast Pro's downloads to the phone.
    nonisolated public static var newEpisodesFootnote: String {
        CoreStrings.text("Episodes are fetched by your server and kept there, ready to stream. Downloading them to this device is separate.")
    }
    nonisolated public static var libraryTitle: String { CoreStrings.text("Add to") }
    nonisolated public static var latestEpisodesHeading: String { CoreStrings.text("Latest episodes") }
    /// The row under the library's own results on the Search tab.
    nonisolated public static func findNew(for term: String) -> String {
        CoreStrings.text("Find new podcasts for \(term)")
    }
    nonisolated public static var removeTitle: String { CoreStrings.text("Remove from server") }
    nonisolated public static func removeQuestion(for show: String) -> String {
        CoreStrings.text("Remove \(show)?")
    }
    /// What the confirmation says before a show is removed: who loses it,
    /// and what stays.
    nonisolated public static var removeWarning: String {
        CoreStrings.text("This removes the podcast from your Audiobookshelf server for everyone who uses that library. Episodes already fetched stay in the server's folder.")
    }

    // MARK: - What this account may do

    /// Asks the server what this account may do. Cheap to call again.
    public func load() async {
        guard let server = server() else {
            access = PodcastAccess.none
            accessFailure = AppServices.couldNotReachServer
            return
        }
        do {
            let answer = try await server.podcastAccess()
            access = answer
            accessFailure = nil
            if libraryID == nil {
                let remembered = defaults.string(forKey: Self.libraryKey)
                isLoadingAccess = true
                libraryID = answer.addableLibraries.first { $0.id == remembered }?.id
                    ?? answer.addableLibraries.first?.id
                isLoadingAccess = false
            }
            await loadSubscribed()
        } catch {
            access = PodcastAccess.none
            accessFailure = Self.words(for: error)
        }
    }

    private func loadSubscribed() async {
        guard let server = server(), let library else {
            subscribed = []
            return
        }
        let id = library.id
        // A failure here only costs the "Subscribed" marks; the server
        // refuses a second copy of a show by itself.
        let shows = (try? await server.subscribedPodcasts(inLibrary: id)) ?? []
        guard self.library?.id == id else { return }
        subscribed = shows
        if var current = preview, let result = current.result {
            current.existing = PodcastMatching.subscribed(result, among: shows)
            preview = current
        }
    }

    public func existing(_ result: PodcastDirectoryResult) -> SubscribedPodcast? {
        PodcastMatching.subscribed(result, among: subscribed)
    }

    // MARK: - Searching

    /// Searches the directory for `text`, or reads the feed when `text` is
    /// a feed's address. Called when the listener asks (Return, or the row
    /// on the Search tab), never per keystroke.
    public func search(_ text: String) {
        searching?.cancel()
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        searchedTerm = term
        failure = nil
        guard !term.isEmpty else {
            results = []
            isSearching = false
            return
        }
        if let feed = PodcastMatching.feedURL(in: term) {
            results = []
            isSearching = false
            searching = Task { [weak self] in await self?.open(feedAt: feed) }
            return
        }
        isSearching = true
        searching = Task { [weak self] in await self?.run(term) }
    }

    /// The field was emptied: nothing is asked, and what was found goes.
    public func clear() {
        searching?.cancel()
        searchedTerm = ""
        results = []
        failure = nil
        isSearching = false
    }

    private func run(_ term: String) async {
        guard let server = server() else {
            failure = AppServices.couldNotReachServer
            isSearching = false
            return
        }
        do {
            let found = try await server.searchPodcastDirectory(term, region: library?.searchRegion)
            guard !Task.isCancelled, term == searchedTerm else { return }
            results = found
            failure = nil
        } catch {
            guard !Task.isCancelled, term == searchedTerm else { return }
            results = []
            failure = Self.words(for: error)
        }
        isSearching = false
    }

    // MARK: - Looking at one

    /// Opens a search result: what the directory said at once, and the feed
    /// (its description and episodes) when the server has read it.
    public func open(_ result: PodcastDirectoryResult) async {
        preview = Preview(result: result, isLoading: true, existing: existing(result))
        await readFeed(at: result.feedURL, for: result.id)
    }

    /// Opens a feed by its address.
    public func open(feedAt url: URL) async {
        preview = Preview(isLoading: true)
        await readFeed(at: url, for: nil)
    }

    public func closePreview() {
        preview = nil
    }

    private func readFeed(at url: URL, for resultID: String?) async {
        guard let server = server() else {
            preview?.isLoading = false
            preview?.failure = AppServices.couldNotReachServer
            return
        }
        do {
            let feed = try await server.podcastFeed(at: url)
            guard var current = preview, current.result?.id == resultID else { return }
            current.feed = feed
            current.isLoading = false
            if current.result == nil {
                // A typed address has no directory entry to match by; its
                // title is all there is.
                let asResult = PodcastDirectoryResult(title: feed.title, feedURL: feed.feedURL)
                current.existing = PodcastMatching.subscribed(asResult, among: subscribed)
            }
            preview = current
        } catch {
            guard preview?.result?.id == resultID else { return }
            preview?.isLoading = false
            preview?.failure = Self.words(for: error)
        }
    }

    /// Whether Subscribe can be pressed: the feed is read, the show is not
    /// already here, and nothing is in flight.
    public var canSubscribe: Bool {
        guard let preview, preview.feed != nil, preview.existing == nil else { return false }
        return !isSubscribing && library != nil
    }

    // MARK: - Subscribing

    /// Adds the show being looked at to the chosen library, then asks the
    /// server for its latest episode if that was wanted.
    ///
    /// **The second request failing does not undo the first.** The show is
    /// subscribed either way, and the message says only that the episode
    /// could not be fetched.
    public func subscribe() async -> Outcome {
        guard !isSubscribing, let preview, let feed = preview.feed else {
            return Outcome(message: CoreStrings.text("Couldn't subscribe"), succeeded: false)
        }
        let name = preview.title
        // At the choke point, not only on the button (§3.40): the server
        // would refuse a second copy, after making the listener wait for it.
        guard preview.existing == nil else {
            return Outcome(message: CoreStrings.text("\(name) is already in your library."), succeeded: false)
        }
        guard let server = server(), let library, let folder = library.folders.first else {
            return Outcome(message: Self.nowhereToAdd, succeeded: false)
        }
        guard let request = PodcastSubscription(
            feed: feed,
            result: preview.result,
            library: library,
            folder: folder,
            fetchesNewEpisodes: fetchesNewEpisodes
        ) else {
            return Outcome(
                message: CoreStrings.text("\(name) can't be added: its name can't be used for a folder on the server."),
                succeeded: false
            )
        }

        isSubscribing = true
        defer { isSubscribing = false }

        let show: MediaEntry
        do {
            show = try await server.subscribe(to: request)
        } catch {
            return Outcome(
                message: CoreStrings.text("Couldn't subscribe to \(name). \(Self.words(for: error))"),
                succeeded: false
            )
        }

        // The library has a show it did not have a moment ago, and a cached
        // page would hide it for an hour (`LibraryCache.staleness(for:)`).
        await cache.removeAll(forServer: show.id.serverID)
        subscribed.append(SubscribedPodcast(
            title: show.title,
            directoryID: request.directoryID,
            itemID: show.id.remoteID
        ))
        self.preview?.existing = subscribed.last

        guard getsLatestEpisode, let latest = feed.latestEpisode else {
            return Outcome(message: CoreStrings.text("Subscribed to \(name)"), succeeded: true, show: show)
        }
        do {
            try await server.fetchEpisodes([latest], of: show.id)
            return Outcome(
                message: CoreStrings.text("Subscribed to \(name). Your server is fetching the latest episode."),
                succeeded: true,
                show: show
            )
        } catch {
            return Outcome(
                message: CoreStrings.text("Subscribed to \(name), but the latest episode couldn't be fetched."),
                succeeded: true,
                show: show
            )
        }
    }

    // MARK: - Errors, in words

    /// A refusal here is nearly always the one thing: this account is not
    /// the server's admin. The adapter says so (`ServerError.remote`), and
    /// everything else reads as it does anywhere.
    nonisolated static func words(for error: Error) -> String {
        ServerErrorText.message(for: (error as? ServerError) ?? .network(detail: error.localizedDescription))
    }
}

extension PodcastSubscribing {
    /// What the Library's empty Podcasts list adds under its sentence.
    public enum EmptyAction: Equatable, Sendable {
        /// A button: this account can add one.
        case add
        /// A sentence: who can.
        case askAdmin
    }

    /// For the shows list only, and only when the server has answered: an
    /// account that may add is given the button, anyone else is told who
    /// can, so nobody goes looking for a button that is not theirs.
    nonisolated public static func emptyAction(on filter: LibraryFilter, canAdd: Bool) -> EmptyAction? {
        guard filter == .shows else { return nil }
        return canAdd ? .add : .askAdmin
    }

    /// Whether the Library's list leads with an Add a podcast tile: Shows,
    /// for an account that may add one. In the list, where Apple Music puts
    /// New Playlist, not a + in the bar: a bare symbol beside the sort and
    /// layout buttons said nothing about what it added (the developer,
    /// 2026-11-15).
    nonisolated public static func offersAddTile(on filter: LibraryFilter, canAdd: Bool) -> Bool {
        canAdd && filter == .shows
    }

    /// Whether the Search tab offers "Find new podcasts for …" under its own
    /// results: an account that may add, with something typed. The row asks
    /// nothing until it is tapped.
    nonisolated public static func offersFindNew(for term: String, canAdd: Bool) -> Bool {
        canAdd && term.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2
    }
}

extension AppServices {
    /// Whether this account may add podcasts to its server: what decides
    /// whether a screen offers Add a podcast or says who can.
    public var canAddPodcasts: Bool {
        servers.connection(providing: .podcast)?.capabilities?.canAddPodcasts ?? false
    }

    /// Whether this account may remove one.
    public var canRemovePodcasts: Bool {
        servers.connection(providing: .podcast)?.capabilities?.canRemovePodcasts ?? false
    }

    /// Removes a show from the server, **for everyone on that library**. The
    /// screen asks first (`PodcastSubscribing.removeWarning`). Episodes the
    /// server has fetched stay in its folder: nothing here deletes a file.
    public func unsubscribe(from show: MediaEntry) async -> PodcastSubscribing.Outcome {
        guard show.role == .podcast, let server = servers.server(providing: .podcast) else {
            return .init(message: CoreStrings.text("Couldn't remove \(show.title)"), succeeded: false)
        }
        do {
            try await server.unsubscribe(from: show.id)
            await LibraryCache().removeAll(forServer: show.id.serverID)
            return .init(message: CoreStrings.text("Removed \(show.title)"), succeeded: true)
        } catch {
            return .init(
                message: CoreStrings.text("Couldn't remove \(show.title). \(PodcastSubscribing.words(for: error))"),
                succeeded: false
            )
        }
    }
}
