import SwiftUI
import QuietCastCore
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

@main
struct QuietCastApp: App {
    // Not `@State`: CarPlay is a second scene and can connect before this
    // window exists, or instead of it. Stores owned by a view would mean the
    // car authenticating separately and keeping its own idea of where you are.
    private let services = AppServices.shared
    /// Receives iOS waking the app for finished background downloads, which a
    /// SwiftUI `App` has no other way to hear about. See `QuietCastAppDelegate`.
    @UIApplicationDelegateAdaptor(QuietCastAppDelegate.self) private var appDelegate
    @State private var router = AppRouter.shared
    /// Held for the life of the app: `UNUserNotificationCenter.delegate` is
    /// weak. See `NotificationResponder`.
    private let notifications = NotificationResponder()
    /// Watches for a car appearing on the audio route. Held here rather than in
    /// a view so it survives the window going away — the phone can be in a
    /// cradle with the screen off, which is exactly when it matters.
    private let carAudio: CarAudioObserver
    /// Listens for a shake while the sleep timer fades (1.3 F5).
    private let sleepShake: SleepShakeMonitor
    /// Writes what the widgets draw, and answers a tap on one (1.3 F6).
    private let widgets: WidgetBridge
    /// Says a server wants its password again, with the app off the screen.
    private let signIns = SignInNotifier()

    init() {
        // Both of these must happen before launch finishes. `BGTaskScheduler`
        // rejects a registration made afterwards, and a route change that
        // arrives before the observer exists is simply missed.
        PodcastBackgroundRefresh.register(services: services)
        carAudio = CarAudioObserver(services: services)
        carAudio.start()
        sleepShake = SleepShakeMonitor(services: services)
        sleepShake.start()
        widgets = WidgetBridge(services: services)
        services.watchConnectivity.start()
        signIns.start(services: services)
        // Off the screen the download queue is handed to the system rather
        // than kept for a process iOS is about to suspend. Read at the moment
        // a slot is taken, so a launch in the background answers truly.
        services.downloads.isInForeground = { UIApplication.shared.applicationState == .active }
        // A car's "play" reaches a process with no window, woken for that one
        // command: loading the last queue needs time iOS will not otherwise
        // give it (§3.92).
        services.runInBackground = { name, work in BackgroundTime.run(named: name, work) }
        // Before launch finishes, or a tap that launched the app is missed.
        UNUserNotificationCenter.current().delegate = notifications
        // Who owns QuietCast Pro. Here rather than in a view's task, because
        // a car can connect with no window, and it has tabs to decide on.
        // Not when this process is only hosting the unit tests: see
        // `AppServices.startPurchases`.
        if !Self.isHostingUnitTests {
            services.startPurchases()
        }
    }

    /// Whether this process is the unit tests' host rather than the app
    /// being used. Never true in a release build, and not true under a UI
    /// test, which drives the app from a process of its own.
    private static var isHostingUnitTests: Bool {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
        #else
        return false
        #endif
    }

    private var servers: ServerStore { services.servers }
    private var player: PlaybackController { services.player }
    private var progress: ProgressCoordinator { services.progress }
    private var downloads: DownloadManager { services.downloads }
    private var listening: ListeningSettings { services.listening }

    var body: some Scene {
        WindowGroup {
            RootView(isReady: services.hasBootstrapped)
                // The app's own accent, applied once.
                //
                // `QuietColours` defines three carefully chosen accents and,
                // until now, applied none of them to a system control. Every
                // `.glassProminent` button, the tab bar's selection, the
                // Library's filter chips, "See all" and the search field's
                // cancel all took the *system* blue instead — while
                // `QuietColours.accent` is `#1E6CCB`, a near-miss blue that was
                // sitting on the same screens at the same time. Two blues, one
                // of them nobody chose.
                .tint(QuietColours.accent)
                .environment(router)
                .environment(servers)
                .environment(player)
                .environment(progress)
                .environment(downloads)
                .environment(listening)
                .environment(services.pro)
                .environment(services.speakers)
                // All of the wiring lives in `AppServices`, because CarPlay
                // needs the same of it and cannot wait for a SwiftUI view to
                // have run. Whichever scene arrives first does the work.
                .task { await services.bootstrap() }
                // After the local stores are read, so the first snapshot has
                // the saved queues in it.
                .task {
                    await services.prepare()
                    widgets.start()
                    services.speakers.discardOrphanedToken()
                }
                .onOpenURL { widgets.open($0) }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                    widgets.publish()
                }
                // Re-attached whenever a server comes online or drops out, so
                // reconnecting one restores its progress sync without a relaunch.
                // And whenever one is signed in to again, which changes the
                // server object and not which kinds are connected
                // (`ServerStore.attachment`; audit of 1.3, F2).
                .task(id: servers.attachment) {
                    await services.serversDidChange()
                }
        }
    }
}

