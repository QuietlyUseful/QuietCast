import SwiftUI
import QuietCastCore

/// The Home tab.
///
/// Two shelves, per the design: what you are part way through, and what is new
/// across every connected server. Server status has moved to Settings — a screen
/// you look at every launch is the wrong home for configuration you touch twice
/// a year.
struct HomeView: View {
    @Environment(AppRouter.self) private var router
    @Environment(ServerStore.self) private var servers
    @Environment(PlaybackController.self) private var player
    @Environment(ProgressCoordinator.self) private var progress
    @Environment(DownloadManager.self) private var downloads
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = HomeStore()
    /// Held in state rather than computed in `body`.
    ///
    /// `.navigationTitle(Self.greetingText())` evaluated whenever the body
    /// happened to run, which on a screen left open is "not again for hours" —
    /// so a session carried across noon kept saying "Good morning" until
    /// something unrelated invalidated the view.
    @State private var greeting = HomeView.greetingText()
    /// Which server the failure banner was asking about, so the sheet opens on
    /// that server's own page rather than on the list.
    @State private var signingIntoKind: ServerKind?
    @State private var addingToPlaylist: MediaEntry?
    /// This tab's pages, held so a long press's Go to actions can push.
    @State private var path = NavigationPath()
    var openSettings: () -> Void

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
            // A server that stops answering removes its shelves and says nothing.
            // This is the screen the app opens on, so it is the screen where a
            // server going away is actually noticed — and until now the only
            // place that said so was the Library tab.
            ForEach(servers.failureNotices) { notice in
                ServerFailureBanner(
                    notice: notice,
                    onSignIn: { signingIntoKind = notice.kind },
                    onRetry: { Task { await servers.reconnect(id: notice.id) } }
                )
            }

