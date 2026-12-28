import SwiftUI
import QuietCastCore

/// Cross-screen navigation requests and the toast.
///
/// What is left of `AppEnvironment` after the RSS-era app was removed. That type
/// was 654 lines holding a feed library, a queue, a download service, a playback
/// engine, five coordinators and a SwiftData repository, and every new screen
/// that only wanted to say "open the Library" had to take the whole thing as an
/// `@EnvironmentObject`.
///
/// This is `@Observable` rather than `ObservableObject` to match the rest of the
/// current stack (`ServerStore`, `PlaybackController`, `DownloadManager`), which
/// also means a view reading `toast` is not invalidated by a routing change.
@Observable
@MainActor
final class AppRouter {

    /// The one router. Shared because the notification delegate has to reach
    /// it, and that delegate exists before any view does: a tap that launches
    /// the app is delivered during launch.
    static let shared = AppRouter()

    /// A destination something outside the tab bar has asked to open.
    ///
    /// Consumed and cleared by the root view. It stays a request rather than
    /// direct mutation because the root owns tab selection and sheet state, and
    /// a deep link, a CarPlay hand-off and an empty-state button all need the
    /// same door.
    var pendingRoute: RootRoute?

    /// A filter the Library should land on when it is next opened.
    ///
    /// Separate from `pendingRoute` because the two are consumed by different
    /// views: the root owns which tab is selected, and only the Library owns the
    /// store that knows what a filter means. Folding it into `RootRoute` would
    /// have the root carrying a value it cannot act on.
    var pendingLibraryFilter: LibraryFilter?
    /// The sort to put that filter on, when a Home shelf asked for one
    /// (Recently played, Most played); nil leaves the listener's own.
    var pendingLibrarySort: LibrarySort?

    /// Something to open inside the Library, on top of wherever it was.
    ///
    /// Consumed by the root view together with `.library`, which resets the
    /// Library's path and pushes this, the same way "See all" resets it.
    var pendingLibraryEntry: MediaEntry?

    private(set) var toast: String?
    /// Where the top of the mini player is on screen while it sits above the
    /// tab bar, or `nil` when it does not (nothing playing, or drawn inside
    /// the minimised bar). The mini player says; the toast keeps clear of it.
    ///
    /// A tab's safe area ends at the tab bar and takes no account of the
    /// accessory above it: the first toast drawn inside a tab sat exactly
    /// behind the mini player's glass (2026-12-27).
    var miniPlayerTop: CGFloat?
    /// Whether the toast on screen reports something that did not work. The
    /// toast used to draw a tick for everything, so a failure would have been
    /// announced beside a checkmark.
    private(set) var toastIsFailure = false

    @ObservationIgnored private var toastTask: Task<Void, Never>?

    /// `ProStore.freeDownloadsToMention`, for the "Downloading" toast. Set
    /// once by the root view, which has the store; a closure on the router
    /// capturing a different object, so no cycle.
    @ObservationIgnored var freeDownloadsToMention: () -> Int? = { nil }

    func route(to route: RootRoute) {
        pendingRoute = route
    }

    /// Opens the Library, optionally on a particular filter.
    ///
    /// What "See all" needs: a shelf on Home is a dozen items out of a library,
    /// and the whole list already exists one tab away under a filter that asks
    /// the server the same question.
    func routeToLibrary(filter: LibraryFilter? = nil, sort: LibrarySort? = nil) {
        pendingLibraryFilter = filter
        pendingLibrarySort = sort
        route(to: .library)
    }

    /// Opens one collection in the Library: what a tapped new-episode
    /// notification asks for. See `NotificationResponder`.
    func open(_ entry: MediaEntry) {
        pendingLibraryEntry = entry
        route(to: .library)
    }

    /// - Note: the animation lives here rather than at the call site because the
    ///   root view's toast carries a `.transition`, and a transition only plays
    ///   if whatever changed the state was animated. It was not, so the toast
    ///   used to appear and vanish instantly with the transition dead.
    ///
    /// Takes a `String.LocalizationValue`, not a `String`. It took a `String`,
    /// which made every call site's literal verbatim: never localised and never
    /// seen by the extractor, so every toast in the app read English in all
    /// nine other languages. Fixed at the type so a new call site cannot
    /// reintroduce it (state-of-the-app §3.61).
    func showToast(_ message: String.LocalizationValue, isFailure: Bool = false) {
        showToast(translated: String(localized: message), isFailure: isFailure)
    }

    /// For words already in the listener's language: Core's, which it
    /// localised itself (`DownloadRequestOutcome.message`). Labelled, so a
    /// literal cannot arrive here by accident and skip the catalogue.
    func showToast(translated message: String, isFailure: Bool = false) {
        toastTask?.cancel()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            toast = message
            toastIsFailure = isFailure
        }
        toastTask = Task { [weak self] in
            // Longer for something that went wrong: it is a sentence to read,
            // where a confirmation is a glance.
            try? await Task.sleep(for: .seconds(isFailure ? 4 : 2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                self?.toast = nil
            }
        }
    }
}

/// Where something outside the tab bar can ask to go.
///
/// Replaces `RootRouteRequest` plus the `RouteCoordinator` that wrapped it,
/// which was a class whose only method returned its argument unchanged.
///
/// `Identifiable` so the root view can drive **one** `.sheet(item:)` from it.
/// The root previously chained five separate `.sheet(isPresented:)` modifiers —
/// the exact pattern `state-of-the-app` §4 records this project having already
/// been bitten by, where only one survives.
enum RootRoute: Identifiable, Hashable {
    case serverSetup
    case settings
    case player
    case library
    /// QuietCast Pro, with what the listener was reaching for when it was
    /// asked for, so the paywall can lead with that.
    case pro(ProFeature?)
    /// Pro, offered once after a new listener's first server connects, with
    /// "Not now" rather than a close icon.
    case proIntroduction
    /// Add a podcast (1.3 F10), searching for `term` as it opens when the
    /// listener came from the Search tab with something typed.
    case addPodcast(term: String?)
    /// One server's own page, to sign in to it again.
    case signIn(ServerKind)
    /// The controls of the speaker that has what the phone was playing.
    case speaker

    var id: Self { self }

    /// Whether this route is presented as a sheet, as opposed to selecting a tab.
    var isSheet: Bool {
        switch self {
        case .serverSetup, .settings, .player, .pro, .proIntroduction, .addPodcast, .signIn, .speaker: true
        case .library: false
        }
    }
}
