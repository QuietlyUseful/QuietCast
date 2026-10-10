import SwiftUI
import QuietCastCore
import os

/// The Library tab.
///
/// One tab per kind — Music, Audiobooks, Podcasts — with that kind's own filters
/// beneath it. What this replaced was a single menu holding Albums, Artists,
/// Playlists, Favourites, Audiobooks and Podcasts side by side, which asked the
/// user to pick a way of slicing music and a whole medium from the same list,
/// and left nowhere to put authors, series or unplayed episodes.
///
/// Which tabs and filters exist, and what each asks the server for, is decided
/// in `QuietCastCore` by `LibraryTab` and `LibraryFilter`. This file only draws
/// them.
struct LibraryView: View {
    @Environment(AppRouter.self) private var router
    @Environment(ServerStore.self) private var servers
    @Environment(PlaybackController.self) private var player
    @Environment(ProgressCoordinator.self) private var progress
    @Environment(DownloadManager.self) private var downloads
    /// Owned by the root, not by this view — see `QuietCastApp.RootView`'s
    /// `libraryStore` declaration and `applyPendingLibraryFilter()` for why:
    /// "See all" needs this view's own store to be reachable and reliably
    /// updatable from *outside* this view, which three attempts at doing
    /// from in here, reactively, each failed differently to provide.
    @Environment(MusicLibraryStore.self) private var store
    @State private var showingServerSetup = false
    /// Which server the failure banner was asking about, so the sheet opens on
    /// that server's own page rather than on the list.
    @State private var signingIntoKind: ServerKind?
    /// The track "Add to playlist" was tapped for. `.sheet(item:)` rather than
    /// a second `isPresented` boolean, which the rest of this file already
    /// avoids for the same reason: a view with more than one silently keeps
    /// only the last one registered.
    @State private var addingToPlaylist: MediaEntry?
    /// A `Binding`, not owned here — so a "See all" request from Home has
    /// something to pop, reset from the root's `applyPendingLibraryFilter()`
    /// rather than from an `.onChange` in this view. See that function and
    /// `store` above for why: the root is the one place a "See all" request
    /// has reliably landed.
    ///
    /// The Library tab stays mounted, and pushed, behind every other tab —
    /// that is what "comes back where you left it" means. "See all" is a
    /// different kind of request: it names an exact filter to land on right
    /// now, and without popping to root first, arriving with a book's own
    /// page (or, worse, a playlist from a different kind entirely) still on
    /// top of the stack left the filter changed underneath a screen that
    /// never updated to show it — reported as "clicking 'see all audiobooks'
    /// just reopens the playlist I was looking at".
    @Binding var path: NavigationPath
    /// The entry at the top of the browse, tracked so it can be restored.
    /// Bumped when the layout preference changes, purely to give `layout` an
    /// observable dependency — `UserDefaults` has none of its own.
    @State private var layoutRevision = 0
    @State private var scrolledID: MediaID?
    /// Which filter's anchor has already been applied, so arriving at a list
    /// restores its position once rather than fighting the user's own scrolling
    /// every time the store publishes.
    @State private var restoredFilter: LibraryFilter?

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                // A server that failed to connect used to just remove its
                // sections, so a library silently emptied with nothing saying
                // why. An expired token has to be visible and actionable.
                ForEach(servers.failedConnections) { connection in
                    ServerFailureBanner(
                        connection: connection,
                        onSignIn: { signingIntoKind = connection.descriptor.kind },
                        onRetry: { Task { await servers.reconnect(id: connection.id) } }
                    )
                }

                if store.isConnected {
                    LibraryFilterBar(
                        tabs: store.availableTabs,
                        filters: store.availableFilters,
                        tab: tabBinding,
                        filter: filterBinding
                    )
                }