struct RootView: View {
    /// Whether launch work has finished. Passed in rather than read from
    /// `AppServices` here, so the splash's rule stays testable-by-inspection and
    /// this view keeps knowing nothing about how servers connect.
    let isReady: Bool

    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppRouter.self) private var router
    @Environment(ServerStore.self) private var servers
    @Environment(PlaybackController.self) private var player
    @Environment(ProgressCoordinator.self) private var progress
    @Environment(DownloadManager.self) private var downloads
    @Environment(SpeakerStore.self) private var speakers
    @Environment(ProStore.self) private var pro
    @AppStorage("quietcast.onboardingComplete") private var onboardingComplete = false
    /// Set when onboarding hands over to server setup, so Pro is introduced
    /// once that sheet closes with a server connected. A listener who already
    /// had servers before 1.1 never passes through here.
    @State private var introducesProAfterSetup = false
    @State private var selectedTab: MainTab = .launchArgument ?? .home
    /// One presentation, not five booleans.
    @State private var sheet: RootRoute?
    /// Owned here, not by `LibraryView`, so "See all" can be applied from
    /// `handle(_:)` directly instead of asking a second view to notice a
    /// change on its own — three attempts at the latter each failed
    /// differently before the actual cause turned out to be unrelated to
    /// observation at all: see `applyPendingLibraryFilter()` and the
    /// `.task(id: servers.connectedKinds)` below it, and state-of-the-app.md
    /// §3.26 for the full account.
    @State private var libraryStore = MusicLibraryStore()
    @State private var libraryPath = NavigationPath()
    /// Whether the scene has been in the background since the foreground work
    /// last ran. True at launch, so the first `.active` does it too.
    @State private var isReturningFromBackground = true
    /// Shared by the mini player and the full player so the system can zoom one
    /// into the other.
    @Namespace private var playerTransition

    /// The mini player, or, while a speaker has what it was playing, the way
    /// to bring that back.
    @ViewBuilder
    private var accessory: some View {
        if player.item != nil {
            MiniPlayerBar(controller: player) { sheet = .player }
        } else {
            SpeakerBar(
                open: { sheet = .speaker },
                refresh: { await AppServices.shared.refreshHandover() },
                carryOnHere: { await AppServices.shared.carryOnHere() }
            )
        }
    }

    var body: some View {
        Group {
            if onboardingComplete {
                tabs
            } else {
                OnboardingRootView {
                    onboardingComplete = true
                    introducesProAfterSetup = true
                    sheet = .serverSetup
                }
            }
        }
        .onAppear {
            router.freeDownloadsToMention = { [pro] in pro.freeDownloadsToMention }
        }
        .onChange(of: sheet) { previous, current in
            guard previous == .serverSetup, current == nil, introducesProAfterSetup else { return }
            introducesProAfterSetup = false
            Task {
                guard await pro.shouldIntroduce(hasServer: !servers.connections.isEmpty) else { return }
                // A moment on Home first, so the library is seen arriving
                // before anything is said about what Pro adds to it.
                try? await Task.sleep(for: .seconds(1.5))
                guard sheet == nil else { return }
                pro.markIntroduced()
                sheet = .proIntroduction
            }
        }
        // Over onboarding as well as the tabs — the mark should carry from the
        // Home Screen icon into the app on a first launch too, and the branch
        // above is exactly where a flash of the wrong screen would show.
        //
        // Nothing to wait for before there are servers: `connectAll()` over an
        // empty list returns immediately, so gating on it would only ever mean
        // "the floor", and saying so here is clearer than relying on that.
        .quietSplash(isReady: onboardingComplete ? isReady : true)
        // `initial: true`, because a notification tap that launched the app
        // sets the route before this view exists, and a plain `onChange`
        // only fires for changes it was present to see.
        .onChange(of: router.pendingRoute, initial: true) { _, route in
            guard let route else { return }
            handle(route)
            router.pendingRoute = nil
        }
        // The actual root cause behind §3.26, found only after three fixes
        // aimed at the wrong layer: `libraryStore.availableTabs` was empty
        // — not merely stale, `[]` — whenever "See all" was tried before the
        // Library tab had ever been visited this launch, for *any*
        // destination. `attach(servers:)`, the one thing that populates it,
        // used to live only inside `LibraryView`'s own `.task(id:
        // servers.connectedKinds)`, which does not start running until that
        // view is actually constructed — lazily, on first selection, in
        // this `Tab` API (the same laziness that broke `.onAppear` earlier
        // in the same investigation). Every test that looked "Music-only"
        // was actually "whichever destination gets tried first in a fresh
        // session" — and that was overwhelmingly Music, because it is the
        // first shelf on Home, not because of anything about Music itself.
        // `libraryStore` now lives at this level, so this keeps it attached
        // independent of whether the tab has ever been opened.
        // `LibraryView`'s own copy of this task stays, for `isFinished` and
        // the initial `load()` once someone actually looks at the screen;
        // `attach`'s own `guard changed else { return }` makes calling it
        // from both places harmless.
        .task(id: servers.attachment) {
            libraryStore.attach(servers: servers.serversByKind)
        }
        // Something the listener asked for would not play (§3.99). Said here
        // because with nothing loaded there is no player on screen to say it.
        .onChange(of: player.failureCount) {
            guard let reason = player.status.failureReason else { return }
            router.showToast(translated: reason, isFailure: true)
        }
        // Put the last album back in the mini player, paused.
        //
        // Once per launch, not on every foreground: `scenePhase` going `.active`
        // fires for a notification banner and for coming back from the app
        // switcher, and re-cueing then would replace whatever the listener had
        // since chosen. `restoreLastPlayed` guards on `player.item == nil`
        // anyway, so this is belt and braces — but the guard is about races, and
        // this is about intent.
        //
        // Behind `onboardingComplete` because a first launch has nothing to
        // restore and should not be reaching for a server to prove it.
        .task {
            guard onboardingComplete else { return }
            await AppServices.shared.resume(for: .appOpened)
        }
        // Asked at most three times ever, never over playback, and never before
        // the listener has come back on five separate days. The rule is in
        // Core; this is only the scene that can raise the system prompt.
        .quietReviewPrompt(
            AppServices.shared.review,
            isReady: onboardingComplete && isReady
        )
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                // **Only after a real absence.** `.active` also follows every
                // `.inactive`, which is what pulling down Control Centre or a
                // notification banner produces with the app still on screen,
                // and each of those used to ask the server for every position,
                // walk every download manifest and restart the watchdog.
                guard isReturningFromBackground else { return }
                // The phone may have changed network while it was away: a
                // server with two addresses is asked which one answers.
                AppServices.shared.servers.networkChanged()
                isReturningFromBackground = false
                // A server that could not be reached when the app was last
                // on screen is tried again now, not at the end of a backoff.
                Task { await AppServices.shared.servers.retryUnreachableServersNow() }
                // Another device may have moved on while this one was away.
                Task { await progress.refreshAll() }
                // Coming back is the moment to notice a download that never
                // started, rather than making the user wait for the next tick.
                Task { await downloads.resume() }
                // The background task's own doc comment calls this "the
                // foreground path", but nothing ever actually ran it here:
                // only a manual "Check now" button did, so "download new
                // episodes automatically" only ever fired on an OS-granted
                // background wake, which iOS grants sparingly. This is the
                // far more common moment: the app already open anyway.
                PodcastBackgroundRefresh.runIfDue(services: AppServices.shared)
            case .inactive:
                // The flush alone, and cheap when nothing is owed. Kept here
                // as well as below because the app switcher makes the scene
                // inactive, and an app swiped away from it may never be told
                // it went to the background.
                BackgroundTime.run(named: "Progress flush") { await progress.flushBeforeSuspension() }
                // Here rather than at `.background`: a transfer started once
                // the app is in the background is one iOS may hold until the
                // phone is charging. See `DownloadManager.handOverQueue()`.
                BackgroundTime.run(named: "Download hand-over") { await downloads.handOverQueue() }
            case .background:
                isReturningFromBackground = true
                // Drain the outbox before the system suspends us, so a position
                // recorded seconds ago is not stranded until the next launch.
                // With an assertion, because a round trip is longer than the
                // moment iOS allows before suspending an app playing nothing.
                BackgroundTime.run(named: "Progress flush") { await progress.flushBeforeSuspension() }
                // A submitted request is consumed when it fires, so this is what
                // keeps the chain going across launches. Cheap, and idempotent.
                PodcastBackgroundRefresh.scheduleIfWanted(by: AppServices.shared)
                // The background session keeps fetching without us; only the
                // periodic prod stops. Anything `.inactive` did not hand over
                // (it is skipped on some paths out) goes now, late but not
                // left behind.
                BackgroundTime.run(named: "Download hand-over") { await downloads.handOverQueue() }
                downloads.suspend()
            @unknown default:
                break
            }
        }
    }

    /// The native iOS 26 tab bar.
    ///
    /// Settings and Up Next are deliberately *not* tabs. Settings is a toolbar
    /// item; the queue lives inside the player, which is where iOS users look
    /// for it. A tab bar should carry destinations you switch between
    /// constantly, which neither of those is.
    private var tabs: some View {
        TabView(selection: $selectedTab) {
            Tab("Home", systemImage: "house", value: MainTab.home) {
                HomeView(openSettings: { sheet = .settings })
                    .quietToastHost()
            }
            // `square.stack` reads as a solid blob once the tab bar swaps in the
            // filled variant; a grid stays legible at tab size and matches the
            // library's own layout.
            Tab("Library", systemImage: "square.grid.2x2", value: MainTab.library) {
                // `path` handed down as a `Binding` rather than owned by
                // `LibraryView` itself, so `handle(_:)` can reset it directly
                // when applying a "See all" filter. `libraryStore` reaches
                // this view via `.environment` below, for the same reason —
                // see the property declarations above for what three other
                // approaches failed here first.
                LibraryView(path: $libraryPath)
                    .quietToastHost()
            }
            // Its own destination rather than a field inside Library, which is
            // where it used to be — three rows of chrome down a tab you had to
            // already be browsing. All three benchmark apps give search a tab.
            //
            // `role: .search` rather than a plain tab: iOS 26 gives the search
            // role its own placement in the bar and its own minimise behaviour,
            // and hard-coding a magnifying glass into an ordinary tab would
            // opt out of both.
            Tab(value: MainTab.search, role: .search) {
                SearchView()
                    .quietToastHost()
            }
            // `arrow.down.circle` renders as a filled disc at tab size, beside an
            // outlined house and a flat grid — three different optical weights in
            // one bar. The bare arrow matches them.
            Tab("Downloads", systemImage: "arrow.down.to.line", value: MainTab.downloads) {
                OfflineDownloadsView()
                    .quietToastHost()
            }
        }
        .environment(libraryStore)
        // Minimise on scroll down, which is the iOS 26 house behaviour and what
        // Apple Music does.
        //
        // This was `.never`, on the reasoning that collapsing the accessory
        // drops the artwork. Three things were wrong with that. It cost ~155pt
        // of permanent bottom chrome on every screen — two stacked floating
        // capsules with page content showing in the gap between them. It left
        // the mini player expanded over scrolling album art, where its glass
        // has nothing solid behind it and **the title and the tab labels became
        // unreadable** in both appearances. And it made dead code of the
        // `.inline` layout `MiniPlayerBar` already carries, which is reachable
        // only from this behaviour — the fourth time in this project that
        // something built has turned out to be unreachable from two files away.
        .tabBarMinimizeBehavior(.onScrollDown)
        // See `miniPlayerAccessory` below for why this is a modifier of its own
        // rather than the call it looks like it should be.
        .miniPlayerAccessory(isShowing: player.item != nil || speakers.handover != nil) {
            accessory
                // The source half of the zoom. Paired with
                // `.navigationTransition(.zoom:)` on the player below, this is
                // what makes the mini player *become* the full player instead of
                // a sheet sliding over it — the transition Apple Music is known
                // for, and the one thing a listener sees dozens of times a day.
                //
                // If the system cannot match the pair it falls back to the
                // ordinary sheet presentation, so this is safe even though the
                // accessory slot is a system-managed container.
                .matchedTransitionSource(id: PlayerTransition.id, in: playerTransition)
        }
        // The toast is drawn inside each tab (`quietToastHost`), not here.
        //
        // It was a `safeAreaInset` on the tab view, on the reasoning that the
        // inset sits above whatever the tab view reserves. It does not: the
        // tab bar and the mini player are drawn by the tab view *inside* its
        // own bounds, so from out here the bottom of the safe area is the
        // home indicator, and "Deleted QC tour" was drawn across the middle
        // of the tab bar, over the Library and Downloads icons (seen in the
        // tour's picture of it, 2026-12-27). A tab's own content is what the
        // system tells about the bar and the accessory above it, so that is
        // where the toast is placed, and it follows the bar as it minimises.
        // One sheet over a route enum. This was five chained
        // `.sheet(isPresented:)` modifiers — the pattern this project's own
        // notes record being bitten by, where only one survives.
        .sheet(item: $sheet) { route in
            switch route {
            case .serverSetup:
                ServerSetupView()
            case .settings:
                SettingsRootView(replayOnboarding: { onboardingComplete = false })
            case .player:
                PlayerView(controller: player)
                    .navigationTransition(.zoom(sourceID: PlayerTransition.id, in: playerTransition))
                    // The grabber is the other half of the chevron: it says the
                    // sheet can be dragged away, which is how most people will
                    // close it. The zoom transition brings its own interactive
                    // dismiss, and the two agree.
                    .presentationDragIndicator(.visible)
            case let .pro(reason):
                ProSheet(reason: reason)
            case .proIntroduction:
                ProSheet(reason: nil, isIntroduction: true)
            case let .addPodcast(term):
                AddPodcastSheet(term: term)
            case let .signIn(kind):
                ServerSetupView(initialKind: kind)
            case .speaker:
                SpeakerRemoteSheet(
                    entry: { AppServices.shared.handoverEntry },
                    refresh: { await AppServices.shared.refreshHandover() },
                    carryOnHere: { await AppServices.shared.carryOnHere() }
                )
            case .library:
                // Not a sheet; `handle` selects the tab instead.
                EmptyView()
            }
        }
    }

    private func handle(_ route: RootRoute) {
        if route.isSheet {
            sheet = route
        } else if route == .library {
            // Whatever sheet is up gives way: "Playing from" in the player
            // opens the album here, and the player covering it would hide the
            // very page just asked for.
            sheet = nil
            selectedTab = .library
            applyPendingLibraryFilter()
            openPendingLibraryEntry()
        }
    }

    /// A tapped new-episode notification: the show's page, on a fresh Library
    /// stack so it is what is on screen rather than something pushed beneath
    /// whatever the Library had open. Library's single `MediaEntry`
    /// destination draws it, so nothing new is registered on the stack.
    private func openPendingLibraryEntry() {
        guard let entry = router.pendingLibraryEntry else { return }
        router.pendingLibraryEntry = nil
        var path = NavigationPath()
        path.append(entry)
        libraryPath = path
    }

    /// "See all" on a Home shelf, or a Search "Browse" row. Applied here,
    /// synchronously inside the one handler that has reliably fired for
    /// every destination throughout this — see the property declarations
    /// above and state-of-the-app.md §3.26 for what was tried and failed
    /// before landing on this.
    private func applyPendingLibraryFilter() {
        guard let filter = router.pendingLibraryFilter else { return }
        router.pendingLibraryFilter = nil
        // A shelf can outlive its server going away; selecting a filter with
        // nothing behind it would show "nothing connected" over a library
        // that is fine.
        guard libraryStore.availableTabs.contains(filter.tab) else { return }
        libraryStore.select(filter)
        if let sort = router.pendingLibrarySort {
            router.pendingLibrarySort = nil
            libraryStore.select(sort)
        }
        // Back to root, so the filter just selected is what's actually on
        // screen rather than sitting changed underneath whatever Library had
        // pushed the last time it was open.
        libraryPath = NavigationPath()
    }
}

