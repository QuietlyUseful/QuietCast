import QuietCastCore
import SwiftUI

/// Search, as a destination.
///
/// It used to be a field inside the Library, three rows of chrome down, which
/// made looking for a title something you had to already be browsing to do.
/// Apple Music, Spotify and Amazon Music all give it a tab, because recalling a
/// title you have in mind is a different job from browsing — and the commoner
/// one on a library you own.
///
/// The empty state is most of the point. A search screen that is blank until
/// you type is a screen that answers nothing; this one offers what you looked
/// for before and somewhere to go if you have not decided yet.
struct SearchView: View {
    @Environment(AppRouter.self) private var router
    @Environment(ServerStore.self) private var servers
    @Environment(PlaybackController.self) private var player
    @Environment(ProgressCoordinator.self) private var progress
    @Environment(DownloadManager.self) private var downloads

    @State private var store = SearchStore()
    @State private var query = ""
    @State private var signingIntoKind: ServerKind?
    /// Groups the listener has opened out past their preview.
    @State private var expandedGroups: Set<SearchLayout.Group> = []
    @State private var addingToPlaylist: MediaEntry?
    /// This tab's pages, held so a long press's Go to actions can push.
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                ForEach(servers.failureNotices) { notice in
                    ServerFailureBanner(
                        notice: notice,
                        onSignIn: { signingIntoKind = notice.kind },
                        onRetry: { Task { await servers.reconnect(id: notice.id) } }
                    )
                }

                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(QuietColours.background.ignoresSafeArea())
            .navigationTitle("Search")
            .navigationDestination(for: MediaEntry.self) { entry in
                // Opening a result is choosing the query that found it.
                CollectionDetailView(parent: entry)
                    .onAppear { store.commit(query) }
            }
            .sheet(item: $signingIntoKind) { kind in
                ServerSetupView(initialKind: kind)
                    .environment(servers)
            }
            .sheet(item: $addingToPlaylist) { track in
                AddToPlaylistSheet(track: track)
            }
            // **Always shown**, not left to the automatic placement. Inside a
            // `role: .search` tab over a list, the automatic drawer started
            // collapsed on iOS 27, so the tab opened on recents with nowhere
            // visible to type (developer's screenshot, 2026-09-27).
            .searchable(
                text: $query,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: prompt
            )
            // Submitting is choosing: only now does the query become a recent.
            .onSubmit(of: .search) {
                store.commit(query)
            }
            .onChange(of: query) { _, value in
                expandedGroups = []
                store.search(value)
            }
            .task(id: servers.attachment) {
                store.attach(servers: servers.serversByKind)
            }
        }
        // On the stack, so every page pushed on it has it too.
        .environment(\.quietOpenPage) { path.append($0) }
    }

    /// Never names a medium. Results come from every connected server, so
    /// "Search audiobooks" over music results would be worse than saying
    /// nothing.
    private var prompt: String {
        servers.connectedKinds.count > 1 ? String(localized: "Your libraries") : String(localized: "Search")
    }

    @ViewBuilder
    private var content: some View {
        if !store.isConnected {
            offlineContent
        } else {
            switch store.state(for: query) {
            case .idle: idleState
            case .tooShort: tooShortState
            case .searching:
                ScrollView { QuietSkeletonList() }
                    .scrollDisabled(true)
                    .quietSkeleton("Searching")
            case .failed:
                ContentUnavailableView {
                    Label("Can't reach your server", systemImage: "wifi.slash")
                } description: {
                    Text(unansweredMessage)
                } actions: {
                    Button("Try again") { store.search(query) }
                        .buttonStyle(.glassProminent)
                }
            case .nothingFound:
                if offersFindNewPodcasts {
                    // Nothing in the library, and somewhere else to look.
                    List {
                        Section {
                            ContentUnavailableView.search(text: trimmedQuery)
                                .listRowBackground(Color.clear)
                        }
                        findNewPodcastsSection
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .scrollDismissesKeyboard(.immediately)
                } else {
                    ContentUnavailableView.search(text: trimmedQuery)
                }
            case .found: results
            }
        }
    }

    /// Core's rule (`PodcastSubscribing.offersFindNew`): the server's admin,
    /// with something typed.
    private var offersFindNewPodcasts: Bool {
        PodcastSubscribing.offersFindNew(for: trimmedQuery, canAdd: AppServices.shared.canAddPodcasts)
    }

    /// One row under the library's own results. **Nothing is asked until it
    /// is tapped**: what someone types to find their own music is not passed
    /// to the podcast directory by their server, a letter at a time.
    private var findNewPodcastsSection: some View {
        Section {
            Button {
                router.route(to: .addPodcast(term: trimmedQuery))
            } label: {
                Label {
                    Text(verbatim: PodcastSubscribing.findNew(for: trimmedQuery))
                        .foregroundStyle(QuietColours.textPrimary)
                } icon: {
                    Image(systemName: "plus.magnifyingglass")
                        .foregroundStyle(QuietAccent.podcast.colour)
                }
            }
            .listRowBackground(QuietColours.surface)
        }
    }

    /// Not "no results" — nothing has been asked yet. The store refuses to
    /// send a one-character query, and reading the resulting empty list as an
    /// answer is what made the first letter of every search report failure on
    /// a library that had the thing.
    private var tooShortState: some View {
        ContentUnavailableView {
            Label("Keep typing", systemImage: "magnifyingglass")
        } description: {
            Text("Search needs at least \(SearchStore.minimumLength) characters.")
        }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - No server reachable

    /// What downloaded audio is on the device at all, regardless of query —
    /// used both to decide whether there is anything to search and to filter
    /// against as the query changes.
    private var offlineManifests: [DownloadManifest] {
        downloads.manifests
    }

    /// Search spans every connected server and cannot span none, so this is
    /// the one screen that falls back to a genuinely different source rather
    /// than a differently-worded version of the same dead end: what is
    /// already on the device, filtered by the same field.
    @ViewBuilder
    private var offlineContent: some View {
        switch OfflineSearchState(query: query, manifests: offlineManifests, hasAnyServer: servers.hasAnyServer) {
        case .ready: offlineIdleState
        case .unreachable, .nothingConnected: notConnectedState
        case .tooShort: tooShortState
        case .nothingFound: ContentUnavailableView.search(text: trimmedQuery)
        case .found: offlineResults(OfflineLibrary.search(trimmedQuery, in: offlineManifests))
        }
    }

    /// Distinguishes "nothing has ever been configured" from "nothing can be
    /// reached right now" — the Library learned this the same way: the same
    /// copy for both reads as an invitation to reconfigure a server that
    /// already exists.
    @ViewBuilder
    private var notConnectedState: some View {
        if servers.hasAnyServer {
            ContentUnavailableView {
                Label("Can't reach your server", systemImage: "wifi.slash")
            } description: {
                Text("Search will come back once it answers again.")
            } actions: {
                // An empty state offers an action (design system §9). The same
                // retry the other screens offer: every failed connection again.
                Button("Try again") {
                    Task {
                        for failed in servers.failedConnections {
                            await servers.reconnect(id: failed.id)
                        }
                    }
                }
                .buttonStyle(.glassProminent)
            }
        } else {
            ContentUnavailableView {
                Label("Nothing connected", systemImage: "externaldrive.badge.wifi")
            } description: {
                Text("Connect a server and everything on it becomes searchable here.")
            } actions: {
                // Home and Library both offer this; Search, the one screen
                // whose whole purpose needs a server, did not.
                Button("Connect a server") {
                    router.route(to: .serverSetup)
                }
                .buttonStyle(.glassProminent)
            }
        }
    }

    private var offlineIdleState: some View {
        ContentUnavailableView {
            Label("Search your downloads", systemImage: "arrow.down.circle")
        } description: {
            Text("Nothing else can be reached right now.")
        }
    }

    private func offlineResults(_ sections: [(kind: MediaKind, entries: [MediaEntry])]) -> some View {
        List {
            ForEach(sections, id: \.kind) { section in
                Section(Self.sectionTitle(for: section.kind)) {
                    ForEach(section.entries) { entry in
                        offlineRow(for: entry, within: section.entries)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.immediately)
    }

    @ViewBuilder
    private func offlineRow(for entry: MediaEntry, within entries: [MediaEntry]) -> some View {
        Button {
            QuietHaptics.toggle.play()
            playOffline(entry, within: entries)
        } label: {
            MediaRow(
                entry: entry,
                resolveArtwork: { entry in
                    guard case let .url(url) = entry.artwork else { return nil }
                    return url
                },
                progress: progress.progress(for: entry.id),
                isDownloaded: true
            )
        }
        .buttonStyle(.quietPress)
        .listRowBackground(QuietColours.surface)
    }

    /// Plays a downloaded result with no server involved, the same way the
    /// Library and Home's own offline fallbacks do.
    private func playOffline(_ entry: MediaEntry, within entries: [MediaEntry]) {
        player.resolveItem = { [downloads] entry in
            guard let item = await downloads.offlineItem(for: entry.id) else {
                throw ServerError.notFound(entry.id)
            }
            return item
        }
        guard let index = entries.firstIndex(of: entry) else {
            Task { await player.play(entry: entry) }
            return
        }
        Task { await player.play(entries: entries, startingAt: index) }
    }

    // MARK: - Before anything is typed

    /// What was searched for before, and where to go instead.
    ///
    /// Both halves earn their place: recents are how a search screen is used
    /// second time onwards, and the browse rows mean an empty field is not a
    /// dead end for someone who opened the tab without a title in mind.
    private var idleState: some View {
        List {
            if !store.recents.isEmpty {
                Section {
                    ForEach(store.recents, id: \.self) { recent in
                        Button {
                            query = recent
                            store.search(recent)
                        } label: {
                            Label(recent, systemImage: "clock.arrow.circlepath")
                                .foregroundStyle(QuietColours.textPrimary)
                                .quietTappableRow()
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(QuietColours.surface)
                        .swipeActions {
                            Button("Remove", role: .destructive) {
                                store.removeRecent(recent)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Recent")
                        Spacer()
                        // Local, and honoured locally. An app with no accounts
                        // that still kept a permanent record of what you looked
                        // for would be keeping the wrong promise.
                        Button("Clear") {
                            QuietHaptics.removal.play()
                            store.clearRecents()
                        }
                        .font(QuietTypography.caption)
                        .textCase(nil)
                    }
                }
            }

            Section("Browse") {
                ForEach(browseDestinations, id: \.self) { filter in
                    Button {
                        // The Library already knows what each filter asks the
                        // server for; routing there is what stops this screen
                        // growing a second, disagreeing copy of that knowledge.
                        router.route(to: .library)
                        router.pendingLibraryFilter = filter
                    } label: {
                        Label(filter.title, systemImage: filter.emptySymbolName)
                            .foregroundStyle(QuietColours.textPrimary)
                            .quietTappableRow()
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(QuietColours.surface)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    /// One way in per connected kind, in the Library's own reading order — so
    /// nothing is offered for a server that is not there.
    private var browseDestinations: [LibraryFilter] { store.browseFilters }

    // MARK: - Results

    /// A top result, then one group per kind of thing (Artists, Albums, Songs,
    /// Books, Shows and so on), each showing a few rows until opened out.
    ///
    /// This was one group per *server kind*, so "Music" was artists, albums and
    /// songs in the server's order with nothing to say which row was which:
    /// "messy as hell" (developer, 2026-09-27). The arrangement is decided in
    /// Core, `SearchLayout`, where it is tested.
    private var unansweredMessage: String {
        String(localized: "\(store.unansweredServers.formatted(.list(type: .and))) didn't answer, so some results may be missing.")
    }

    private var results: some View {
        List {
            if let top = store.layout.topResult {
                Section("Top result") {
                    row(for: top, isTop: true)
                }
            }
            ForEach(store.layout.sections) { section in
                let expanded = expandedGroups.contains(section.group)
                let shown = expanded ? section.entries : Array(section.entries.prefix(section.group.previewCount))
                Section(section.group.title) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, entry in
                        row(for: entry, isTop: false)
                    }
                    // The server's next page, once what it sent is all on
                    // screen: "Show all" opens out the first page, this goes
                    // past it.
                    if expanded || section.entries.count <= section.group.previewCount,
                       store.moreAvailable.contains(section.group) {
                        loadMoreRow(for: section.group)
                    }
                    if section.entries.count > section.group.previewCount {
                        Button(expanded ? "Show fewer" : "Show all") {
                            withAnimation {
                                if expanded {
                                    expandedGroups.remove(section.group)
                                } else {
                                    expandedGroups.insert(section.group)
                                }
                            }
                        }
                        .font(QuietTypography.itemSubtitle)
                        .listRowBackground(QuietColours.surface)
                    }
                }
            }
            if !store.failedKinds.isEmpty {
                Section {
                    Text(unansweredMessage)
                        .font(QuietTypography.itemSubtitle)
                        .foregroundStyle(QuietColours.textSecondary)
                    Button("Try again") { store.search(query) }
                }
                .listRowBackground(QuietColours.surface)
            }
            // The library's results stay first.
            if offersFindNewPodcasts { findNewPodcastsSection }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        // Typing and scrolling are different intentions. Dismissing the
        // keyboard on the first drag is what gives the results the screen.
        .scrollDismissesKeyboard(.immediately)
    }

    /// "Load more", or a spinner in its place while the page is on its way.
    @ViewBuilder
    private func loadMoreRow(for group: SearchLayout.Group) -> some View {
        if store.loadingMore.contains(group) {
            ProgressView()
                .frame(maxWidth: .infinity, alignment: .leading)
                .listRowBackground(QuietColours.surface)
        } else {
            Button("Load more") {
                Task {
                    if !(await store.loadMore(group)) {
                        QuietHaptics.failure.play()
                        router.showToast("Can't reach your server", isFailure: true)
                    }
                }
            }
            .font(QuietTypography.itemSubtitle)
            .listRowBackground(QuietColours.surface)
        }
    }

    @ViewBuilder
    private func row(for entry: MediaEntry, isTop: Bool) -> some View {
        let label = MediaRow(
            entry: entry,
            resolveArtwork: { await store.artworkURL(for: $0) },
            progress: progress.progress(for: entry.id),
            isDownloaded: downloads.isDownloaded(entry.id),
            isCircular: entry.role == .artist || entry.role == .author,
            detail: SearchLayout.detail(for: entry),
            showsQuality: false
        )

        // A track or an episode plays; everything else opens (`EntryTap`).
        // Either way the query was chosen, so it becomes a recent.
        Group {
            if entry.tap(in: .searching) == .play {
                Button {
                    QuietHaptics.toggle.play()
                    store.commit(query)
                    play(entry)
                } label: { label }
                .buttonStyle(.quietPress)
            } else {
                NavigationLink(value: entry) { label }
                    .buttonStyle(.quietPress)
            }
        }
        .listRowBackground(QuietColours.surface)
        .accessibilityActions { entryMenu(for: entry) }
        .contextMenu {
            entryMenu(for: entry)
        }
    }

    /// One definition, used as both the long-press menu and the custom
    /// accessibility actions — so the two cannot offer different things.
    @ViewBuilder
    private func entryMenu(for entry: MediaEntry) -> some View {
        QuietEntryMenu(
            entry: entry,
            isDownloaded: downloads.isDownloaded(entry.id),
            isFavourite: entry.isFavourite,
            supportsFavourites: servers.supportsFavourites(for: entry.id.kind),
            supportsPlaylistEditing: servers.supportsPlaylistEditing(for: entry.id.kind),
            isFinished: progress.progress(for: entry.id)?.isFinished ?? false,
            playNext: { Task { await player.playNextOrStart(entry) } },
            addToQueue: { Task { await player.addToQueueOrStart(entry) } },
            toggleFavourite: { toggleFavourite(entry) },
            addToPlaylist: { addingToPlaylist = entry },
            toggleDownload: { Task { await toggleDownload(entry) } },
            toggleFinished: {
                Task { await QuietPlayedToggle.toggle(entry, progress: progress, router: router) }
            }
        )
    }

    /// Download or remove, through `DownloadManager.toggle`, which decides and
    /// reports; `QuietDownloadFeedback` says what happened. This was one of
    /// five hand-copied bodies, and it returned in silence when the server did
    /// not answer.
    /// See `LibraryView.toggleFavourite`: a refusal is said, not swallowed.
    private func toggleFavourite(_ entry: MediaEntry) {
        Task {
            if await store.toggleFavourite(entry) {
                QuietHaptics.toggle.play()
            } else {
                QuietHaptics.failure.play()
                router.showToast("Couldn't update favourites", isFailure: true)
            }
        }
    }

    private func toggleDownload(_ entry: MediaEntry) async {
        let outcome = await downloads.toggle(
            entry,
            children: { try await store.children(of: entry) },
            resolve: { try await store.downloadItem(for: $0) }
        )
        QuietDownloadFeedback.present(outcome, on: router)
    }

    /// Plays a result alongside the rest of its group, so one can roll into the
    /// next — which is also what makes next/previous mean anything on the lock
    /// screen. Its own group rather than every result, because rolling from a
    /// track into an audiobook is not what anyone meant.
    private func play(_ entry: MediaEntry) {
        // The songs (or episodes) shown with it, in the order shown
        // (`SearchLayout.playQueue`); both rules are Core's, Android's too.
        Task { await AppServices.shared.play(entry, within: store.layout.playQueue(for: entry)) }
    }

    private static func sectionTitle(for kind: MediaKind) -> String {
        kind.collectionTitle
    }
}