                Group {
                    if !store.isConnected {
                        notConnected
                    } else {
                        filterContent
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Changing filter swapped a grid for a list instantly. Crossing
                // the two over reads as the same screen re-slicing itself rather
                // than as an unrelated screen appearing.
                .animation(.easeInOut(duration: 0.22), value: store.filter)
                .animation(.easeInOut(duration: 0.22), value: store.tab)
            }
            .background(QuietColours.background.ignoresSafeArea())
            .navigationDestination(for: MediaEntry.self) { entry in
                // One page per entry. Without the id, replacing the path
                // with another entry at the same depth ("Playing from", the
                // player's "Go to artist", a new-episode notification) kept
                // the page that was there: the new title over the old
                // page's contents, because its load runs once.
                CollectionDetailView(parent: entry)
                    .id(entry.id)
            }
            .sheet(isPresented: $showingServerSetup) {
                ServerSetupView()
                    .environment(servers)
            }
            .sheet(item: $signingIntoKind) { kind in
                ServerSetupView(initialKind: kind)
                    .environment(servers)
            }
            .sheet(item: $addingToPlaylist) { track in
                AddToPlaylistSheet(track: track)
            }
            .navigationTitle("Library")
            // In the bar, not in a fourth pinned row. The Library already
            // spends about a third of the screen on chrome before any content,
            // and a sort row would be the one that finally made the grid
            // pointless. It is also where Apple Music puts it.
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    layoutToggle
                }
                if !store.availableSorts.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        sortMenu
                    }
                }
            }
            // Keyed on which kinds are actually connected, so this re-runs as
            // servers come online or drop out. Keying on `connections.count`
            // meant it fired once at launch, before anything had connected.
            .task(id: servers.connectedKinds) {
                // Unplayed hides what has been listened to, and positions belong
                // to the coordinator rather than the browse store.
                store.isFinished = { [progress] id in
                    progress.progress(for: id)?.isFinished == true
                }
                // `attach` moves off a tab whose server has gone away, so the
                // load below is already for a tab that can answer.
                store.attach(servers: servers.serversByKind)
                await store.load()
            }
            // Every list and shelf, not only this one: see
            // `ServerStore.refreshContent`. The reload itself is the
            // `onChange` below, which this joins rather than repeats.
            .refreshable {
                await servers.refreshContent()
                await store.load()
            }
            .onChange(of: servers.contentGeneration) {
                Task { await store.load(force: true) }
            }
        }
    }

    private var tabBinding: Binding<LibraryTab> {
        Binding(get: { store.tab }, set: { store.select($0) })
    }

    private var filterBinding: Binding<LibraryFilter> {
        Binding(get: { store.filter }, set: { store.select($0) })
    }

    private static func sectionTitle(for kind: MediaKind) -> String {
        kind.collectionTitle
    }

    /// Only the orderings this filter can actually be given, on the server that
    /// answers it. `MusicLibraryStore.availableSorts` decides; this draws.
    ///
    /// A checkmark rather than a value on the button, because the button also
    /// has to be legible at 24pt in a bar — and the current sort is on screen
    /// the moment the menu opens, which is when it matters.
    private var sortMenu: some View {
        Menu {
            Picker("Sort by", selection: sortBinding) {
                ForEach(store.availableSorts) { option in
                    Label(option.title, systemImage: option.symbolName).tag(option)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
        }
        .accessibilityLabel("Sort by")
        .accessibilityValue(store.sort.title)
    }

    private var sortBinding: Binding<LibrarySort> {
        Binding(get: { store.sort }, set: { store.select($0) })
    }

    // MARK: - States

    /// What is shown when the current tab's server is not reachable.
    ///
    /// Used to be one state regardless of why: no server ever configured, and a
    /// configured server timing out on a bad connection, read as the identical
    /// "Nothing connected — Connect a server", which is wrong copy for someone
    /// who already has one and offers no way to reach the downloads sitting on
    /// the device the whole time this screen was blank.
    @ViewBuilder
    private var notConnected: some View {
        let offline = OfflineLibrary.shelves(from: downloads.manifests)
        if !offline.isEmpty {
            offlineLibrary(offline)
        } else if servers.hasAnyServer {
            ContentUnavailableView {
                Label("Can't reach your server", systemImage: "wifi.slash")
            } description: {
                Text("Your library will come back once it answers again.")
            }
        } else {
            ContentUnavailableView {
                Label("Nothing connected", systemImage: "externaldrive.badge.wifi")
            } description: {
                Text("Connect Navidrome for music, or Audiobookshelf for audiobooks and podcasts.")
            } actions: {
                // Home's identical empty state has offered a way out since it was
                // written; this one explained the problem and left you on it.
                Button("Connect a server") {
                    showingServerSetup = true
                }
                .buttonStyle(.glassProminent)
            }
        }
    }

    /// Downloaded audio needs no server at all, so it is what stands in for the
    /// library while nothing can be reached — grouped by kind rather than
    /// filtered to whichever tab was last selected, since the tab bar itself is
    /// hidden in this state and there is no other way to switch kinds.
    private func offlineLibrary(_ shelves: [(kind: MediaKind, entries: [MediaEntry])]) -> some View {
        List {
            Section {
                Label("Playing from what's downloaded.", systemImage: "arrow.down.circle")
                    .font(QuietTypography.caption)
                    .foregroundStyle(QuietColours.textSecondary)
            }
            .listRowBackground(Color.clear)

            ForEach(shelves, id: \.kind) { section in
                Section(Self.sectionTitle(for: section.kind)) {
                    ForEach(section.entries) { entry in
                        Button {
                            playOffline(entry, within: section.entries)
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
                        .buttonStyle(.quietPressRow)
                    }
                }
                .listRowBackground(QuietColours.surface)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    /// Plays a downloaded entry with no server involved — `resolveOffline` on
    /// the controller would reach the same file, but going straight there means
    /// a stale server timeout is never even tried first.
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

    @ViewBuilder
    private var filterContent: some View {
        // Spelled out rather than combined: a `where` clause binds only to the
        // pattern it follows, so `case .idle, .loading where …` would have left
        // `.idle` unguarded. It happened to behave correctly here, but it read as
        // if the guard covered both.
        switch store.state {
        case .idle:
            loadingIndicator

        case .loading:
            // A refresh over existing results keeps them on screen.
            if store.entries.isEmpty {
                loadingIndicator
            } else {
                loadedContent
            }

        case let .failed(error):
            // Likewise: a failed refresh must not throw away a library the user
            // is already looking at.
            if store.entries.isEmpty {
                ContentUnavailableView {
                    Label("Couldn't load your library", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(ServerErrorText.message(for: error))
                } actions: {
                    Button("Try again") {
                        Task { await store.load(force: true) }
                    }
                    .buttonStyle(.glassProminent)
                }
            } else {
                loadedContent
            }

        case .loaded:
            loadedContent
        }
    }

    /// Plays an entry from the current filter.
    ///
    /// Books and episodes queue alongside the rest of what is on screen so one
    /// can roll into the next; that is also what makes next/previous meaningful
    /// on the lock screen.
    private func play(_ entry: MediaEntry) {
        player.resolveItem = { [store] entry in
            try await store.playbackItem(for: entry)
        }

        let playable = store.visibleEntries.filter(\.isPlayable)
        guard let index = playable.firstIndex(of: entry) else {
            Task { await player.play(entry: entry) }
            return
        }
        Task { await player.play(entries: playable, startingAt: index) }
    }

    /// What this section is drawn as, honouring a choice the listener has made
    /// for it and otherwise `LibraryFilter.defaultLayout`.
    ///
    /// Read through `layoutRevision` so a change redraws: the preference lives
    /// in `UserDefaults`, which SwiftUI does not observe, and without the
    /// dependency the toolbar button set it and nothing moved.
    private var layout: LibraryLayout {
        _ = layoutRevision
        return LibraryLayoutPreference().layout(for: store.filter)
    }

    /// The switch between covers and rows.
    ///
    /// Deliberately present rather than buried in Settings — it is a view
    /// option, changed for the section you are looking at while you look at
    /// it, and a trip to Settings to change how one shelf draws is a trip
    /// nobody makes. Hidden where the choice would do nothing (`episodes`,
    /// see `offersLayoutChoice`) rather than shown and inert.
    @ViewBuilder
    private var layoutToggle: some View {
        if store.filter.offersLayoutChoice {
            Button {
                let next = layout.other
                LibraryLayoutPreference().setLayout(next, for: store.filter)
                layoutRevision &+= 1
                QuietHaptics.toggle.play()
            } label: {
                Label("View as \(layout.other.title)", systemImage: layout.other.symbolName)
            }
            .accessibilityLabel("View as \(layout.other.title)")
        }
    }

    /// Shaped like whichever layout the current filter will produce, so the
    /// real results land without the page rearranging itself.
    private var loadingIndicator: some View {
        ScrollView {
            switch layout {
            case .grid: QuietSkeletonGrid()
            case .list: QuietSkeletonList()
            }
        }
        .scrollDisabled(true)
        .quietSkeleton("Loading \(store.tab.title)")
    }

    @ViewBuilder
    private var loadedContent: some View {
        Group {
            if store.visibleEntries.isEmpty {
                ContentUnavailableView {
                    Label("Nothing here", systemImage: store.filter.emptySymbolName)
                } description: {
                    Text(store.filter.emptyMessage)
                }
            } else {
                switch layout {
                case .grid: entryGrid
                case .list: entryList
                }
            }
        }
    }

    // MARK: - Layouts

    /// Wraps a cell in whichever gesture its role deserves.
    ///
    /// An episode or a track is played; everything else opens.
    ///
    /// **A book opens too, despite being playable.** It is the one thing here
    /// that is both: it has audio of its own, so `isPlayable` is true and the
    /// queue is right to treat it as an item — but it is also twenty hours long
    /// with fifty chapters, a blurb and a narrator, and tapping it in a library
    /// dropped you straight into hour one with no way to look first. An album of
    /// the same length opens; so does a podcast. The book was the odd one out,
    /// and it was the case where looking first matters most.
    ///
    /// - Parameter inList: a `NavigationLink` in a `List` keeps its own styling,
    ///   chevron included, which is the row's only sign that it opens rather
    ///   than plays. In a grid the same style tints the whole tile blue.
    ///
    /// **A podcast episode is the same case as a book.** It is playable on
    /// its own, but this list is always "Latest" or "Unplayed" — a shelf of
    /// things not yet started — never an in-progress view, so tapping one
    /// opens its show rather than starting it, the same reasoning Home's own
    /// "New episodes" shelf follows. The `NavigationLink` pushes
    /// `podcastShowEntry` rather than the episode itself, since an episode
    /// has no page of its own for `CollectionDetailView` to open.
    @ViewBuilder
    private func cell<Content: View>(
        for entry: MediaEntry,
        inList: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let navigationTarget = entry.podcastShowEntry ?? entry
        Group {
            if entry.isPlayable, entry.role != .book, entry.role != .episode {
                Button { play(entry) } label: { content() }
                    .buttonStyle(inList ? .quietPressRow : .quietPress)
            } else if inList {
                NavigationLink(value: navigationTarget) { content() }
            } else {
                NavigationLink(value: navigationTarget) { content() }
                    .buttonStyle(.quietPress)
            }
        }
        .contextMenu { menu(for: entry) }
        // The same actions as custom accessibility actions. The list layout
        // exposes two of them as swipes; the grid — which is the default for
        // albums, books, shows, artists, playlists, authors and series — had
        // only the long press, which Switch Control and Voice Control do not
        // reach the same way.
        .accessibilityActions { menu(for: entry) }
    }

    /// The shared long-press menu. Download used to be the only entry in it.
    private func menu(for entry: MediaEntry) -> some View {
        QuietEntryMenu(
            entry: entry,
            isDownloaded: downloads.isDownloaded(entry.id),
            isFavourite: entry.isFavourite,
            supportsFavourites: supportsFavourites(for: entry),
            supportsPlaylistEditing: servers.supportsPlaylistEditing(for: entry.id.kind),
            isFinished: progress.progress(for: entry.id)?.isFinished ?? false,
            playNext: { queue(entry, next: true) },
            addToQueue: { queue(entry, next: false) },
            toggleFavourite: { toggleFavourite(entry) },
            addToPlaylist: { addingToPlaylist = entry },
            toggleDownload: { Task { await toggleDownload(entry) } },
            toggleFinished: {
                Task { await QuietPlayedToggle.toggle(entry, progress: progress, router: router) }
            }
        )
    }

    /// Whether the server behind *this entry* can store favourites at all.
    /// Audiobookshelf cannot, so the action is not offered there rather than
    /// being offered and failing.
    ///
    /// Asked of the entry rather than the selected tab, because search returns
    /// results from every connected server at once: a music result can be on
    /// screen while the Audiobooks tab is selected, and answering from the tab
    /// hid the star on the one row that could actually take one.
    private func supportsFavourites(for entry: MediaEntry) -> Bool {
        servers.supportsFavourites(for: entry.id.kind)
    }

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
        }
    }

    /// Download or remove, through `DownloadManager.toggle`, which decides and
    /// reports; `QuietDownloadFeedback` says what happened. This was one of
    /// five hand-copied bodies, and it returned in silence when the server did
    /// not answer.
    /// The haptic follows the server's answer rather than the tap, and a
    /// refusal is said: the star used to stay as it was with nothing to say
    /// the tap had failed.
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

    private var entryGrid: some View {
        ScrollView {
            QuietCoverGrid {
                ForEach(store.visibleEntries) { entry in
                    cell(for: entry) {
                        MediaTile(
                            entry: entry,
                            store: store,
                            progress: progress.progress(for: entry.id),
                            isDownloaded: downloads.isDownloaded(entry.id),
                            isCircular: store.filter.drawsArtworkAsCircle
                        )
                    }
                    .task {
                        if entry.id == store.visibleEntries.last?.id {
                            await store.loadMore()
                        }
                    }
                }
            }
            .padding(20)

            pagingFooter
        }
        .scrollPosition(id: $scrolledID)
        .modifier(RestoresScroll(store: store, scrolledID: $scrolledID, restoredFilter: $restoredFilter))
    }

    private var entryList: some View {
        List {
            ForEach(store.visibleEntries) { entry in
                cell(for: entry, inList: true) {
                    MediaRow(
                        entry: entry,
                        resolveArtwork: { await store.artworkURL(for: $0) },
                        progress: progress.progress(for: entry.id),
                        isDownloaded: downloads.isDownloaded(entry.id),
                        isCircular: store.filter.drawsArtworkAsCircle
                    )
                }
                .listRowBackground(QuietColours.surface)
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    swipeActions(for: entry)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    trailingSwipeActions(for: entry)
                }
                .task {
                    if entry.id == store.visibleEntries.last?.id {
                        await store.loadMore()
                    }
                }
            }

            if store.isLoadingMore {
                pagingFooter
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollPosition(id: $scrolledID)
        .modifier(RestoresScroll(store: store, scrolledID: $scrolledID, restoredFilter: $restoredFilter))
    }

    /// Says that more of the library is on its way.
    ///
    /// Without it, reaching the bottom of a loaded page looks exactly like
    /// reaching the end of the library — the list stops, nothing moves for as
    /// long as the request takes, and then more items appear as though the
    /// screen had glitched.
    @ViewBuilder
    private var pagingFooter: some View {
        if store.isLoadingMore {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading more…")
                    .font(QuietTypography.caption)
                    .foregroundStyle(QuietColours.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Loading more")
        }
    }

    /// A swipe for the two things worth doing without a long press.
    ///
    /// Favourite first, because it is the one the star in the row has been
    /// advertising while being impossible to set.
    @ViewBuilder
    private func swipeActions(for entry: MediaEntry) -> some View {
        if supportsFavourites(for: entry) {
            Button {
                toggleFavourite(entry)
            } label: {
                Label(
                    entry.isFavourite ? "Unfavourite" : "Favourite",
                    systemImage: entry.isFavourite ? "star.slash.fill" : "star.fill"
                )
            }
            .tint(QuietColours.warning)
        }

        if entry.isPlayable {
            Button {
                QuietHaptics.toggle.play()
                queue(entry, next: true)
            } label: {
                Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            .tint(QuietColours.accent)
        }
    }

    /// Download and mark-played, on the trailing edge — the two things a
    /// podcast listener reaches for constantly and, until now, could only get
    /// to with a long press. The leading edge already carries favourite and
    /// play next; this is not a duplicate of the context menu so much as the
    /// same two actions promoted to where a listener working through a show's
    /// episode list actually expects them, one-handed.
    @ViewBuilder
    private func trailingSwipeActions(for entry: MediaEntry) -> some View {
        if entry.isPlayable {
            Button {
                // No haptic here: `toggleDownload` reports the outcome.
                Task { await toggleDownload(entry) }
            } label: {
                Label(
                    // Matches `QuietEntryMenu`'s wording exactly, not a
                    // rephrasing of it — the same action reachable two ways
                    // should read as the same action, not as two different
                    // ones that happen to do the same thing.
                    downloads.isDownloaded(entry.id) ? "Remove download" : "Download",
                    systemImage: downloads.isDownloaded(entry.id) ? "arrow.down.circle.fill" : "arrow.down.circle"
                )
            }
            .tint(QuietColours.accent)
        }

        // Same gate `QuietEntryMenu` uses: music has no server-side position
        // to mark finished, so the swipe would offer an action with no
        // effect for the one kind that cannot resume anyway.
        if entry.isPlayable, entry.id.kind.resumesPosition {
            let isFinished = progress.progress(for: entry.id)?.isFinished ?? false
            Button {
                QuietHaptics.toggle.play()
                Task { await QuietPlayedToggle.toggle(entry, progress: progress, router: router) }
            } label: {
                Label(
                    isFinished ? "Mark as unplayed" : "Mark as played",
                    systemImage: isFinished ? "arrow.uturn.backward.circle" : "checkmark.circle"
                )
            }
            .tint(QuietColours.success)
        }
    }

}

/// Puts a browse back where it was left, and keeps a note of where it goes next.
///
/// A modifier rather than two copies of the same `onChange` pair, because the
/// grid and the list both need it and the pair has to stay in step: restoring
/// writes `scrolledID`, which is the same binding the tracking half reads, so
/// the two halves have to agree about when a write is the user's and when it is
/// ours. `restoredFilter` is that agreement — one restore per arrival at a
/// filter, and everything after it is the listener scrolling.
private struct RestoresScroll: ViewModifier {
    let store: MusicLibraryStore
    @Binding var scrolledID: MediaID?
    @Binding var restoredFilter: LibraryFilter?

    func body(content: Content) -> some View {
        content
            // Entries arriving is the moment the anchor can be found — before
            // that there is nothing to scroll to.
            .onChange(of: store.visibleEntries.count, initial: true) { _, _ in
                guard restoredFilter != store.filter, !store.visibleEntries.isEmpty else { return }
                restoredFilter = store.filter
                if let anchor = store.restoredScroll() {
                    scrolledID = anchor
                }
            }
            // A different filter is a different list, so the next one gets its
            // own restore.
            .onChange(of: store.filter) { _, _ in
                restoredFilter = nil
                scrolledID = nil
            }
            .onChange(of: scrolledID) { _, id in
                // Ignored while the anchor is still being applied: the restore
                // above writes this binding, and recording that write would only
                // be storing what was just read.
                guard restoredFilter == store.filter else { return }
                store.rememberScroll(id)
            }
    }
}

// MARK: - Cells

/// Cover art for an entry.
///
/// The URL cannot be built in the view: Subsonic addresses art by an opaque
/// `coverArt` token in a different identifier space from entity IDs, and the
/// request must carry auth in its query string. So the store resolves it and
/// this renders whatever comes back, falling back to the tinted placeholder when
/// an item genuinely has no art.
/// Internal rather than private, and taking a closure rather than a store.
///
/// Search is its own destination now, backed by its own store, and it needs the
/// same row this draws. Depending on `MusicLibraryStore` by type would have
/// meant either a second copy of the row or the Search tab holding a browse
/// store it never browses with — and a second `MusicLibraryStore` is a second
/// writer to the keys that remember which filter the Library was left on.
struct MediaArtwork: View {
    let entry: MediaEntry
    /// Resolves cover art. Not built in the view: Subsonic addresses art by an
    /// opaque `coverArt` token in a different identifier space from entity IDs,
    /// and the request must carry auth in its query string.
    let resolveArtwork: (MediaEntry) async -> URL?
    var edge: CGFloat?
    var cornerRadius: CGFloat?
    var progress: LocalProgress?
    var isDownloaded = false
    /// Artists and authors are drawn as circles — see
    /// `LibraryFilter.drawsArtworkAsCircle`.
    var isCircular = false

    @State private var url: URL?

    var body: some View {
        QuietArtwork(
            url: url,
            title: entry.title,
            kind: entry.id.kind,
            edge: edge,
            cornerRadius: cornerRadius,
            isCircular: isCircular,
            progress: progressFraction,
            isDownloaded: isDownloaded
        )
        .task(id: entry.id) {
            url = await resolveArtwork(entry)
        }
    }

    private var progressFraction: Double? {
        guard let progress, let duration = progress.duration, duration > 0 else { return nil }
        guard !progress.isFinished else { return nil }
        return progress.position / duration
    }
}

private struct MediaTile: View {
    let entry: MediaEntry
    let store: MusicLibraryStore
    let progress: LocalProgress?
    let isDownloaded: Bool
    var isCircular = false

    var body: some View {
        // Centred under a circle, leading under a square. A circle has no
        // straight left edge for a label to line up against, so left-aligned
        // text beneath one reads as a mistake — which is why every app that
        // draws artists as circles centres their names.
        VStack(alignment: isCircular ? .center : .leading, spacing: QuietMetrics.Spacing.tight) {
            MediaArtwork(
                entry: entry,
                resolveArtwork: { await store.artworkURL(for: $0) },
                cornerRadius: QuietMetrics.Radius.medium,
                progress: progress,
                isDownloaded: isDownloaded,
                isCircular: isCircular
            )

            Text(entry.title)
                .font(QuietTypography.compactItemTitle)
                .foregroundStyle(QuietColours.textPrimary)
                .lineLimit(1)
                .multilineTextAlignment(isCircular ? .center : .leading)

            if let subtitle = entry.subtitle {
                Text(subtitle)
                    .font(QuietTypography.compactItemSubtitle)
                    .foregroundStyle(QuietColours.textSecondary)
                    .lineLimit(1)
                    .multilineTextAlignment(isCircular ? .center : .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: isCircular ? .center : .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        var parts = [entry.title]
        if let subtitle = entry.subtitle { parts.append(subtitle) }
        if let progress, let duration = progress.duration, duration > 0, !progress.isFinished {
            parts.append(String(localized: "\(Int(saturating: progress.position / duration * 100)) percent listened"))
        } else if progress?.isFinished == true {
            parts.append(String(localized: "Finished"))
        }
        if isDownloaded { parts.append(String(localized: "Downloaded")) }
        return parts.joined(separator: ", ")
    }
}

struct MediaRow: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let entry: MediaEntry
    let resolveArtwork: (MediaEntry) async -> URL?
    let progress: LocalProgress?
    let isDownloaded: Bool
    private var accent: QuietAccent { QuietAccent(entry.id.kind) }
    var showsOrdinal = false
    /// Kept in step with the grid: switching an artist shelf to List must not
    /// turn its circles back into squares.
    var isCircular = false
    /// Replaces the line under the title. Search uses it to say what each
    /// result is ("Album · Cinco Paul"), which a mixed list needs and a
    /// Library list, one kind of thing at a time, does not.
    var detail: String?
    /// Off in search, where the badge took the width a title needed and
    /// wrapped every song name onto two truncated lines (developer's
    /// screenshot, 2026-09-27). The player and track lists still show it.
    var showsQuality = true

    var body: some View {
        HStack(spacing: 12) {
            if showsOrdinal, let ordinal = entry.ordinal {
                Text("\(ordinal)")
                    .font(QuietTypography.timecode)
                    .foregroundStyle(QuietColours.textSecondary)
                    .frame(minWidth: 22, alignment: .trailing)
            } else {
                MediaArtwork(
                    entry: entry,
                    resolveArtwork: resolveArtwork,
                    edge: QuietMetrics.Artwork.thumbnail(for: typeSize),
                    cornerRadius: QuietMetrics.Radius.small,
                    isCircular: isCircular
                )
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(QuietTypography.itemTitle)
                    .foregroundStyle(QuietColours.textPrimary)
                    .lineLimit(2)
                if let line = detail ?? metadata {
                    Text(line)
                        .font(QuietTypography.itemSubtitle)
                        .foregroundStyle(QuietColours.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            // Only ever non-nil on a track — an album row has as many
            // qualities as it has songs, and answering for it would mean a
            // fetch per row. See `MediaEntry.quality`.
            if showsQuality {
                QuietQualityBadge(quality: entry.quality, accent: accent)
            }

            if isDownloaded {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.caption)
                    .foregroundStyle(accent.colour)
                    .accessibilityLabel("Downloaded")
            }

            if progress?.isFinished == true {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(QuietColours.success)
                    .accessibilityLabel("Finished")
            }

            if entry.isFavourite {
                Image(systemName: "star.fill")
                    .font(.caption)
                    .foregroundStyle(QuietColours.warning)
                    .accessibilityLabel("Favourite")
            }

            if let duration = entry.duration, entry.role == .track || entry.role == .episode {
                Text(Timecode.short(duration))
                    .font(QuietTypography.timecode)
                    .foregroundStyle(QuietColours.textSecondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    /// The line under the title.
    ///
    /// An episode's subtitle is the show it came from, which on a merged list of
    /// everything new is the first thing you need; when they came out is the
    /// second, and neither is worth a line of its own.
    private var metadata: String? {
        var parts: [String] = []
        if let subtitle = entry.subtitle { parts.append(subtitle) }
        if entry.role == .episode, let published = entry.publishedAt {
            parts.append(published.relativeDescription)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

}

extension MediaEntry.Role {
    /// The symbol standing in for a missing cover.
    ///
    /// `nil` means the entry's kind accent already has the right one — an album
    /// under Music, a book under Audiobooks — and only the roles that would be
    /// wrong under their kind's symbol override it.
    var symbolName: String? {
        switch self {
        case .artist, .author: "person.fill"
        case .series: "books.vertical"
        case .playlist: "list.bullet"
        case .episode: "waveform"
        case .album, .track, .book, .podcast: nil
        }
    }
}