/// Draws the app's toast at the foot of a tab's content, clear of the tab
/// bar and the mini player. See the note where the tabs are built.
private struct QuietToastHost: ViewModifier {
    @Environment(AppRouter.self) private var router

    /// How far the foot of this tab's content is below the top of the mini
    /// player: what the toast has to be lifted by to clear it. The tab's own
    /// safe area ends at the tab bar and knows nothing of the accessory.
    static func lift(contentBottom: CGFloat, miniPlayerTop: CGFloat?) -> CGFloat {
        guard let miniPlayerTop, miniPlayerTop < contentBottom else { return 0 }
        // The capsule's own edge is a little above its content's.
        return contentBottom - miniPlayerTop + 10
    }

    func body(content: Content) -> some View {
        // An overlay, which is laid out inside the safe area the tab view
        // gives its content, and not a `safeAreaInset`, which would move the
        // foot of every list up and down as a toast came and went.
        content.overlay {
            GeometryReader { proxy in
                let lift = Self.lift(
                    contentBottom: proxy.frame(in: .global).maxY,
                    miniPlayerTop: router.miniPlayerTop
                )
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    if let toast = router.toast {
                        QuietToast(message: toast, isFailure: router.toastIsFailure)
                            .padding(.horizontal, QuietMetrics.screenInset)
                            .padding(.bottom, 10 + lift)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .allowsHitTesting(false)
        }
    }
}

private extension View {
    func quietToastHost() -> some View { modifier(QuietToastHost()) }
}

private struct QuietToast: View {
    let message: String
    var isFailure = false

    var body: some View {
        Label(message, systemImage: isFailure ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
            .font(QuietTypography.caption.weight(.semibold))
            // Semantic, not a fixed hex: the toast is glass over live content.
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .quietGlassControl(interactive: false)
            .accessibilityElement(children: .combine)
    }
}

private enum MainTab: Hashable {
    case home
    case library
    case search
    case downloads

    /// Which tab to open on, for visual QA.
    ///
    /// The simulator cannot be tapped from a script — `simctl` has no such verb
    /// — so without this the only screen anyone can photograph is whichever one
    /// the app happens to launch on. Debug builds only, and it does nothing
    /// beyond choosing a tab.
    static var launchArgument: MainTab? {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-quietcastTabLibrary") { return .library }
        if arguments.contains("-quietcastTabSearch") { return .search }
        if arguments.contains("-quietcastTabDownloads") { return .downloads }
        #endif
        return nil
    }
}

/// The identifier tying the mini player to the full player for the zoom.
///
/// A named constant rather than a literal at both ends: a typo in either would
/// not fail to compile, it would silently fall back to a plain sheet, which is
/// exactly the kind of regression nobody notices for a month.
private enum PlayerTransition {
    static let id = "quietcast.player"
}

extension View {
    /// The mini player in the tab view's accessory slot, on both iOS 26.0 and
    /// 26.1.
    ///
    /// `tabViewBottomAccessory(isEnabled:content:)` is **26.1+**, and it is the
    /// overload this app wants: returning `EmptyView` from the plain one still
    /// draws the accessory, leaving an empty glass bar above the tab bar
    /// whenever nothing is playing.
    ///
    /// The deployment target was 26.1 for exactly that reason, and lowering it
    /// to 26.0 is the only thing in the tree that ever needed it. So 26.0 takes
    /// the plain overload and wears the empty capsule.
    ///
    /// **What it deliberately does not do is apply the modifier conditionally**
    /// — `if isShowing { view.tabViewBottomAccessory { … } } else { view }` is
    /// two different concrete view types, so SwiftUI rebuilds the whole
    /// `TabView` every time playback starts or stops, resetting the selected
    /// tab and every navigation path with it. An empty bar is a blemish; losing
    /// a listener's place in the Library because they pressed pause is a bug.
    ///
    /// The `#available` branch is not that problem: the OS version cannot
    /// change while the process is running, so one branch is taken for the
    /// lifetime of the app and the identity is stable.
    @ViewBuilder
    func miniPlayerAccessory<Accessory: View>(
        isShowing: Bool,
        @ViewBuilder content: () -> Accessory
    ) -> some View {
        if #available(iOS 26.1, *) {
            self.tabViewBottomAccessory(isEnabled: isShowing, content: content)
        } else {
            self.tabViewBottomAccessory(content: content)
        }
    }
}
