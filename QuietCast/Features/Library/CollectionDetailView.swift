import SwiftUI
import QuietCastCore

/// One album, playlist, artist or podcast.
///
/// Replaces the two separate detail screens Home and Library had grown, which
/// is what made tapping an album from Home open a podcast episode list. One
/// screen means one place for the header, the actions and the download state.
struct CollectionDetailView: View {
    @Environment(ServerStore.self) private var servers
    @Environment(PlaybackController.self) private var player
    @Environment(ProgressCoordinator.self) private var progress
    @Environment(DownloadManager.self) private var downloads
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss

    let parent: MediaEntry

    @State private var children: [MediaEntry] = []
    /// One `.sheet(item:)` over every sheet this page shows: several
    /// `.sheet(isPresented:)` on one view silently keep only one.
    private enum Sheet: Identifiable {
        case addToPlaylist(MediaEntry)
        case addSongs
        var id: String {
            switch self {
            case let .addToPlaylist(entry): "add-\(entry.id.description)"
            case .addSongs: "add-songs"
            }
        }
    }
    @State private var sheet: Sheet?
    /// An artist's best-known songs (`CollectionHeader.topSongsTitle`); empty
    /// for any other page, and when the server has none.
    @State private var topSongs: [MediaEntry] = []
    /// Artists like this one that the library holds; empty hides the row.
    @State private var similarArtists: [MediaEntry] = []
    /// Rename and Delete, from the More menu, on a playlist of the
    /// listener's own (`PlaylistAdding.canEdit`).
    @State private var isRenaming = false
    @State private var newName = ""
    @State private var isConfirmingDelete = false
    @State private var isConfirmingRemovePodcast = false
    /// The name after a rename, which `parent` cannot carry.
    @State private var renamedTitle: String?
    /// Whether Add songs was open, so the page reloads when it closes.
    @State private var addedSongs = false
    @State private var artworkURL: URL?
    @State private var error: ServerError?
    @State private var isLoading = true
    /// Whether the server says there is another page.
    @State private var hasMore = false
    /// How far into the server's own list the pages have reached, which is not
    /// `children.count` when the server's adapter dropped rows (e-books in an
    /// Audiobookshelf listing): paging on the shorter count asked for the same
    /// page again and again, and the rest of an author or series was out of
    /// reach (pre-submission hardening HS6, the rule `BrowsePage.consumedCount`
    /// states).
    @State private var consumed = 0
    /// Stops a fast scroll firing overlapping requests for the same window.
    @State private var isLoadingMore = false
    /// The last page did not arrive; the footer offers it again.
    @State private var hasPagingFailed = false
    /// What the server says the collection holds, which is not the same as what
    /// has been loaded — and is what the meta line should quote.
    @State private var totalCount: Int?
    /// A book's chapters, which is what this screen lists instead of children.
    ///
    /// Read from the item rather than from a play session: opening a book's page
    /// is looking, not listening, and a session is a record the server keeps.
    @State private var chapters: [Chapter] = []
    /// Whether the book's own load has finished, so an empty `chapters` can be
    /// told from one that has not arrived.
    @State private var isBookLoaded = false
    /// Whether the header has scrolled far enough for the bar to take the title.
    @State private var showsBarTitle = false

    /// One page.
    ///
    /// This screen used to ask for `limit: 500` once and never page, so an
    /// author with more books than that, or an artist with more albums, simply
    /// ended — no footer, no message, nothing to say the list was cut. Small
    /// enough that the first screenful arrives quickly, large enough that an
    /// ordinary album or podcast never needs a second request.
    private static let pageSize = 200

    private var accent: QuietAccent { QuietAccent(parent.id.kind) }