            Group {
                if !store.isConnected {
                    if offlineShelves.isEmpty, resumables.isEmpty, continueListening.isEmpty {
                        connectPrompt
                    } else {
                        offlineShelvesView
                    }
                } else if store.isLoading {
                    loadingShelves
                } else if resumables.isEmpty, store.continueListening.isEmpty, store.recentlyAdded.isEmpty, store.played.isEmpty {
                    ContentUnavailableView {
                        Label("Nothing here yet", systemImage: "music.note.list")
                    } description: {
                        Text("Once you start listening, what you're part way through appears here.")
                    } actions: {
                        // An empty state that only explains itself is a dead end.
                        // The library is the one place this can usefully lead.
                        Button("Browse your library") {
                            router.route(to: .library)
                        }
                        .quietEmptyStateAction()
                    }
                } else {
                    shelves
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Connected → loading → shelves used to cut between three completely
            // different layouts with no transition at all, which on a cold launch
            // reads as the screen glitching rather than filling in.
            .animation(.easeInOut(duration: 0.28), value: store.isLoading)
            .animation(.easeInOut(duration: 0.28), value: store.isConnected)
            }
            .background(QuietColours.background.ignoresSafeArea())
            .sheet(item: $signingIntoKind) { kind in
                ServerSetupView(initialKind: kind)
                    .environment(servers)
            }
            .sheet(item: $addingToPlaylist) { track in
                AddToPlaylistSheet(track: track)
            }
            .navigationDestination(for: MediaEntry.self) { entry in
                CollectionDetailView(parent: entry)
            }
            .navigationTitle(greeting)
            // Wakes at the next boundary rather than polling: three times a day
            // at most, and only while Home is on screen.
            .task {
                while !Task.isCancelled {
                    greeting = Self.greetingText()
                    let delay = Self.secondsUntilNextGreeting()
                    try? await Task.sleep(for: .seconds(delay))
                    if Task.isCancelled { return }
                }
            }
            // Coming back from the background is the other way the clock moves
            // without this view running.
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { greeting = Self.greetingText() }
            }
            // A resumable card arriving — first play of a kind this launch, or
            // one that stops counting as finished. Nothing here is keyed to the
            // transport any more, so this cannot fire on a pause.
            .animation(.easeInOut(duration: 0.25), value: resumables.count)
            // The Up Next toolbar button is gone with the RSS queue sheet. The
            // queue belongs inside the player, which is where iOS listeners look
            // for it and where it can show what is actually playing.
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { openSettings() } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                }
            }
            .task(id: servers.attachment) {
                store.attach(servers: servers.serversByKind)
                // **From disk first, then from the server.** Positions before
                // the shelves that display them was the fix for a cold launch
                // building the resume shelf from nothing — but it put a
                // network request in front of the one shelf that does not need
                // one, and `refreshAll` on a weak signal does not fail so much
                // as hold. `knownProgress` is read locally in `prepare()`, so
                // there is already an answer worth drawing before anything is
                // asked of a server.
                await store.load(progress: progress.knownProgress)
                // Then the server's view, and a rebuild with it. Throttled
                // inside the coordinator, so this is not a second request; the
                // second `load` finds `hasLoadedOnce` and rebuilds only the
                // resume shelf.
                await progress.refreshAll()
                await store.load(progress: progress.knownProgress)
            }
            // Only the resume shelf. Positions change every ten seconds while
            // something plays, and rebuilding the other shelves that often meant
            // a request per podcast show, repeatedly.
            .task(id: progress.resumeSignature) {
                await store.refreshContinueListening(progress: progress.knownProgress)
            }
            .refreshable {
                await progress.refreshAll(force: true)
                await servers.refreshContent()
                await store.load(progress: progress.knownProgress)
            }
            // A refresh asked for anywhere: this pull, a collection page's,
            // or Settings. See `ServerStore.refreshContent`.
            .onChange(of: servers.contentGeneration) {
                Task { await store.load(progress: progress.knownProgress, force: true) }
            }
        }
        // On the stack, so every page pushed on it has it too.
        .environment(\.quietOpenPage) { path.append($0) }
    }

    /// Shaped like `shelves`, so the real thing lands without the page moving.
    /// A centred spinner told you nothing and then jumped.
    private var loadingShelves: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: QuietMetrics.Spacing.shelf) {
                ForEach(0..<3, id: \.self) { _ in
                    QuietSkeletonShelf()
                }
            }
            .padding(.vertical, 12)
        }
        .scrollDisabled(true)
        .quietSkeleton("Loading your library")
    }

    private var shelves: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                // The last thing that was playing used to get a band of its own,
                // "Pick up where you left off", stacked directly above a shelf
                // that answers the same question — two headings, two card
                // shapes, one idea. It is now simply the first card of
                // Continue listening, which is where a listener was already
                // looking for it.
                if !resumables.isEmpty || !continueListening.isEmpty {
                    shelf(
                        // `String(localized:)`, because `shelf` takes a
                        // `String` (two of its three callers build theirs at
                        // run time) and a literal handed to a `String`
                        // parameter is verbatim: this heading, the first words
                        // on the first screen, read "Continue listening" in
                        // German (seen on screen, 2026-10-02).
                        title: String(localized: "Continue listening"),
                        systemImage: "play.circle",
                        entries: continueListening,
                        resumables: resumables,
                        showsProgress: true,
                        // The shelf a listener opened the app for: larger
                        // cards than the "new" shelves under it, and each
                        // says what kind of thing it is (1.4).
                        // The one shelf where a book plays rather than opens.
                        // Every card here is something already part way
                        // through, and a shelf called "Continue listening" that
                        // showed you a page instead of continuing would be
                        // answering a question nobody asked.
                        booksPlay: true,
                        // Deliberately none. This shelf mixes kinds, and every
                        // Library filter belongs to exactly one — "In progress"
                        // would show books alone and quietly drop the podcast
                        // half of what is on screen. A link that shows less than
                        // the thing it links from is worse than no link.
                        seeAll: nil,
                        leads: true
                    )
                }

                ForEach(store.recentlyAdded) { section in
                    shelf(
                        title: Self.shelfTitle(for: section.kind),
                        // The kind's own symbol, not the same `sparkles` three
                        // times over — repeating one icon down the page makes
                        // three distinct shelves look like one repeated block.
                        systemImage: QuietAccent(section.kind).symbolName,
                        entries: section.entries,
                        showsProgress: false,
                        // A book here opens, exactly as it does in the Library.
                        // Tapping a twenty-hour book you have never started and
                        // being dropped into hour one is the same mistake the
                        // Library used to make.
                        booksPlay: false,
                        seeAll: LibraryFilter.seeAll(from: section.kind)
                    )
                }

                // Music's Recently played and Most played (`HomeStore.played`):
                // Spotify's two shelves this Home lacked. Each opens the
                // Library on its sort.
                ForEach(store.played) { section in
                    shelf(
                        title: section.sort.title,
                        systemImage: section.sort.symbolName,
                        entries: section.entries,
                        showsProgress: false,
                        booksPlay: false,
                        seeAll: section.seeAll,
                        seeAllSort: section.sort
                    )
                }
            }
            .padding(.vertical, 12)
        }
    }

    /// - Parameter booksPlay: whether a tap on a book starts it or opens it.
    ///   A book is the one entry that is both an item and a container, so this
    ///   is the only thing a shelf has to decide for itself. Everything else
    ///   answers for itself: an episode or a track plays, a show or an album
    ///   opens.
    /// - Parameter resumable: a saved queue to offer as the shelf's first card.
    ///   Kept separate from `entries` because tapping it has to restore that
    ///   queue and its offset, not start the entry on its own — the difference
    ///   between carrying on with an album at track 17 and starting track 17
    ///   with nothing behind it.
    private func shelf(
        title: String,
        systemImage: String,
        entries: [MediaEntry],
        resumables: [PlaybackSnapshot] = [],
        showsProgress: Bool,
        booksPlay: Bool,
        seeAll: LibraryFilter?,
        seeAllSort: LibrarySort? = nil,
        leads: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Label(title, systemImage: systemImage)
                    .font(QuietTypography.section)
                    .foregroundStyle(QuietColours.textPrimary)
                    .accessibilityAddTraits(.isHeader)

                Spacer(minLength: 8)

                // A shelf is a dozen items out of a library, and the horizontal
                // scroller gave no sign that there was more behind it — nor any
                // way to reach it without knowing which Library filter asks the
                // same question.
                if let seeAll {
                    Button {
                        QuietHaptics.selection.play()
                        router.routeToLibrary(filter: seeAll, sort: seeAllSort)
                    } label: {
                        HStack(spacing: 3) {
                            Text("See all")
                            Image(systemName: "chevron.right").font(.caption2)
                        }
                        .font(QuietTypography.caption.weight(.semibold))
                        .foregroundStyle(QuietColours.accent)
                        .quietMinimumTarget()
                    }
                    .buttonStyle(.quietPressRow)
                    // The title as it is: lowercasing a translated
                    // heading is wrong in German, where nouns keep their
                    // capitals, and makes no difference to how it is spoken.
                    .accessibilityLabel("See all \(title)")
                }
            }
            .padding(.horizontal, 20)

            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 14) {
                    // Identified by the entry, not by position: these come and
                    // go as the player takes one over and hands the previous
                    // one back, and an index would animate the wrong card out.
                    ForEach(resumables, id: \.current?.id) { resumable in
                        if let entry = resumable.current {
                        HomeCard(
                            entry: entry,
                            store: store,
                            // The real position when there is one, so a resumed
                            // podcast draws the same ring and the same "2h 50m
                            // left" as the cards beside it. Music has none —
                            // `detailOverride` is what covers that case.
                            progress: progress.progress(for: entry.id),
                            opens: false,
                            isDownloaded: downloads.isDownloaded(entry.id),
                            onQueue: queue,
                            onToggleDownload: { toggleDownload($0) },
                            isFinished: progress.progress(for: entry.id)?.isFinished ?? false,
                            onToggleFinished: { markFinished($0) },
                            supportsPlaylistEditing: servers.supportsPlaylistEditing(for: entry.id.kind),
                            onAddToPlaylist: { addingToPlaylist = $0 },
                            detailOverride: HomeStore.ContinueListening.detail(
                                for: resumable,
                                progress: progress.progress(for: entry.id)
                            ),
                            hintOverride: String(localized: "Carries on from where you stopped."),
                            leads: leads
                        ) {
                            // This snapshot, not "the newest" — the whole point
                            // of there being more than one card.
                            Task { await AppServices.shared.resume(resumable) }
                        }
                        .transition(.opacity)
                        }
                    }

                    ForEach(entries) { entry in
                        if plays(entry, booksPlay: booksPlay) {
                            HomeCard(
                                entry: entry,
                                store: store,
                                progress: showsProgress ? progress.progress(for: entry.id) : nil,
                                opens: false,
                                isDownloaded: downloads.isDownloaded(entry.id),
                                onQueue: queue,
                                onToggleDownload: { toggleDownload($0) },
                                isFinished: progress.progress(for: entry.id)?.isFinished ?? false,
                                onToggleFinished: { markFinished($0) },
                                supportsPlaylistEditing: servers.supportsPlaylistEditing(for: entry.id.kind),
                                onAddToPlaylist: { addingToPlaylist = $0 },
                                leads: leads
                            ) {
                                play(entry, within: entries)
                            }
                        } else {
                            // A podcast show has episodes, not audio. Opening it
                            // is the only sensible thing a tap can do — and a
                            // book that has not been started wants the same.
                            //
                            // `HomeCard` is a `Button` internally, and nesting a
                            // real `Button` inside a `NavigationLink`'s label —
                            // even with `.allowsHitTesting(false)` on it — was
                            // enough to eat the tap: the card sat there and the
                            // whole shelf did nothing. `action: nil` below skips
                            // that inner `Button` entirely, so the tap has
                            // nothing to compete with the `NavigationLink` for.
                            // An episode isn't a container itself, so a tap
                            // opens its show — `podcastShowEntry` derives
                            // that from the episode's own id. Everything else
                            // that reaches here (an album, a book) already is
                            // the container to open.
                            NavigationLink(value: entry.podcastShowEntry ?? entry) {
                                HomeCard(
                                    entry: entry,
                                    store: store,
                                    progress: nil,
                                    opens: true,
                                    isDownloaded: downloads.isDownloaded(entry.id),
                                    onQueue: queue,
                                    onToggleDownload: { toggleDownload($0) },
                                    isFinished: progress.progress(for: entry.id)?.isFinished ?? false,
                                    onToggleFinished: { markFinished($0) },
                                    leads: leads,
                                    action: nil
                                )
                            }
                            .buttonStyle(.quietPress)
                        }
                    }
                }
                // Marks the cards as the things a snap aligns to.
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            // Shelves snap to card boundaries.
            //
            // There was no snapping anywhere in the app — grep found zero uses
            // of `scrollTargetBehavior`, `scrollTargetLayout` or
            // `contentMargins` — so every shelf free-scrolled and came to rest
            // wherever momentum left it, with a card sliced down the middle at
            // the trailing edge in every screenshot ever taken of Home. Apple
            // Music, Spotify and Amazon Music all snap.
            .scrollTargetBehavior(.viewAligned)
            // `contentMargins` rather than `.padding` on the `HStack`: padding
            // sits *inside* the scrollable content, so the leading inset
            // scrolled away with the cards. This insets the content itself, so
            // the first card lines up with the shelf title above it and stays
            // lined up.
            .contentMargins(.horizontal, QuietMetrics.screenInset, for: .scrollContent)
        }
    }

    private var connectPrompt: some View {
        ContentUnavailableView {
            Label("Nothing connected", systemImage: "externaldrive.badge.wifi")
        } description: {
            Text("Connect Navidrome for music, or Audiobookshelf for audiobooks and podcasts.")
        } actions: {
            Button("Connect a server") {
                router.route(to: .serverSetup)
            }
            .quietEmptyStateAction()
        }
    }

    /// Downloaded audio, grouped by kind. What Home falls back to instead of
    /// `connectPrompt` when no server is reachable but something already on the
    /// device is — the exact case a first-launch "Connect a server" prompt reads
    /// as broken over: a server is configured, and there is a full library of
    /// one album or book sitting right there with nothing offering it.
    private var offlineShelves: [(kind: MediaKind, entries: [MediaEntry])] {
        OfflineLibrary.shelves(from: downloads.manifests)
    }

    private var offlineShelvesView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                // **First here too, and for the same reason it is first when
                // connected.** With no server this screen used to be a flat
                // list of everything downloaded — which answers "what do I
                // have", not "what was I in the middle of", and buried a book
                // eight hours in among forty tracks. `HomeStore` resolves
                // these rows from the download manifests when no server can
                // answer, so the shelf is the same shelf.
                if !resumables.isEmpty || !continueListening.isEmpty {
                    shelf(
                        // `String(localized:)`, because `shelf` takes a
                        // `String` (two of its three callers build theirs at
                        // run time) and a literal handed to a `String`
                        // parameter is verbatim: this heading, the first words
                        // on the first screen, read "Continue listening" in
                        // German (seen on screen, 2026-10-02).
                        title: String(localized: "Continue listening"),
                        systemImage: "play.circle",
                        entries: continueListening,
                        resumables: resumables,
                        showsProgress: true,
                        booksPlay: true,
                        seeAll: nil,
                        leads: true
                    )
                }

                ForEach(offlineShelves, id: \.kind) { section in
                    shelf(
                        title: Self.downloadedShelfTitle(for: section.kind),
                        systemImage: "arrow.down.circle",
                        entries: section.entries,
                        showsProgress: true,
                        // Every offline entry is a leaf — a track, a whole book,
                        // or one episode, never a container — so a tap always
                        // plays it, the same as Continue listening. `play`
                        // still asks `store` first, which has no server to ask
                        // and throws immediately; the controller's own
                        // `resolveOffline` fallback (wired in `AppServices`)
                        // is what actually plays these from disk.
                        booksPlay: true,
                        seeAll: nil
                    )
                }
            }
            .padding(.vertical, 12)
        }
    }

    /// Resuming is the whole point of the shelf, so playback starts from the
    /// saved position — the controller asks the coordinator where that is.
    ///
    /// Only ever called for playable entries. An earlier version fell back to
    /// playing whatever it was handed, so tapping a podcast show opened a play
    /// session for the show itself, which has no audio and failed silently.
    /// Whether a tap on this card starts audio.
    ///
    /// Kept in one place so the card's gesture and its accessibility hint cannot
    /// disagree — the hint promising playback while the tap opened a page was
    /// the shape of an earlier bug here.
    /// The snapshot worth offering back, or `nil`.
    ///
    /// Hidden once it is the thing already playing: the mini player is showing
    /// it, and a card saying "pick up where you left off" about audio currently
    /// coming out of the phone is nonsense.
    /// The saved queues to offer as the leading cards of Continue listening.
    ///
    /// **One per kind**, because an album and a podcast are two separate things
    /// to carry on with — see `PlaybackSnapshotStore`, where keeping only the
    /// newest lost a listener's album outright. Which of them to show is
    /// `HomeStore.ContinueListening.resumables`, where a test can reach it, and
    /// it deliberately does not consult the transport.
    private var resumables: [PlaybackSnapshot] {
        HomeStore.ContinueListening.resumables(AppServices.shared.lastPlayed.resumables) { id in
            progress.progress(for: id)?.isFinished ?? false
        }
    }

    /// Continue listening with the resumable item's own row taken out.
    /// The rule itself lives in `HomeStore.ContinueListening`, where a test can reach it.
    private var continueListening: [MediaEntry] {
        HomeStore.ContinueListening.entries(store.continueListening, excluding: resumables)
    }

    private func plays(_ entry: MediaEntry, booksPlay: Bool) -> Bool {
        guard entry.isPlayable else { return false }
        switch entry.role {
        // A podcast episode is the same case as a book: playable on its own,
        // but on a shelf of things not yet started, tapping it should open
        // the show first — the same `booksPlay` flag already tells the
        // difference between that and Continue Listening, where an episode
        // already part way through should resume immediately.
        case .book, .episode: return booksPlay
        default: return true
        }
    }

    /// Play next, or add to the end. The same wiring the Library uses.
    private func queue(_ entry: MediaEntry, next: Bool) {
        player.resolveItem = { [store] entry in
            try await store.playbackItem(for: entry)
        }
        Task {
            if next {
                await player.playNextOrStart(entry)
            } else {
                await player.addToQueueOrStart(entry)
            }
            router.showToast(next ? "Playing next" : "Added to queue")
        }
    }

    /// An album or a show is a container: what gets downloaded is its children.
    /// Marks something played or unplayed from the shelf it is sitting on.
    ///
    /// Confirmed with a toast, because the effect is that the card **disappears
    /// from Continue listening** — an action whose only visible result is
    /// something vanishing needs to say what it did.
    private func markFinished(_ entry: MediaEntry) {
        Task {
            await QuietPlayedToggle.toggle(entry, progress: progress, router: router)
            await store.refreshContinueListening(progress: progress.knownProgress)
        }
    }

    /// Download or remove, through `DownloadManager.toggle`, which decides and
    /// reports; `QuietDownloadFeedback` says what happened. This was one of
    /// five hand-copied bodies, and it returned in silence when the server did
    /// not answer.
    private func toggleDownload(_ entry: MediaEntry) {
        Task {
            let outcome = await downloads.toggle(
                entry,
                children: { try await store.children(of: entry) },
                resolve: { try await store.downloadItem(for: $0) }
            )
            QuietDownloadFeedback.present(outcome, on: router)
        }
    }

    private func play(_ entry: MediaEntry, within shelf: [MediaEntry]) {
        // Core's rule (`AppServices.play(_:within:)`), Android's too.
        Task { await AppServices.shared.play(entry, within: shelf) }
    }

    /// A sentence of its own per kind, rather than "Downloaded" glued to a
    /// lowercased shelf title: word order and agreement differ by language,
    /// and the glued version was never in the catalogue at all.
    private static func downloadedShelfTitle(for kind: MediaKind) -> String {
        switch kind {
        case .music: String(localized: "Downloaded music")
        case .audiobook: String(localized: "Downloaded audiobooks")
        case .podcast: String(localized: "Downloaded episodes")
        }
    }

    private static func shelfTitle(for kind: MediaKind) -> String {
        switch kind {
        case .music: String(localized: "New music")
        case .audiobook: String(localized: "New audiobooks")
        // Episodes, not shows — the shelf lists things you can play.
        case .podcast: String(localized: "New episodes")
        }
    }

    /// Matches the design's time-of-day greeting. Which one is Core's rule.
    static func greetingText(now: Date = .now, calendar: Calendar = .current) -> String {
        switch HomeGreeting(now: now, calendar: calendar) {
        case .morning: String(localized: "Good morning")
        case .afternoon: String(localized: "Good afternoon")
        case .evening: String(localized: "Good evening")
        }
    }

    static func secondsUntilNextGreeting(now: Date = .now, calendar: Calendar = .current) -> Double {
        HomeGreeting.secondsUntilNext(now: now, calendar: calendar)
    }
}

