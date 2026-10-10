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

    let parent: MediaEntry

    @State private var children: [MediaEntry] = []
    @State private var addingToPlaylist: MediaEntry?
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
        .navigationTitle(showsBarTitle ? parent.title : "")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $addingToPlaylist) { track in
            AddToPlaylistSheet(track: track)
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
                Text(parent.title)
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

            if isBookLoaded {
                bookActions
            } else if !playableChildren.isEmpty, !opensChildren {
                // Deliberately not offered over a grid of books. A book is
                // playable, so an author page used to grow a Play button
                // meaning "play everything this author wrote" and a Download
                // button meaning "fetch their entire catalogue" — hundreds of
                // gigabytes behind one tap. Neither is a thing anyone wants;
                // both are one tap away on the book itself.
                actions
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

    /// Whose it is, in the accent colour: an album's artist, a book's author.
    ///
    /// Nothing for an artist, an author, a series or a playlist. Their
    /// subtitle is a count ("6 books", "2 tracks"), and the line beneath
    /// already gives the count with the running time beside it, so a series
    /// page read "6 books" and then "6 books · 3h 20m" directly under it.
    private var makerLine: String? {
        switch parent.role {
        case .artist, .author, .series, .playlist: nil
        case .album, .book, .podcast, .track, .episode: parent.subtitle
        }
    }

    /// The facts under the title. While the page is still loading, or for an
    /// artist (whose albums are opened, not counted as playable), the entry's
    /// own count stands in, so the line does not appear from nothing.
    private var factsLine: String {
        guard metaLine.isEmpty, makerLine == nil else { return metaLine }
        return parent.subtitle ?? ""
    }

    /// Track count, running time, and offline state — the three facts worth
    /// knowing before pressing anything.
    private var metaLine: String {
        if isBookLoaded { return bookMetaLine }

        var parts: [String] = []
        let count = playableChildren.count
        // What the server says it holds, not what has been paged in so far —
        // otherwise the count climbs as you scroll, which reads as the number
        // having been wrong rather than partial.
        let stated = hasMore ? (totalCount ?? count) : count
        if stated > 0 {
            parts.append(countText(stated))
        }
        // Running time stays a sum of what is actually known. Extrapolating it
        // from a page would be inventing a number.
        let total = playableChildren.compactMap(\.duration).reduce(0, +)
        if total > 0, !hasMore {
            parts.append(total.formattedDuration)
        }
        if downloadedCount > 0 {
            parts.append(
                downloadedCount == count
                    ? String(localized: "Downloaded")
                    : String(localized: "\(downloadedCount) offline")
            )
        }
        return parts.joined(separator: " · ")
    }

    /// One answer for the whole record: the **worst** tier among its tracks, so
    /// "Lossless" here means all of it is, not that one bonus track happens to
    /// be.
    ///
    /// Withheld while `hasMore` is true. A half-paged album describing itself
    /// from the tracks that have loaded so far would change its own badge as
    /// someone scrolled, which reads as the first answer having been wrong —
    /// the same failure the track count above deliberately avoids.
    private var collectionTier: AudioQuality.Tier? {
        guard !hasMore, !playableChildren.isEmpty else { return nil }
        return AudioQuality.collectionTier(of: playableChildren.map(\.quality))
    }

    /// "11 tracks", "23 episodes", "6 books", each from the catalogue with
    /// its own plural forms.
    ///
    /// An author's or a series' children are whole books, not tracks — calling
    /// them "12 tracks" would be describing the wrong thing entirely. This was
    /// a noun and an `s` put together by hand, which is an English rule: the
    /// header of every album, show and series read "11 tracks", "23 episodes"
    /// and "6 books" in all eight other languages (seen on screen in German,
    /// 2026-10-02).
    private func countText(_ count: Int) -> String {
        switch parent.role {
        case .author, .series:
            String(localized: "\(count) books")
        default:
            parent.id.kind == .podcast
                ? String(localized: "\(count) episodes")
                : String(localized: "\(count) tracks")
        }
    }

    /// Length, chapters, how much is left, and whether it is on the device.
    ///
    /// How far through you are goes first. It is the question a book you already
    /// know answers — "have I got an hour left or six" — and the only reason a
    /// twenty-hour item needs a screen of its own before it starts.
    private var bookMetaLine: String {
        var parts: [String] = []
        let saved = progress.progress(for: parent.id)

        // `ListeningState` decides "started", the one rule Home and CarPlay use;
        // this was a hand-written `> 30` (forensic audit V7).
        switch ListeningState(progress: saved, duration: parent.duration) {
        case let .inProgress(_, remaining):
            if let remaining { parts.append(remaining.formattedRemaining) }
        case .notStarted, .finished:
            if let duration = parent.duration, duration > 0 {
                parts.append(duration.formattedDuration)
            }
        }

        if !chapters.isEmpty {
            parts.append(String(localized: "\(chapters.count) chapters"))
        }
        if saved?.isFinished == true {
            parts.append(String(localized: "Finished"))
        }
        if downloads.isDownloaded(parent.id) {
            parts.append(String(localized: "Downloaded"))
        }
        return parts.joined(separator: " · ")
    }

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
                .font(.system(size: 17, weight: .medium))
                .frame(width: 52, height: 46)
            }
            .buttonStyle(.glass)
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
        attachResolver()
        Task {
            // Through the queue path, which asks the disk first and fetches a
            // downloaded book's chapters behind playback. This page used to
            // resolve the book itself, **server first**, falling back to the
            // download only on an error, so a downloaded book waited on the
            // network before it made a sound; `waitsForConnectivity` holds
            // that request for up to two minutes on the weak signal the
            // download was for (forensic audit V9, the §3.51 rule).
            await player.play(entries: [parent], startingAt: 0, startAt: start)
        }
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
            let outcome = await downloads.toggle(
                parent,
                children: { [] },
                resolve: { entry in try await resolveForDownload(entry) }
            )
            QuietDownloadFeedback.present(outcome, on: router)
        }
    }

    /// The server this page's items come from, or the error that says there
    /// is none. Removing never goes through here: it is local and must never
    /// wait on a server.
    private func resolveForDownload(_ entry: MediaEntry) async throws -> PlaybackItem {
        guard let server = server() else { throw ServerError.notAuthenticated }
        return try await server.downloadItem(for: entry)
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button {
                playAll(shuffled: false)
            } label: {
                // Icon only, not `Label("Play", systemImage: "play.fill")`.
                // The `Label` was rendering as its title alone with no glyph
                // beside it at all — `.glassProminent` collapsing it to
                // title-only under some condition this button style
                // triggers and `.glass` on the icon-only buttons beside it
                // does not. Sidestepping the mystery beats chasing it: a
                // bare `Image` cannot lose an icon it never had a title to
                // collapse onto, and it reads the way the row's other three
                // buttons already do.
                Image(systemName: "play.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(.glassProminent)
            .accessibilityLabel("Play")

            // Shuffling a podcast is meaningless; shuffling an album is not.
            //
            // Icon-only now, at the same fixed 52pt as Download and the
            // overflow menu — not a second flexible-width label sharing the
            // row with Play. Two equal-width flexible buttons sounds
            // symmetric but is not: splitting the row's remaining space
            // evenly gave "Shuffle" the tightest allowance of anything in
            // the row, and a `lineLimit`/`minimumScaleFactor` pair could only
            // decide *how* it failed under real pressure — wrapping to two
            // lines, or shrinking until "Shuffle" read as "S…" — not stop it
            // failing. A fixed-width icon button cannot be squeezed at all.
            if parent.id.kind == .music {
                Button {
                    playAll(shuffled: true)
                } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: 52, height: 46)
                }
                .buttonStyle(.glass)
                .accessibilityLabel("Shuffle")
            }

            Button {
                downloadAll()
            } label: {
                ZStack {
                    if let fraction = collectionDownloadProgress {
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
                            .font(.system(size: 17, weight: .medium))
                    }
                }
                .frame(width: 52, height: 46)
            }
            .buttonStyle(.glass)
            .disabled(downloadedCount == playableChildren.count || collectionDownloadProgress != nil)
            .accessibilityLabel(downloadAccessibilityLabel)

            collectionMenu
        }
    }

    /// Everything the header has room to *mean* but not to show.
    ///
    /// A collection offered Play, Shuffle and Download and nothing else — no way
    /// to queue an album behind what is playing, and no way back to the artist
    /// from one of their records, which every player this is measured against
    /// puts one long-press away. The actions themselves already existed on
    /// `PlaybackController`; there was simply nowhere on this screen to ask for
    /// them.
    private var collectionMenu: some View {
        Menu {
            if !playableChildren.isEmpty {
                Button {
                    QuietHaptics.toggle.play()
                    queueAll(next: true)
                } label: {
                    Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
                }

                Button {
                    QuietHaptics.toggle.play()
                    queueAll(next: false)
                } label: {
                    Label("Add to queue", systemImage: "text.append")
                }
            }

            // Only from a record to its maker, never the other way — an artist
            // page has no artist to go to, and neither does a playlist.
            if let artist = parentArtist {
                NavigationLink(value: artist) {
                    Label("Go to artist", systemImage: "music.mic")
                }
            }

            if downloadedCount > 0 {
                Divider()
                Button(role: .destructive) {
                    removeAllDownloads()
                } label: {
                    Label("Remove downloads", systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .medium))
                .frame(width: 52, height: 46)
        }
        .buttonStyle(.glass)
        .accessibilityLabel("More actions for \(parent.title)")
    }

    /// The artist an album belongs to, when the entry carries enough to address
    /// one. `nil` rather than a guess: navigating to the wrong artist is worse
    /// than not offering it. Built by `MediaEntry.maker`, which the player's
    /// artist line uses too.
    private var parentArtist: MediaEntry? {
        guard parent.role == .album else { return nil }
        return parent.maker
    }

    /// Queues the whole collection in listening order, never the shuffled one:
    /// "add to queue" on an album means the album.
    private func queueAll(next: Bool) {
        let tracks = playableChildren
        guard !tracks.isEmpty else { return }
        attachResolver()
        Task {
            if player.item == nil {
                await player.play(entries: tracks, startingAt: 0, from: parent)
                return
            }
            // Reversed for Play next, so the first track ends up first: each
            // insertion goes directly after what is playing.
            for entry in (next ? tracks.reversed() : tracks) {
                if next { player.playNext(entry) } else { player.addToQueue(entry) }
            }
        }
    }

    private func removeAllDownloads() {
        let doomed = playableChildren.filter { downloads.isDownloaded($0.id) }.map(\.id)
        // The array version, which has existed since a 40-track album was
        // watched counting itself down 40, 39, 38 as it was swiped away. This
        // call site was still looping the single-id one beside it.
        Task { await downloads.remove(doomed) }
    }

    /// Average progress across everything still downloading, or `nil` when
    /// nothing in this collection is in flight.
    private var collectionDownloadProgress: Double? {
        let active = playableChildren.compactMap { downloads.manifest(for: $0.id) }
            .filter { manifest in
                switch manifest.state {
                case .queued, .downloading: true
                case .completed, .partial, .failed: false
                }
            }
        guard !active.isEmpty else { return nil }
        return active.reduce(0.0) { $0 + $1.fractionCompleted } / Double(active.count)
    }

    private var downloadAccessibilityLabel: String {
        if let fraction = collectionDownloadProgress {
            return String(localized: "Downloading, \(Int(saturating: fraction * 100)) percent")
        }
        return downloadedCount == playableChildren.count
            ? String(localized: "Downloaded")
            : String(localized: "Download all")
    }

    private var downloadSymbol: String {
        downloadedCount == playableChildren.count && !playableChildren.isEmpty
            ? "arrow.down.circle.fill"
            : "arrow.down.circle"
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
            ContentUnavailableView {
                Label("Empty", systemImage: accent.symbolName)
            } description: {
                Text("\(parent.title) has nothing in it.")
            }
            .padding(.top, 40)
            .plainListRow()
        } else if opensChildren {
            // Drawn by `page` in a `ScrollView`, never as a row here.
            EmptyView()
        } else {
            trackRows
        }
    }

    /// Whether these children are things to open rather than play.
    ///
    /// Books as well as albums. An author or a series returns whole books, and
    /// they were falling through to the track list — so tapping one started
    /// twenty hours of audio, the same jolt the Library used to give. A book
    /// opens everywhere now, and a grid of covers is the right shape for it:
    /// it matches the Library's own Audiobooks layout.
    private var opensChildren: Bool {
        children.contains { $0.role == .album || $0.role == .book }
    }

    /// The whole grid, in `page`'s `ScrollView`: nothing in it needs a swipe,
    /// since an artist's albums and an author's books are opened, not managed
    /// a track at a time. Not a `List` row: see `page`.
    private var collectionGrid: some View {
        VStack(spacing: 0) {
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
                    // The position in *this* list, not the server's own
                    // track index. `child.ordinal` is whatever the file's
                    // metadata says, so a one-track album pulled out of a
                    // compilation displayed a lone row numbered "12" —
                    // counting something the listener cannot see. The
                    // server's number is only right when the list is the
                    // whole record, which is exactly when it agrees with
                    // the position anyway.
                    ordinal: parent.id.kind == .music ? position + 1 : nil,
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
                    isDownloaded: downloads.isDownloaded(child.id),
                    isFavourite: child.isFavourite,
                    supportsFavourites: supportsFavourites,
                    supportsPlaylistEditing: supportsPlaylistEditing,
                    isFinished: progress.progress(for: child.id)?.isFinished ?? false,
                    playNext: { queue(child, next: true) },
                    addToQueue: { queue(child, next: false) },
                    toggleFavourite: { toggleFavourite(child) },
                    addToPlaylist: { addingToPlaylist = child },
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

                // Only here, and only over a playlist's own children: removing
                // is a position in *this* list, which is exactly what makes it
                // wrong to offer from `QuietEntryMenu` — that menu is shared by
                // screens with no ordinal of their own to remove.
                if parent.role == .playlist, supportsPlaylistEditing {
                    Divider()
                    Button(role: .destructive) {
                        removeFromPlaylist(at: position)
                    } label: {
                        Label("Remove from playlist", systemImage: "minus.circle")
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

                if parent.role == .playlist, supportsPlaylistEditing {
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
        } catch let serverError as ServerError {
            // A stale-but-present track list beats an error over an album
            // that is sitting right there on the device.
            if !hadOfflineContent { error = serverError }
        } catch {
            if !hadOfflineContent { self.error = .network(detail: error.localizedDescription) }
        }
        isLoading = false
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
        guard let groupID = musicGroupID else { return false }
        let offline = OfflineLibrary.children(ofGroupID: groupID, in: downloads.manifests)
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
            // A failed page must not discard what is already on screen. Paging
            // stops, and pull-to-refresh is the way back.
            hasMore = false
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

    private func playAll(shuffled: Bool) {
        let tracks = playableChildren
        guard !tracks.isEmpty else { return }
        attachResolver()
        QuietHaptics.toggle.play()
        Task {
            // Shuffle has to be applied *after* `play(entries:)`, which builds a
            // fresh queue and clears the flag itself — but the start index is
            // fixed before that, and it was always 0. So Shuffle opened on track
            // one every time and only randomised what came after, which is
            // immediately obvious on an album you know well.
            let start = shuffled ? Int.random(in: tracks.indices) : 0
            await player.play(entries: tracks, startingAt: start, from: parent)
            if shuffled {
                player.setShuffled(true)
            }
        }
    }

    private func play(_ entry: MediaEntry) {
        guard entry.isPlayable else { return }
        let tracks = playableChildren
        guard let index = tracks.firstIndex(of: entry) else { return }
        attachResolver()
        Task { await player.play(entries: tracks, startingAt: index, from: parent) }
    }

    private func downloadAll() {
        guard server() != nil else {
            QuietDownloadFeedback.present(.unreachable, on: router)
            return
        }
        Task {
            // The whole list, unfiltered: `download(entries:resolve:)` skips
            // what is already on the device itself, which is what keeps each
            // track's `groupIndex` equal to its place on the record rather than
            // its place among whatever happened to be missing.
            let result = await downloads.download(
                entries: playableChildren,
                groupID: musicGroupID,
                groupTitle: musicGroupTitle,
                groupIsPlaylist: parent.role == .playlist
            ) { entry in
                try? await resolveForDownload(entry)
            }
            QuietDownloadFeedback.present(result.outcome, on: router)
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
        servers.supportsPlaylistEditing(for: parent.id.kind) && !parent.isReadOnly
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
            let outcome = await downloads.toggle(
                entry,
                groupID: musicGroupID,
                groupTitle: musicGroupTitle,
                groupIndex: playableChildren.firstIndex(of: entry),
                groupIsPlaylist: parent.role == .playlist,
                children: { [] },
                resolve: { try await resolveForDownload($0) }
            )
            QuietDownloadFeedback.present(outcome, on: router)
        }
    }

    /// This screen's own id and name, when a track downloaded from it should
    /// be remembered as belonging to it — see `DownloadManifest.groupID`.
    ///
    /// Only a playlist or an album is a group worth keeping: an artist page
    /// is not itself a stable download identity (tracks on it may span many
    /// albums), and every other kind either isn't music or already groups
    /// another way.
    private var musicGroupID: String? {
        guard parent.id.kind == .music, parent.role == .album || parent.role == .playlist else { return nil }
        return parent.id.remoteID
    }

    private var musicGroupTitle: String? {
        musicGroupID == nil ? nil : parent.title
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
    private func removeFromPlaylist(at index: Int) {
        guard let server = server(), index < children.count else { return }
        let removed = children[index]
        Task {
            do {
                try await server.removeFromPlaylist(parent.id, songIndex: index)
                guard index < children.count, children[index].id == removed.id else {
                    // The list changed under this task — a refresh is the
                    // honest way to recover rather than guessing which row is
                    // still the one that was removed.
                    await load()
                    return
                }
                children.remove(at: index)
                totalCount = totalCount.map { max($0 - 1, 0) }
            } catch {
                router.showToast("Couldn't remove \(removed.title)", isFailure: true)
            }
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
            }

            Spacer(minLength: 8)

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