    var body: some View {
        // A `List`, not a `ScrollView` over a `LazyVStack` as this was
        // before — `.swipeActions` only integrates with a `List`'s own
        // row-swipe mechanism (Apple's documentation says so plainly), and
        // the episode/track rows below need it for the same download and
        // mark-played actions the Library's own list already has. The
        // header goes in as an ordinary, chrome-stripped row rather than
        // sitting outside the list, so it scrolls with everything else and
        // the title handover below keeps working from the same geometry.
        page
        .scrollContentBackground(.hidden)
        // The bar title appears only once the header has gone.
        //
        // It was unconditional, so the album name was on screen **twice at
        // rest** — once in the navigation bar and once as the header title
        // thirty-five points below it. Apple Music leaves the bar empty until
        // the artwork scrolls away and then swaps the name in, which is the
        // point of an inline title: it is there to replace a heading that is no
        // longer visible, not to duplicate one that is.
        //
        // `onScrollGeometryChange` reads the same way from a `List` as it did
        // from a `ScrollView` — both publish the same scroll geometry — so
        // this needed no change when the container did.
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y > Self.titleHandoverOffset
        } action: { _, isPastHeader in
            withAnimation(.easeInOut(duration: 0.2)) { showsBarTitle = isPastHeader }
        }
        .background(background)
        .navigationTitle(showsBarTitle ? title : "")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $sheet, onDismiss: { if addedSongs { addedSongs = false; Task { await load() } } }) { sheet in
            switch sheet {
            case let .addToPlaylist(track):
                AddToPlaylistSheet(track: track)
            case .addSongs:
                // What was added shows once the sheet goes: the page fetches
                // itself again on dismiss.
                AddSongsSheet(playlist: parent)
                    .onAppear { addedSongs = true }
            }
        }
        .alert(Text(PlaylistAdding.renameTitle), isPresented: $isRenaming) {
            TextField(PlaylistAdding.namePlaceholder, text: $newName)
            Button(PlaylistAdding.renameButton) { renamePlaylist() }
                .disabled(PlaylistAdding.trimmedName(newName).isEmpty)
            Button(PlaylistAdding.cancelButton, role: .cancel) {}
        }
        .confirmationDialog(Text(PlaylistAdding.deleteQuestion(for: parent)), isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button(PlaylistAdding.deleteButton, role: .destructive) { deletePlaylist() }
            Button(PlaylistAdding.cancelButton, role: .cancel) {}
        } message: {
            Text(PlaylistAdding.deleteExplanation)
        }
        .confirmationDialog(
            Text(verbatim: PodcastSubscribing.removeQuestion(for: title)),
            isPresented: $isConfirmingRemovePodcast,
            titleVisibility: .visible
        ) {
            Button(role: .destructive) {
                removePodcast()
            } label: {
                Text(verbatim: PodcastSubscribing.removeTitle)
            }
            Button(PlaylistAdding.cancelButton, role: .cancel) {}
        } message: {
            Text(verbatim: PodcastSubscribing.removeWarning)
        }
        .task { await load() }
        // Also drops the cached lists behind this page, so going back shows
        // what the server now holds. See `ServerStore.refreshContent`.
        .refreshable {
            await servers.refreshContent()
            await load()
        }
    }

    /// Roughly the height of the artwork and the title beneath it.
    private static let titleHandoverOffset: CGFloat = 150

    /// The scroll container.
    ///
    /// **A grid of things to open is never inside a `List`** (reported
    /// 2026-10-10: "when trying to go back, you actually scroll through the
    /// series of books"). The grid was one row of the `List`, and a `List`
    /// row fires every `NavigationLink` in it: one tap on a book in a series
    /// pushed all three, so Back stepped through the other books before it
    /// reached the series, and the same on an author's books and an artist's
    /// albums. A custom button style does not stop it, the same way it does
    /// not remove the row's chevron. So a page whose children open is a
    /// `ScrollView`; tracks, episodes and chapters stay in the `List` their
    /// swipe actions need. `isLoading` only ever goes from true to false, so
    /// the swap happens once, as the children arrive.
    @ViewBuilder
    private var page: some View {
        if showsGrid {
            ScrollView {
                VStack(spacing: 0) {
                    header
                    collectionGrid
                }
            }
        } else {
            List {
                header
                    .plainListRow()

                content
            }
            .listStyle(.plain)
        }
    }

    /// Whether `content` would be the grid: the branch order there, kept.
    private var showsGrid: Bool {
        !isLoading && !isBookLoaded && error == nil && opensChildren
    }

    /// A wash of the artwork's accent behind the header, fading into the page.
    /// Taken from the cover, falling back to the kind's accent.
    ///
    /// The same treatment the player uses, from the same modifier — an album
    /// page and that album's now-playing screen disagreeing about the record's
    /// colour is worse than neither having one.
    private var background: some View {
        Color.clear.quietArtworkBackground(url: artworkURL, fallback: accent.colour)
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 14) {
            artwork
                .shadow(color: .black.opacity(0.3), radius: 20, y: 10)

            VStack(spacing: 4) {
                Text(title)
                    .font(QuietTypography.subtitle)
                    .foregroundStyle(QuietColours.textPrimary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)

                if let maker = makerLine {
                    Text(maker)
                        .font(QuietTypography.itemSubtitle)
                        .foregroundStyle(accent.colour)
                }

                if !factsLine.isEmpty || collectionTier != nil {
                    HStack(spacing: 6) {
                        if !factsLine.isEmpty {
                            Text(factsLine)
                                .font(QuietTypography.caption)
                                .foregroundStyle(QuietColours.textSecondary)
                        }
                        QuietQualityBadge(tier: collectionTier, accent: accent)
                    }
                }
            }

            // In the colour of what this is: a book's Play was the app's blue
            // under a violet author and beside a violet player, the one thing
            // on its page coloured by the tab and not the kind (design-system
            // §2). The same tint for music, whose colour the app's is.
            if isBookLoaded {
                bookActions
                    .tint(accent.colour)
            } else if CollectionLayout.offersPlay(children) {
                // Core decides: a page of tracks, or an artist's albums,
                // which Spotify leads with Play and Shuffle and this page
                // did not. Never a grid of books: a book is playable, so an
                // author page used to grow a Play button meaning "play
                // everything this author wrote" and a Download button
                // meaning "fetch their entire catalogue". Both are one tap
                // away on the book itself.
                actions
                    .tint(accent.colour)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity)
    }

    private var artwork: some View {
        QuietArtwork(
            url: artworkURL,
            title: parent.title,
            kind: parent.id.kind,
            edge: QuietMetrics.Artwork.header,
            isCircular: drawsArtworkAsCircle
        )
    }

    /// An artist or an author is a person, and their page should say so at the
    /// top the same way the shelf they were tapped from does — see
    /// `LibraryFilter.drawsArtworkAsCircle`. A square here under a circle there
    /// is the seam that makes a screen feel assembled rather than designed.
    private var drawsArtworkAsCircle: Bool {
        parent.role == .artist || parent.role == .author
    }

    /// Core's (`CollectionHeader`), which Android's page draws too.
    private var collectionHeader: CollectionHeader {
        CollectionHeader(parent: parent, children: children, hasMore: hasMore, totalCount: totalCount)
    }

    private var title: String { renamedTitle ?? parent.title }

    /// Whether this is a playlist the listener can rename, delete and
    /// shorten: Core's rule, per playlist (`PlaylistAdding.canEdit`).
    private var editsPlaylist: Bool { PlaylistAdding.canEdit(parent, servers: servers) }

    private var collectionActions: [CollectionAction] {
        collectionHeader.actions(
            downloadedCount: downloadedCount,
            editsPlaylist: editsPlaylist,
            removesPodcast: AppServices.shared.canRemovePodcasts
        )
    }

    private var makerLine: String? { collectionHeader.makerLine }

    private var factsLine: String {
        guard !isBookLoaded else {
            return CollectionHeader.bookFacts(
                parent,
                chapterCount: chapters.count,
                progress: progress.progress(for: parent.id),
                isDownloaded: downloads.isDownloaded(parent.id)
            )
        }
        return collectionHeader.factsLine(downloadedCount: downloadedCount)
    }

    /// The worst tier among the tracks, withheld while paging: Core's
    /// (`CollectionHeader.qualityTier`), as Android's album page has it.
    private var collectionTier: AudioQuality.Tier? { collectionHeader.qualityTier }

    /// Play and download for a book, which is one item rather than a list of them.
    ///
    /// Reads the manifest's own `State`, not just `isDownloaded`, so a book
    /// downloading gets the same spinner an album track or podcast episode
    /// gets from `TrackRow` — this button used to only ever branch on the
    /// derived Bool, so it sat frozen on the plain down-arrow for the whole
    /// download and only flipped, instantly, once the state reached
    /// `.completed`.
    private var bookActions: some View {
        let state = downloads.manifest(for: parent.id)?.state
        let isDownloaded = state == .completed
        let saved = progress.progress(for: parent.id)
        let resumes = ListeningState(progress: saved, duration: parent.duration).hasStarted

        return HStack(spacing: 10) {
            Button {
                // No start position: the controller resolves it, so this picks
                // the book back up where it was left rather than restarting it.
                play(from: nil)
            } label: {
                // "Resume" vs "Play" is real information — whether the book
                // picks up mid-chapter or starts cold — so this one keeps its
                // text rather than going icon-only like the album's Play did.
                // `.labelStyle(.titleAndIcon)` is the actual fix for the
                // missing-icon bug that button shared with this one:
                // `.glassProminent` was rendering `Label` as title-only, icon
                // dropped, with nothing in this file asking for that.
                // Forcing the style is what the icon-only rewrite sidestepped
                // there and what a label with real text to keep needs
                // instead.
                Label(resumes ? "Resume" : "Play", systemImage: "play.fill")
                    .labelStyle(.titleAndIcon)
                    .font(QuietTypography.itemTitle)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(.glassProminent)

            Button {
                downloadBook(remove: isDownloaded)
            } label: {
                Group {
                    switch state {
                    case .queued, .downloading:
                        ProgressView()
                            .controlSize(.small)
                    case .completed:
                        // The downloaded symbol, not the tick: a filled tick
                        // is this app's "played" mark (see the track rows).
                        Image(systemName: "arrow.down.circle.fill")
                    case .partial, .failed:
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(QuietColours.warning)
                    case nil:
                        Image(systemName: "arrow.down.circle")
                    }
                }
                .headerCircle(accent)
            }
            .buttonStyle(.quietPress)
            .headerCircleGlass()
            .accessibilityLabel(downloadAccessibilityLabel(for: state))
        }
    }

    /// Starts the book, optionally at a chapter.
    ///
    /// The play session is opened here rather than when the screen loaded,
    /// because this is the moment it describes: a session created on arrival
    /// would put a zero-second entry in the listener's history every time they
    /// looked at a book without playing it.
    private func play(from start: TimeInterval?) {
        QuietHaptics.toggle.play()
        // Through the queue path, disk first (`AppServices.playBook`, the
        // §3.51 rule), shared with Android's book page.
        Task { await AppServices.shared.playBook(parent, from: start) }
    }

    /// Downloading needs the file URLs, which is the other thing only a play
    /// session produces — so it too is resolved on the tap rather than up front.
    ///
    /// **Removing never needed a server** — it is a purely local operation —
    /// but used to be gated behind one anyway because the `guard` at the top
    /// covered both branches. The symptom was the "Remove download" button on
    /// a book's page doing nothing at all the moment the server it was
    /// downloaded from stopped answering, which is exactly when someone is
    /// most likely to be clearing space to make room for something else.
    private func downloadAccessibilityLabel(for state: DownloadManifest.State?) -> String {
        switch state {
        case .queued, .downloading: String(localized: "Downloading")
        case .completed: String(localized: "Remove download")
        case .partial, .failed: String(localized: "Download incomplete, tap to retry")
        case nil: String(localized: "Download")
        }
    }

    private func downloadBook(remove: Bool) {
        Task {
            if remove {
                await downloads.remove(parent.id)
                QuietDownloadFeedback.present(.removed, on: router)
                return
            }
            // Through `toggle` for the outcome: this returned in silence when
            // the server did not answer, and the button simply did nothing.
            let outcome = await AppServices.shared.toggleDownload(parent)
            QuietDownloadFeedback.present(outcome, on: router)
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button {
                playAll(shuffled: false)
            } label: {
                // The word as well as the glyph, and the rest of the row
                // (1.4). It was a glyph alone, a little wider than the three
                // beside it and at a large text size the narrowest of the
                // four: the page's one main action was the hardest to pick
                // out. `.labelStyle(.titleAndIcon)` is what keeps the glyph
                // under `.glassProminent`, as on a book's page.
                Label("Play", systemImage: "play.fill")
                    .labelStyle(.titleAndIcon)
                    .font(QuietTypography.itemTitle)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(.glassProminent)

            // Music of two tracks or more: `CollectionLayout.offersShuffle`.
            //
            // Icon-only, a circle of the same fixed size as Download and the
            // overflow menu (`headerCircle`) — not a second flexible-width
            // label sharing the row with Play. Two equal-width flexible buttons sounds
            // symmetric but is not: splitting the row's remaining space
            // evenly gave "Shuffle" the tightest allowance of anything in
            // the row, and a `lineLimit`/`minimumScaleFactor` pair could only
            // decide *how* it failed under real pressure — wrapping to two
            // lines, or shrinking until "Shuffle" read as "S…" — not stop it
            // failing. A fixed-width icon button cannot be squeezed at all.
            if CollectionLayout.offersShuffle(children, hasMore: hasMore) {
                Button {
                    playAll(shuffled: true)
                } label: {
                    Image(systemName: "shuffle")
                        .headerCircle(accent)
                }
                .buttonStyle(.quietPress)
                .headerCircleGlass()
                .accessibilityLabel("Shuffle")
            }

            // Never over an artist's albums: "download everything they
            // made" is the unbounded fetch the menus refuse too.
            if !opensChildren {
            Button {
                downloadAll()
            } label: {
                ZStack {
                    if case let .downloading(fraction) = collectionDownload {
                        // Progress where the download was started, rather than
                        // only on the Downloads tab.
                        Circle()
                            .stroke(accent.colour.opacity(0.25), lineWidth: 2.5)
                            .frame(width: 22, height: 22)
                        Circle()
                            .trim(from: 0, to: fraction)
                            .stroke(accent.colour, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .frame(width: 22, height: 22)
                    } else {
                        Image(systemName: downloadSymbol)
                    }
                }
                // All of it downloaded is a state, drawn in the kind's
                // colour like the mark on each row under it. Disabled, it
                // was dimmed, which read as something having gone wrong.
                .headerCircle(accent)
            }
            .buttonStyle(.quietPress)
            .headerCircleGlass()
            .disabled(!collectionDownload.isEnabled)
            .accessibilityLabel(collectionDownload.accessibilityLabel)
            }

            // Nothing to offer on an artist's page: no empty menu.
            if !collectionActions.isEmpty {
                collectionMenu
            }
        }
    }

    /// Everything the header has room to *mean* but not to show: what is
    /// offered is Core's (`CollectionHeader.actions`), which Android's page
    /// offers too.
    private var collectionMenu: some View {
        Menu {
            ForEach(collectionActions, id: \.self) { action in
                switch action {
                case .playNext:
                    Button {
                        QuietHaptics.toggle.play()
                        queueAll(next: true)
                    } label: {
                        Label(action.title, systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                case .addToQueue:
                    Button {
                        QuietHaptics.toggle.play()
                        queueAll(next: false)
                    } label: {
                        Label(action.title, systemImage: "text.append")
                    }
                case .goToArtist:
                    if let artist = collectionHeader.artist {
                        NavigationLink(value: artist) {
                            Label(action.title, systemImage: "music.mic")
                        }
                    }
                case .removeDownloads:
                    Divider()
                    Button(role: .destructive) {
                        removeAllDownloads()
                    } label: {
                        Label(action.title, systemImage: "trash")
                    }
                case .addSongs:
                    Button {
                        sheet = .addSongs
                    } label: {
                        Label(action.title, systemImage: "text.badge.plus")
                    }
                case .renamePlaylist:
                    Button {
                        newName = title
                        isRenaming = true
                    } label: {
                        Label(action.title, systemImage: "pencil")
                    }
                case .deletePlaylist:
                    Divider()
                    Button(role: .destructive) {
                        isConfirmingDelete = true
                    } label: {
                        Label(action.title, systemImage: "trash")
                    }
                case .removePodcast:
                    Divider()
                    Button(role: .destructive) {
                        isConfirmingRemovePodcast = true
                    } label: {
                        Label(action.title, systemImage: "minus.circle")
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .headerCircle(accent)
        }
        .buttonStyle(.plain)
        .headerCircleGlass()
        .accessibilityLabel(collectionHeader.moreActionsLabel)
    }

    /// Core's (`AppServices.queueAll`), which Android's page uses too.
    private func queueAll(next: Bool) {
        let children = children
        Task { await AppServices.shared.queueAll(of: parent, children: children, next: next) }
    }

    private func removeAllDownloads() {
        let children = children
        Task { await AppServices.shared.removeDownloads(of: children) }
    }

    /// Core's (`CollectionDownloadState`), which Android's page draws too.
    private var collectionDownload: CollectionDownloadState {
        CollectionDownloadState(playable: playableChildren, manifest: downloads.manifest(for:))
    }

    private var downloadSymbol: String {
        collectionDownload == .complete ? "arrow.down.circle.fill" : "arrow.down.circle"
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if isLoading {
            QuietSkeletonList(count: 6, showsArtwork: parent.id.kind != .music)
                .quietSkeleton("Loading \(parent.title)")
                .plainListRow()
        } else if isBookLoaded {
            chapterRows
        } else if let error {
            ContentUnavailableView {
                Label("Couldn't open this", systemImage: "exclamationmark.triangle")
            } description: {
                Text(ServerErrorText.message(for: error))
            } actions: {
                // An error that only explains itself is a dead end, and a server
                // that dropped one request usually answers the next. Reconnect
                // first when the whole connection has gone, so Try again is not
                // asking a server nothing is signed in to.
                Button("Try again") {
                    Task {
                        if let failed = servers.failedConnections
                            .first(where: { $0.descriptor.kind.providedKinds.contains(parent.id.kind) }) {
                            await servers.reconnect(id: failed.id)
                        }
                        await load()
                    }
                }
                .buttonStyle(.glassProminent)
            }
            .padding(.top, 40)
            .plainListRow()
        } else if children.isEmpty {
            VStack(spacing: 16) {
                ContentUnavailableView {
                    Label("Empty", systemImage: accent.symbolName)
                } description: {
                    if PlaylistAdding.offersHint(for: parent) {
                        Text(verbatim: PlaylistAdding.emptyPlaylistHint)
                    } else {
                        Text("\(parent.title) has nothing in it.")
                    }
                }
                // The way in, right where the emptiness is (Spotify's "Add
                // to this playlist"). Beside the unavailable view, not in
                // its `actions`, which tint a button's words in the accent
                // over the accent: a blank capsule (seen 2026-10-25).
                if editsPlaylist {
                    Button {
                        sheet = .addSongs
                    } label: {
                        Label(PlaylistSongSearch.title, systemImage: "text.badge.plus")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 22)
                            .frame(height: 46)
                            .background(accent.colour, in: Capsule())
                    }
                    .buttonStyle(.quietPress)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
            .plainListRow()
        } else if opensChildren {
            // Drawn by `page` in a `ScrollView`, never as a row here.
            EmptyView()
        } else {
            trackRows
        }
    }

    /// Whether these children are things to open rather than play: Core's
    /// `CollectionLayout` decides, and says why a book is one of them.
    private var opensChildren: Bool {
        CollectionLayout(children: children) == .covers
    }

    /// The whole grid, in `page`'s `ScrollView`: nothing in it needs a swipe,
    /// since an artist's albums and an author's books are opened, not managed
    /// a track at a time. Not a `List` row: see `page`.
    private var collectionGrid: some View {
        VStack(spacing: 0) {
            if !topSongs.isEmpty {
                topSongsRows
            }
            QuietCoverGrid {
                // Identified by position, not `child.id` — the same reasoning
                // as `trackRows`. Lower-risk here (an artist's albums or an
                // author's books come from a library scan, not a
                // user-curated reference list like a playlist), but the same
                // collapse would follow the same shape if a server ever did
                // repeat one, so this stays consistent with the rest of the
                // screen rather than being the one `ForEach` left exposed.
                ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                    NavigationLink(value: child) {
                        CollectionTile(entry: child, server: server())
                    }
                    .buttonStyle(.quietPress)
                    .task {
                        if child.id == children.last?.id { await loadMore() }
                    }
                }
            }
            .padding(20)

            pagingFooter

            if !similarArtists.isEmpty, !hasMore {
                similarArtistsRow
            }
        }
    }

    /// Where to go next from an artist: the ones like them that are in the
    /// library, each opening its own page. Under the albums, and only once
    /// they are all on the page, so it never sits between two halves of the
    /// grid. A `ScrollView`'s row, so each link is its own (see `page`).
    private var similarArtistsRow: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(CollectionHeader.similarArtistsTitle)
                .font(QuietTypography.section)
                .padding(.horizontal, 20)
                .accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(Array(similarArtists.enumerated()), id: \.offset) { _, artist in
                        NavigationLink(value: artist) {
                            SimilarArtistTile(entry: artist, server: server())
                        }
                        .buttonStyle(.quietPress)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 24)
    }

    /// An artist's Top songs, above the albums: the first five the server
    /// ranks, played as a list of their own. Hidden when the server has
    /// none, never shown empty.
    private var topSongsRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(CollectionHeader.topSongsTitle)
                .font(QuietTypography.section)
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(topSongs.prefix(5).enumerated()), id: \.offset) { position, song in
                Button {
                    attachResolver()
                    Task { await AppServices.shared.play(song, within: topSongs) }
                } label: {
                    TrackRow(
                        entry: song,
                        ordinal: position + 1,
                        download: downloads.manifest(for: song.id)?.state,
                        progress: nil,
                        accent: accent,
                        isCurrent: player.item?.id == song.id
                    )
                }
                .buttonStyle(.quietPressRow)
                .padding(.horizontal, 20)
                .contextMenu {
                    QuietEntryMenu(
                        entry: song,
                        page: parent.id,
                        isDownloaded: downloads.isDownloaded(song.id),
                        isFavourite: song.isFavourite,
                        supportsFavourites: supportsFavourites,
                        supportsPlaylistEditing: supportsPlaylistEditing,
                        playNext: { queue(song, next: true) },
                        addToQueue: { queue(song, next: false) },
                        addToPlaylist: { sheet = .addToPlaylist(song) },
                        toggleDownload: { downloadOne(song) }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var trackRows: some View {
        // Identified by position, not `child.id`. A playlist can hold the
        // same track more than once — added twice while it was being built,
        // or a song that recurs across the show — and Subsonic does not
        // deduplicate that. Keying `ForEach` by the track's own `MediaID`
        // meant every repeat collided with the row already showing that id,
        // so SwiftUI rendered only the first occurrence: a 42-track playlist
        // with the same handful of songs added several times over showed as
        // 14 rows, with no error anywhere — the array still held all 42.
        ForEach(Array(children.enumerated()), id: \.offset) { position, child in
            Button {
                play(child)
            } label: {
                TrackRow(
                    entry: child,
                    // The position in this list, not the file's track
                    // number: see `CollectionLayout.number`.
                    ordinal: CollectionLayout.number(at: position, under: parent),
                    download: downloads.manifest(for: child.id)?.state,
                    progress: progress.progress(for: child.id),
                    accent: accent,
                    isCurrent: player.item?.id == child.id
                )
            }
            .buttonStyle(.quietPressRow)
            .transparentListRow()
            .contextMenu {
                QuietEntryMenu(
                    entry: child,
                    page: parent.id,
                    isDownloaded: downloads.isDownloaded(child.id),
                    isFavourite: child.isFavourite,
                    supportsFavourites: supportsFavourites,
                    supportsPlaylistEditing: supportsPlaylistEditing,
                    isFinished: progress.progress(for: child.id)?.isFinished ?? false,
                    playNext: { queue(child, next: true) },
                    addToQueue: { queue(child, next: false) },
                    toggleFavourite: { toggleFavourite(child) },
                    addToPlaylist: { sheet = .addToPlaylist(child) },
                    // A position in *this* list, which is why only this
                    // page can offer it (`EntryActionContext.editsPage`).
                    removeFromPlaylist: editsPlaylist ? { removeFromPlaylist(at: position) } : nil,
                    position: position,
                    count: children.count,
                    moveUp: editsPlaylist ? { move(from: position, to: position - 1) } : nil,
                    moveDown: editsPlaylist ? { move(from: position, to: position + 1) } : nil,
                    toggleDownload: { downloadOne(child) },
                    toggleFinished: {
                        Task { await QuietPlayedToggle.toggle(child, progress: progress, router: router) }
                    }
                )

                // Only here, not in `QuietEntryMenu`: protecting a download
                // from the storage limit only means something on a screen
                // that already knows the track is downloaded, and this is
                // the one place besides the Downloads tab itself that does.
                // Reaching an album from Downloads now opens this same
                // screen instead of a separate download-management one —
                // losing this action entirely when that happened is exactly
                // the kind of silent capability drop this codebase's own
                // notes keep warning about.
                if let manifest = downloads.manifest(for: child.id), manifest.state.isPlayableOffline {
                    Button {
                        Task { await downloads.setKept(!manifest.isKept, for: child.id) }
                    } label: {
                        Label(
                            manifest.isKept ? "Don't Keep" : "Keep",
                            systemImage: manifest.isKept ? "pin.slash" : "pin"
                        )
                    }
                }
            }
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if child.isPlayable {
                    Button {
                        QuietHaptics.toggle.play()
                        queue(child, next: true)
                    } label: {
                        Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    .tint(QuietColours.accent)
                }
            }
            // The trailing pair this screen never had, the same bug reported
            // against the Library's own episode list and fixed there first
            // (`LibraryView.swift`) — this row could not carry it until the
            // row itself lived in a real `List`.
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if child.isPlayable {
                    Button {
                        // No haptic here: `downloadOne` reports the outcome,
                        // haptic included, once it knows what happened.
                        downloadOne(child)
                    } label: {
                        Label(
                            downloads.isDownloaded(child.id) ? "Remove download" : "Download",
                            systemImage: downloads.isDownloaded(child.id)
                                ? "arrow.down.circle.fill" : "arrow.down.circle"
                        )
                    }
                    .tint(QuietColours.accent)
                }

                // Same gate `QuietEntryMenu` uses: music has no server-side
                // position to mark finished.
                if child.isPlayable, child.id.kind.resumesPosition {
                    let isFinished = progress.progress(for: child.id)?.isFinished ?? false
                    Button {
                        QuietHaptics.toggle.play()
                        Task { await QuietPlayedToggle.toggle(child, progress: progress, router: router) }
                    } label: {
                        Label(
                            isFinished ? "Mark as unplayed" : "Mark as played",
                            systemImage: isFinished ? "arrow.uturn.backward.circle" : "checkmark.circle"
                        )
                    }
                    .tint(QuietColours.success)
                }

                if editsPlaylist {
                    Button(role: .destructive) {
                        QuietHaptics.removal.play()
                        removeFromPlaylist(at: position)
                    } label: {
                        Label("Remove from playlist", systemImage: "minus.circle")
                    }
                }
            }
            .task {
                if child.id == children.last?.id { await loadMore() }
            }
        }
        // A long press then a drag reorders a playlist of the listener's
        // own, as Apple Music's does; Move up and Move down in the menu are
        // the same thing for VoiceOver.
        .onMove(perform: editsPlaylist ? { offsets, destination in
            var reordered = children
            reordered.move(fromOffsets: offsets, toOffset: destination)
            apply(order: reordered)
        } : nil)

        pagingFooter.plainListRow()
    }

    /// A book's chapters.
    ///
    /// Tapping one starts the book there. That is the only thing a chapter row
    /// can usefully do before playback — there is no position to seek within
    /// yet — and it is what makes this screen worth opening rather than a place
    /// to read a list. No swipe actions: a chapter has no download and no
    /// progress of its own, exactly as `ChapterRow`'s own doc comment says.
    @ViewBuilder
    private var chapterRows: some View {
        if chapters.isEmpty {
            // Plenty of books are one long file with no chapter marks, and the
            // screen still earns its place: cover, running time, download,
            // and a Play that resumes.
            Text("This book has no chapters.")
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 30)
                .plainListRow()
        } else {
            // Same reasoning as `trackRows`: identified by position, not the
            // chapter's own id, so two chapters that happen to share one
            // (a book with a repeated chapter mark) can't collide and drop
            // a row.
            ForEach(Array(chapters.enumerated()), id: \.offset) { position, chapter in
                Button {
                    play(from: chapter.start)
                } label: {
                    ChapterRow(
                        title: chapter.title,
                        ordinal: position + 1,
                        start: chapter.start,
                        duration: chapter.duration,
                        accent: accent,
                        isCurrent: player.item?.id == parent.id && chapter.contains(player.itemTime)
                    )
                }
                .buttonStyle(.quietPressRow)
                .transparentListRow()
            }
        }
    }

    /// Says that more is coming, rather than letting the list simply stop.
    ///
    /// The silent version of this is what made a truncated collection
    /// indistinguishable from a complete one.
    @ViewBuilder
    private var pagingFooter: some View {
        if isLoadingMore {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading more…")
                    .font(QuietTypography.caption)
                    .foregroundStyle(QuietColours.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .accessibilityElement(children: .combine)
        } else if hasPagingFailed {
            HStack(spacing: 12) {
                Text("Couldn't load more")
                    .font(QuietTypography.caption)
                    .foregroundStyle(QuietColours.textSecondary)
                Button("Try again") { Task { await loadMore() } }
                    .buttonStyle(.glass)
                    .font(QuietTypography.itemSubtitle.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        }
    }

    // MARK: - Data

    private var playableChildren: [MediaEntry] {
        children.filter(\.isPlayable)
    }

    private var downloadedCount: Int {
        playableChildren.filter { downloads.isDownloaded($0.id) }.count
    }

    private func server() -> (any MediaServer)? {
        servers.server(providing: parent.id.kind)
    }

    private func load() async {
        guard let server = server() else {
            if !applyOfflineChildren() { error = .notAuthenticated }
            isLoading = false
            return
        }

        // Before the branch below, or a book — which returns early — would draw
        // the tinted placeholder despite having shown a cover on the way in.
        //
        // `.url` and `.local` were ignored here once, so an entry that arrived
        // with its artwork already resolved, which is how Home hands them over,
        // had the same fault for the same reason.
        switch parent.artwork {
        case let .remote(id):
            artworkURL = try? await server.artworkURL(for: id, size: 420)
        case let .url(url), let .local(url):
            artworkURL = url
        case .none:
            artworkURL = nil
        }

        // A book is the item, not a folder of them, so there is nothing to
        // browse — it lists its own chapters instead.
        if parent.role == .book {
            await loadBook(from: server)
            return
        }

        // Beside the albums, not before them: an agent that is slow to
        // answer must not hold the page.
        if parent.role == .artist {
            Task { topSongs = (try? await server.topSongs(byArtistNamed: parent.title)) ?? [] }
            Task { similarArtists = (try? await server.similarArtists(to: parent.id)) ?? [] }
        }

        guard let target = target() else {
            error = .notSupported(capability: "\(parent.role.rawValue) has nothing to open")
            isLoading = false
            return
        }

        // Painted immediately, before the request below even starts — a
        // listener with no signal (or a slow one) should see the album they
        // already have on the device now, not stare at a loading skeleton
        // over content that needs no network at all. A real server response
        // still silently replaces this underneath, so the on-screen list
        // never stays stale longer than the request itself takes.
        let hadOfflineContent = applyOfflineChildren()
        if hadOfflineContent { isLoading = false }

        do {
            let page = try await server.browse(
                BrowseRequest(target: target, offset: 0, limit: Self.pageSize)
            )
            children = page.entries
            consumed = page.consumedCount
            hasMore = page.hasMore
            totalCount = page.totalCount
            error = nil
            correctStaleCountUpstream(loaded: page, on: server)
            await adoptCover(from: page, on: server)
        } catch let serverError as ServerError {
            // A stale-but-present track list beats an error over an album
            // that is sitting right there on the device.
            if !hadOfflineContent { error = serverError }
        } catch {
            if !hadOfflineContent { self.error = .network(detail: error.localizedDescription) }
        }
        isLoading = false
    }

    /// Draws the playlist's cover as the server has it now, where the page
    /// says it has changed since this page's entry was fetched
    /// (`BrowsePage.parentArtwork`), and drops the cached list that still
    /// holds the old one so the grid behind this page is right too.
    private func adoptCover(from page: BrowsePage, on server: any MediaServer) async {
        guard let newer = page.newerArtwork(than: parent), case let .remote(id) = newer else { return }
        guard let url = try? await server.artworkURL(for: id, size: 420), url != artworkURL else { return }
        artworkURL = url
        await LibraryCache().remove(
            forKey: LibraryCache.key(serverID: server.id, target: .playlists)
        )
    }

    /// After a change to the playlist that this page did not load again for:
    /// a song moved or taken out changes the cover the server makes from
    /// them. One request, and only the cover is touched, so a second change
    /// made meanwhile is not put back by an older answer.
    private func refreshCover() async {
        guard parent.role == .playlist, let server = server(), let target = target() else { return }
        guard let page = try? await server.browse(BrowseRequest(target: target, offset: 0, limit: 1)) else { return }
        await adoptCover(from: page, on: server)
    }

    /// Drops the cached playlist *list* when opening this playlist proved its
    /// row was quoting the wrong number.
    ///
    /// **This request is what makes the server's own figure right.** A Navidrome
    /// smart playlist is a saved query: `getPlaylists.view` reports whatever it
    /// last evaluated, and the fetch above is an evaluation. So the row that
    /// said 100 while the playlist holds 105 is correctable for free — the new
    /// count is already on the server, and all this has to do is stop the
    /// cached page from answering with the old one.
    ///
    /// Only when it actually differs, so an ordinary playlist opened twice does
    /// not throw away a good page for nothing. Not awaited: nothing on screen
    /// depends on it.
    private func correctStaleCountUpstream(loaded page: BrowsePage, on server: any MediaServer) {
        guard parent.role == .playlist, !page.hasMore else { return }
        let actual = page.totalCount ?? page.entries.count
        guard let stated = parent.childCount, stated != actual else { return }

        Task {
            await LibraryCache().remove(
                forKey: LibraryCache.key(serverID: server.id, target: .playlists)
            )
        }
        ServerLog.library.info(
            "Playlist row said \(stated, privacy: .public) tracks, it holds \(actual, privacy: .public); dropped the cached list"
        )
    }

    /// Fills `children` from what is already downloaded for this album or
    /// playlist, with no server involved. Returns whether there was anything
    /// to show, so a caller can decide what to do when there was not.
    @discardableResult
    private func applyOfflineChildren() -> Bool {
        let offline = AppServices.shared.downloadedChildren(of: parent)
        guard !offline.isEmpty else { return false }
        children = offline
        consumed = offline.count
        hasMore = false
        totalCount = offline.count
        error = nil
        return true
    }

    /// Appends the next page.
    ///
    /// Driven by the last cell appearing, which is why it has to be idempotent:
    /// a `.task` on a reused cell can fire more than once for the same row.
    private func loadMore() async {
        guard hasMore, !isLoadingMore, !isLoading, error == nil else { return }
        guard let server = server(), let target = target() else { return }

        isLoadingMore = true
        hasPagingFailed = false
        defer { isLoadingMore = false }

        do {
            let page = try await server.browse(
                BrowseRequest(target: target, offset: consumed, limit: Self.pageSize)
            )
            consumed += page.consumedCount
            // Servers can repeat an entry across a page boundary when the
            // library changes mid-scroll; showing it twice would also break the
            // `ForEach` identity this list is built on.
            let known = Set(children.map(\.id))
            children += page.entries.filter { !known.contains($0.id) }
            hasMore = page.hasMore
            totalCount = page.totalCount ?? totalCount
        } catch {
            // A failed page must not discard what is already on screen, nor
            // pass for the end of the list.
            guard !Task.isCancelled else { return }
            hasPagingFailed = true
        }
    }

    /// Loads a book, which has no children to browse.
    ///
    /// A book's chapters are not a browse target — they arrive with the play
    /// session, because only opening one tells the server which files back the
    /// item and where each chapter falls across them. So this resolves the
    /// playable item and reads the chapters off it, which costs the same round
    /// trip that pressing Play would have cost anyway.
    private func loadBook(from server: any MediaServer) async {
        do {
            chapters = try await server.chapters(for: parent.id)
            isBookLoaded = true
            error = nil
        } catch let serverError as ServerError {
            error = serverError
        } catch {
            self.error = .network(detail: error.localizedDescription)
        }
        isLoading = false
    }

    /// What this entry's children are browsed through, or `nil` when it has none.
    private func target() -> BrowseRequest.Target? {
        switch parent.role {
        case .artist: .artist(id: parent.id.remoteID)
        case .album: .album(id: parent.id.remoteID)
        case .playlist: .playlist(id: parent.id.remoteID)
        case .podcast: .podcast(id: parent.id.remoteID)
        case .author: .author(id: parent.id.remoteID)
        case .series: .seriesBooks(id: parent.id.remoteID)
        case .genre: .genre(name: parent.id.remoteID)
        default: nil
        }
    }

    // MARK: - Actions

    /// Set unconditionally, even with no server — leaving it untouched when
    /// disconnected meant `player.resolveItem` was still whatever the *last*
    /// screen that played something had set, which is a different server's
    /// resolver or a stale one for this same server from before it dropped.
    /// Throwing here instead lets the controller's own offline fallback
    /// (`resolveOffline`, wired once in `AppServices`) take over deterministically.
    ///
    /// **Routed by the entry, not by this screen.** It used to capture
    /// `parent.id.kind` and send every entry to that server, which is right
    /// only for as long as the controller is asking about this screen's own
    /// children — and it outlives the screen. `player.resolveItem` is a field
    /// on the shared controller, so whatever is installed here answers
    /// `prepareNext`, `next()` and `enrichChapters` for whatever plays
    /// afterwards; a book opened over a music queue pinned it to Audiobookshelf
    /// and the next music track was resolved as `POST /api/items/<navidrome
    /// -track-id>/play`, a 404 in the device log. Every other resolver in the
    /// app — `AppServices.prepareForPlayback`, `HomeStore`, `SearchStore`,
    /// `MusicLibraryStore` — keys off `entry.id.kind`. This one now does too.
    private func attachResolver() {
        player.resolveItem = { [servers] entry in
            guard let server = servers.server(providing: entry.id.kind) else {
                throw ServerError.notAuthenticated
            }
            return try await server.playbackItem(for: entry)
        }
    }

    /// Shuffle starts on a random track: `AppServices.playAll`, where the
    /// rule is written once for both apps.
    private func playAll(shuffled: Bool) {
        guard !playableChildren.isEmpty else { return }
        QuietHaptics.toggle.play()
        Task { await AppServices.shared.playAll(of: parent, children: children, shuffled: shuffled) }
    }

    private func play(_ entry: MediaEntry) {
        guard entry.isPlayable, playableChildren.contains(entry) else { return }
        Task { await AppServices.shared.play(entry, in: parent, children: children) }
    }

    /// The whole list, unfiltered, filed under this album or playlist:
    /// `AppServices.downloadAll`, Core's, which Android's pages use too.
    private func downloadAll() {
        Task {
            let outcome = await AppServices.shared.downloadAll(of: parent, children: children)
            QuietDownloadFeedback.present(outcome, on: router)
        }
    }

    private var supportsFavourites: Bool {
        servers.supportsFavourites(for: parent.id.kind)
    }

    /// **Per playlist, not just per server.** A Navidrome smart playlist is a
    /// saved query, and one owned by another user is somebody else's — both
    /// come back `readonly`, and both used to be offered "Remove from playlist"
    /// anyway, which the server simply refuses. The capability says the
    /// *server* can edit playlists; `isReadOnly` says whether this one will
    /// accept it.
    private var supportsPlaylistEditing: Bool {
        servers.supportsPlaylistEditing(for: parent.id.kind)
    }

    private func queue(_ entry: MediaEntry, next: Bool) {
        guard entry.isPlayable else { return }
        attachResolver()
        Task {
            if next {
                await player.playNextOrStart(entry)
            } else {
                await player.addToQueueOrStart(entry)
            }
        }
    }

    /// Reloads afterwards because the flag lives on the entry this screen
    /// fetched, and nothing else will tell it the star has changed.
    private func toggleFavourite(_ entry: MediaEntry) {
        guard let server = server() else {
            QuietHaptics.failure.play()
            router.showToast("Can't reach your server", isFailure: true)
            return
        }
        Task {
            do {
                try await server.setFavourite(entry.id, favourite: !entry.isFavourite)
                QuietHaptics.toggle.play()
            } catch {
                // A star that does not change, with nothing said, reads as a
                // missed tap and gets tapped again. Say it did not take.
                QuietHaptics.failure.play()
                router.showToast("Couldn't update favourites", isFailure: true)
            }
            await load()
        }
    }

    /// Same fix as `downloadBook`: removing is local and must not need a
    /// server, which the old `guard` at the top made it need anyway.
    private func downloadOne(_ entry: MediaEntry) {
        Task {
            let outcome = await AppServices.shared.toggleDownload(entry, in: parent, children: children)
            QuietDownloadFeedback.present(outcome, on: router)
        }
    }

    /// Removes one entry, server-side, so it is gone from Navidrome's own copy
    /// of this playlist and every other client, not just this screen.
    ///
    /// `index` is the position in *this* list — `updatePlaylist`'s
    /// `songIndexToRemove`, not the track's id, because a playlist can hold
    /// the same track more than once. The Subsonic side of `browsePlaylist`
    /// always fetches the whole playlist unpaged and slices it client-side
    /// (`NavidromeServer.page`), so `position` here lines up with the
    /// server's own order even after paging has loaded more than one screen.
    /// Rename, from the More menu, in Core's words (`AppServices.rename`).
    private func renamePlaylist() {
        let name = PlaylistAdding.trimmedName(newName)
        Task {
            let outcome = await AppServices.shared.rename(parent, to: name)
            router.showToast(translated: outcome.message, isFailure: !outcome.added)
            if outcome.added { renamedTitle = name }
        }
    }

    /// Off the server, once confirmed, for everyone on its library
    /// (`AppServices.unsubscribe`); the page closes once the server agrees.
    /// Downloads on this device are the listener's and stay.
    private func removePodcast() {
        Task {
            let outcome = await AppServices.shared.unsubscribe(from: parent)
            router.showToast(translated: outcome.message, isFailure: !outcome.succeeded)
            if outcome.succeeded {
                QuietHaptics.removal.play()
                await servers.refreshContent()
                dismiss()
            }
        }
    }

    /// Delete, once confirmed; the page closes once the server agrees.
    private func deletePlaylist() {
        Task {
            let outcome = await AppServices.shared.delete(parent)
            router.showToast(translated: outcome.message, isFailure: !outcome.added)
            if outcome.added {
                QuietHaptics.removal.play()
                dismiss()
            }
        }
    }

    /// Move up or Move down: the row to its neighbour's place.
    private func move(from: Int, to: Int) {
        apply(order: PlaylistAdding.moved(children, from: from, to: to))
    }

    /// Shows the new order at once and sends it whole (`AppServices
    /// .reorder`, since Subsonic has no move call); a refusal puts the
    /// server's order back.
    private func apply(order: [MediaEntry]) {
        guard order != children else { return }
        children = order
        Task {
            let outcome = await AppServices.shared.reorder(parent, to: order)
            guard !outcome.added else {
                await refreshCover()
                return
            }
            router.showToast(translated: outcome.message, isFailure: true)
            await load()
        }
    }

    private func removeFromPlaylist(at index: Int) {
        guard index < children.count else { return }
        let removed = children[index]
        Task {
            // Core's (`AppServices.remove`), as Android's row: said either
            // way, so a swipe that worked is not silent beside one that did
            // not.
            let outcome = await AppServices.shared.remove(removed, at: index, from: parent)
            router.showToast(translated: outcome.message, isFailure: !outcome.added)
            guard outcome.added else { return }
            guard index < children.count, children[index].id == removed.id else {
                // The list changed under this task — a refresh is the
                // honest way to recover rather than guessing which row is
                // still the one that was removed.
                await load()
                return
            }
            children.remove(at: index)
            totalCount = totalCount.map { max($0 - 1, 0) }
            await refreshCover()
        }
    }

}

private extension View {
    /// Strips a `List` row of the chrome it does not need here: the header
    /// and the single-block states (loading, error, empty, the grid) are
    /// each one whole row of custom content, not a row in the usual sense,
    /// and this screen already had its own answer for insets, background and
    /// separators before any of it sat in a `List` at all.
    func plainListRow() -> some View {
        listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    /// For an ordinary track, episode or chapter row.
    ///
    /// This screen used to draw its own divider as a hand-inserted row after
    /// every item — `Divider().padding(.leading, 56)`, sitting between each
    /// real row. Once real rows meant real `List` rows, that divider became
    /// a **second row of its own**, with the `List`'s own minimum row height
    /// around a single hairline — so every item paid for two rows' worth of
    /// vertical space, and the result was a gap that looked like a bug
    /// because it was one. The `List`'s own separator was always the answer;
    /// it just needed the custom one to get out of the way first. Insets
    /// stay zero because `TrackRow` and `ChapterRow` already carry their own
    /// horizontal and vertical padding, built for a `LazyVStack` that never
    /// added any of its own.
    func transparentListRow() -> some View {
        listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
    }
}

// MARK: - Rows

/// One chapter of a book.
///
/// Deliberately not `TrackRow`. A chapter has no download of its own, no
/// progress of its own and no separate identity on the server — it is a position
/// in one item, and a row that offered the same affordances as a track would be
/// promising four things that do not exist.
private struct ChapterRow: View {
    let title: String
    let ordinal: Int
    let start: TimeInterval
    let duration: TimeInterval
    let accent: QuietAccent
    /// Whether playback is inside this chapter right now.
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: 12) {
            if isCurrent {
                Image(systemName: "waveform")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent.colour)
                    .frame(width: 26)
                    .accessibilityLabel("Now playing")
            } else {
                Text("\(ordinal)")
                    .font(QuietTypography.timecode)
                    .foregroundStyle(QuietColours.textSecondary)
                    .frame(width: 26, alignment: .trailing)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(QuietTypography.itemTitle)
                    .foregroundStyle(isCurrent ? accent.colour : QuietColours.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                // Where it begins in the book, which is what tells you how far
                // in a chapter sits without counting the rows above it.
                Text(Timecode.long(start))
                    .font(QuietTypography.compactItemSubtitle)
                    .foregroundStyle(QuietColours.textSecondary)
            }

            Spacer(minLength: 8)

            if duration > 0 {
                Text(Timecode.short(duration))
                    .font(QuietTypography.timecode)
                    .foregroundStyle(QuietColours.textSecondary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Double tap to play from this chapter.")
    }
}

/// Internal rather than `private` so `TrackRowSnapshotTests` can render it to a
/// real image. The quality badge's width is negotiated inside this `HStack` and
/// nowhere else, so a test that rebuilt an approximation of the row would be
/// testing its own approximation.
struct TrackRow: View {
    let entry: MediaEntry
    let ordinal: Int?
    let download: DownloadManifest.State?
    let progress: LocalProgress?
    let accent: QuietAccent
    /// Whether this is the track currently loaded in the player. An album list
    /// with no marker gave no way to tell where you were in it.
    var isCurrent: Bool = false

    @Environment(\.dynamicTypeSize) private var typeSize

    /// What the file is, what has happened to it, and how long it is.
    @ViewBuilder
    private var marks: some View {
        // Before the offline and played marks rather than after: this
        // describes the file itself, they describe what has happened to it.
        QuietQualityBadge(quality: entry.quality, accent: accent)

        if progress?.isFinished == true {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(QuietColours.success)
                .accessibilityLabel("Played")
        }

        // Offline state in place: available, arriving, or failed. Without
        // it there is no way to tell what will still work on a plane.
        switch download {
        case .completed:
            Image(systemName: "arrow.down.circle.fill")
                .font(.caption)
                .foregroundStyle(accent.colour)
                .accessibilityLabel("Downloaded")
        case .queued, .downloading:
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel("Downloading")
        case .partial, .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.caption)
                .foregroundStyle(QuietColours.warning)
                .accessibilityLabel("Download incomplete")
        case nil:
            EmptyView()
        }

        if let duration = entry.duration {
            Text(Timecode.short(duration))
                .font(QuietTypography.timecode)
                .foregroundStyle(QuietColours.textSecondary)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            if isCurrent {
                Image(systemName: "waveform")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent.colour)
                    .frame(width: 26)
                    .accessibilityLabel("Now playing")
            } else if let ordinal {
                Text("\(ordinal)")
                    .font(QuietTypography.timecode)
                    .foregroundStyle(QuietColours.textSecondary)
                    .frame(width: 26, alignment: .trailing)
            } else {
                Image(systemName: accent.symbolName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(accent.colour)
                    .frame(width: 26)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(QuietTypography.itemTitle)
                    .foregroundStyle(isCurrent ? accent.colour : QuietColours.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if let detail {
                    Text(detail)
                        .font(QuietTypography.compactItemSubtitle)
                        .foregroundStyle(QuietColours.textSecondary)
                        .lineLimit(1)
                }
                if typeSize.isAccessibilitySize {
                    HStack(spacing: 10) { marks }
                }
            }
            .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : nil, alignment: .leading)

            // Beside the words, or under them where the type is large: see
            // `MediaRow`, where the same row of marks left "SYNESTHESIA" a
            // column it had to be hyphenated into.
            if !typeSize.isAccessibilitySize {
                Spacer(minLength: 8)
                marks
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var detail: String? {
        if case let .inProgress(_, remaining?) = ListeningState(progress: progress, duration: entry.duration) {
            return remaining.formattedRemaining
        }
        // An episode's subtitle is the show, which is the screen you are
        // already on; when it came out is the thing worth the line. Formatted
        // here rather than carried on the entry — the adapter used to bake
        // "2 hr ago" into `subtitle` at fetch time, and a cached page (or a
        // download that copied it) went on saying that for days. See
        // `Date.relativeDescription`.
        if entry.role == .episode, let published = entry.publishedAt {
            return published.relativeDescription
        }
        return entry.subtitle
    }

}

/// A tile in the album grid an artist or a series opens onto.
///
/// This used to be handed `artworkURL: nil` from its only call site and had no
/// code to fetch one anyway, so **every album under an artist drew as a plain
/// tinted square** — the covers existed on the server and were simply never
/// asked for. It resolves its own artwork now, the same way `MediaArtwork` in
/// the Library does.
/// One artist in the Similar artists row: a circle, as people are drawn
/// everywhere else, with an edge of its own, because `QuietArtwork` has no
/// intrinsic size and a row is not a grid.
private struct SimilarArtistTile: View {
    let entry: MediaEntry
    let server: (any MediaServer)?

    @State private var artworkURL: URL?

    private static let edge: CGFloat = 104

    var body: some View {
        VStack(spacing: 8) {
            QuietArtwork(
                url: artworkURL,
                title: entry.title,
                kind: entry.id.kind,
                edge: Self.edge,
                isCircular: true
            )
            .task(id: entry.id) {
                guard case let .remote(id) = entry.artwork, let server else { return }
                artworkURL = try? await server.artworkURL(for: id, size: 300)
            }
            Text(entry.title)
                .font(QuietTypography.compactItemTitle)
                .foregroundStyle(QuietColours.textPrimary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
        }
        .frame(width: Self.edge)
        .accessibilityElement(children: .combine)
    }
}

private struct CollectionTile: View {
    let entry: MediaEntry
    let server: (any MediaServer)?

    @State private var artworkURL: URL?

    private var accent: QuietAccent { QuietAccent(entry.id.kind) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            QuietArtwork(
                url: artworkURL,
                title: entry.title,
                kind: entry.id.kind,
                cornerRadius: QuietMetrics.Radius.medium
            )
            .task(id: entry.id) {
                guard case let .remote(id) = entry.artwork, let server else { return }
                artworkURL = try? await server.artworkURL(for: id, size: 300)
            }

            Text(entry.title)
                .font(QuietTypography.compactItemTitle)
                .foregroundStyle(QuietColours.textPrimary)
                .lineLimit(1)

            if let subtitle = entry.subtitle {
                Text(subtitle)
                    .font(QuietTypography.compactItemSubtitle)
                    .foregroundStyle(QuietColours.textSecondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Header controls

private extension View {
    /// A secondary control of a page's header: a glass circle of one fixed
    /// size, in the kind's colour, beside a Play that takes the rest of the
    /// row.
    ///
    /// Fixed by hand and not left to `.buttonStyle(.glass)`: that style
    /// pads its label by an amount that grows with the text size, so the
    /// three of these were 76 points wide each and 89 at an accessibility
    /// size, and Play, which had what they left, was the smallest button in
    /// the row where it mattered most (the large tour, 2026-12-28). A
    /// symbol in a control of fixed size is a fixed size too.
    func headerCircle(_ accent: QuietAccent) -> some View {
        self
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(accent.colour)
            .frame(width: QuietMetrics.headerControl, height: QuietMetrics.headerControl)
            .contentShape(Circle())
    }

    /// The glass of a header circle, put on the control and never inside
    /// its label: a menu draws glass of its own round a label that has
    /// some (seen on the player's More, 2026-12-28).
    func headerCircleGlass() -> some View {
        quietGlassControl(in: Circle())
    }
}