private struct HomeCard: View {
    let entry: MediaEntry
    let store: HomeStore
    let progress: LocalProgress?
    /// Whether a tap opens the item rather than playing it. A podcast show has
    /// no audio of its own, and the hint used to promise playback regardless.
    var opens: Bool = false
    var isDownloaded: Bool = false
    /// `true` for Play next, `false` for Add to queue. One closure rather than
    /// two, because the two differ only in that flag all the way down.
    var onQueue: (MediaEntry, Bool) -> Void = { _, _ in }
    var onToggleDownload: (MediaEntry) -> Void = { _ in }
    /// Marks the entry played or unplayed. Home needs this more than any other
    /// screen: **Continue listening is the list it clears from**, and without it
    /// an episode you abandoned stays on the front page for ever.
    var isFinished: Bool = false
    var onToggleFinished: (MediaEntry) -> Void = { _ in }
    var supportsPlaylistEditing: Bool = false
    var onAddToPlaylist: (MediaEntry) -> Void = { _ in }
    /// Replaces the third line when the caller knows something better than time
    /// remaining. The resumable card uses it for "Track 17 of 36", which is the
    /// one fact about a half-finished album that a duration cannot express —
    /// music has no stored position for the usual remaining-time line to read.
    /// `nil` falls back to the normal behaviour rather than blanking the line.
    var detailOverride: String?
    /// Overrides the VoiceOver hint. Used by the resumable card, which carries
    /// on from a saved queue rather than starting the entry on its own — a
    /// difference that is invisible on screen and therefore worth saying.
    var hintOverride: String?
    /// A card of Continue listening (1.4): larger than a card of the shelves
    /// under it, and its last line begins with the kind's symbol. That shelf
    /// mixes an album, a book and an episode, and the only thing saying
    /// which was which was the colour of a progress line three points high.
    var leads: Bool = false
    /// `nil` when the card is only ever going to sit inside a `NavigationLink`'s
    /// label — see the call site in `shelf(...)`. Wrapping it in a `Button` in
    /// that case nests one interactive control inside another and can eat the
    /// tap outright, so this skips the inner `Button` rather than merely
    /// disabling its hit testing.
    var action: (() -> Void)?

    @State private var artworkURL: URL?
    @Environment(\.dynamicTypeSize) private var typeSize

    private var accent: QuietAccent { QuietAccent(entry.id.kind) }

    /// The cover's edge, and so the card's width: it grows with the text
    /// under it. At 138 points beside type three times the usual size
    /// "Track 1 of 11" was "Track 1…" (the large tour, 2026-12-28).
    private var edge: CGFloat {
        leads ? QuietMetrics.Artwork.resume(for: typeSize) : QuietMetrics.Artwork.shelf(for: typeSize)
    }

    var body: some View {
        Group {
            if let action {
                Button(action: action) { content }
                    .buttonStyle(.quietPress)
            } else {
                content
            }
        }
        .task(id: entry.id) {
            artworkURL = await store.artworkURL(for: entry)
        }
        // Long-press did nothing at all on Home, while the Library had a full
        // menu on the same content — so the same album offered five actions on
        // one screen and none on another.
        .contextMenu { menu }
        // **The same actions, reachable without a long press.** A context menu
        // is not addressable by Switch Control or Voice Control the way a
        // custom action is, and it has no affordance for anyone — while the
        // Library's *list* layout exposes the same two as swipes. The default
        // layout for albums, books, shows, artists and playlists is a grid,
        // where there are no swipes and no menu button, so a long press was the
        // only route to any of it. Same technique `MiniPlayerBar` already uses
        // for play/pause and dismiss.
        .accessibilityActions { menu }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            artwork

            Text(entry.title)
                .font(QuietTypography.itemTitle)
                .foregroundStyle(QuietColours.textPrimary)
                // **Two lines, always.** `lineLimit(2)` alone reserves only as
                // many lines as the title needs, so a one-line title left its
                // subtitle 45pt higher than its two-line neighbour's and the
                // shelf read as ragged — "Artemis / Andy Weir" sitting clear
                // above "A Faint Cold Fear (Unabridged) / Karin Slaughter"
                // right beside it. Reserving the space keeps every subtitle on
                // one line across the shelf.
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.leading)

            if let detail {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if leads {
                        Image(systemName: accent.symbolName)
                            .imageScale(.small)
                            .accessibilityHidden(true)
                    }
                    Text(detail)
                        // Two lines where the type is large: the place in
                        // an album is the whole of what this line is for.
                        .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                        .multilineTextAlignment(.leading)
                }
                .font(QuietTypography.compactItemSubtitle)
                .foregroundStyle(QuietColours.textSecondary)
            }
        }
        // On the card, not on the title: the subtitle used to size itself
        // freely, so an artist name wider than the cover widened the whole
        // card and broke the shelf's rhythm.
        .frame(width: edge, alignment: .leading)
        .contentShape(Rectangle())
        // **Inside the button's label, not around the button.** These three
        // used to sit on the `Group` *containing* the `Button`, which is the
        // one arrangement `MiniPlayerBar`'s own comment warns about: combining
        // merges every descendant into a single element and discards their
        // actions, and there the only action was the button itself. `MediaTile`
        // and `ServerRow` were already the safe shape — combined content
        // wrapped *by* a button, which keeps the button's action — and this now
        // matches them.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        // Says what happens, not which gesture causes it. VoiceOver already
        // announces "double tap to activate", and the gesture is different
        // under Switch Control and Voice Control — so naming it here was both
        // redundant and, for some users, wrong.
        .accessibilityHint(
            hintOverride
                ?? (opens
                    ? String(localized: "Opens \(entry.title).")
                    : String(localized: "Plays \(entry.title)."))
        )
    }

    @ViewBuilder
    private var menu: some View {
        QuietEntryMenu(
            entry: entry,
            isDownloaded: isDownloaded,
            // Favourites are answered from the entry's own server and need the
            // capability check the Library does. Home does not hold that, and
            // offering an action that silently fails is worse than not offering
            // it — the exact mistake §6.5 of state-of-the-app records.
            supportsFavourites: false,
            supportsPlaylistEditing: supportsPlaylistEditing,
            isFinished: isFinished,
            playNext: { onQueue(entry, true) },
            addToQueue: { onQueue(entry, false) },
            addToPlaylist: { onAddToPlaylist(entry) },
            toggleDownload: { onToggleDownload(entry) },
            toggleFinished: { onToggleFinished(entry) }
        )
    }

    private var artwork: some View {
        QuietArtwork(
            url: artworkURL,
            title: entry.title,
            kind: entry.id.kind,
            edge: edge,
            progress: progressFraction
        )
    }

    private var progressFraction: Double? {
        guard let progress, let duration = progress.duration, duration > 0 else { return nil }
        let fraction = progress.position / duration
        guard fraction > 0.005, !progress.isFinished else { return nil }
        return min(1, fraction)
    }

    /// Time remaining is more useful than a percentage when deciding whether to
    /// pick something back up.
    private var detail: String? {
        if let detailOverride { return detailOverride }
        if let progress, let duration = progress.duration, duration > progress.position {
            return (duration - progress.position).formattedRemaining
        }
        return entry.subtitle
    }

    private var accessibilityLabel: String {
        var parts = [entry.title]
        if let subtitle = entry.subtitle { parts.append(subtitle) }
        if let fraction = progressFraction {
            parts.append(String(localized: "\(Int(saturating: fraction * 100)) percent listened"))
        }
        return parts.joined(separator: ", ")
    }

}
