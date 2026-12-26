import SwiftUI
import QuietCastCore
import UIKit

/// The full-screen player.
///
/// Transport splits by content kind, which is the design's best structural call:
/// music gets shuffle and track skip, spoken audio gets skip-back/forward plus
/// speed, chapters and a sleep timer. The split is driven by `MediaKind`, so it
/// is decided by what is playing rather than by which screen opened it.
struct PlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(ServerStore.self) private var servers
    @Environment(DownloadManager.self) private var downloads
    let controller: PlaybackController

    @State private var scrubPosition: Double?
    @State private var confirmingRemoveDownload = false
    /// One selection rather than three booleans.
    ///
    /// Several `.sheet(isPresented:)` on one view silently keeps only one of
    /// them — the trap that once made Chapters, Speed and the sleep timer all
    /// appear dead in the other player. Adding Speed and the timer here means
    /// this screen now has three sheets and had to stop using the pattern that
    /// only works for one.
    @State private var activeSheet: PlayerSheet?
    /// Resolved through the server, so a `.remote` cover token is asked about.
    @State private var resolvedArtwork: URL?
    /// The playing song's lyrics, when its server has any. Nil hides the
    /// control rather than offering a sheet with nothing in it.
    @State private var lyrics: Lyrics?

    private enum PlayerSheet: String, Identifiable {
        case queue, speed, sleep, lyrics, pro, addToPlaylist, speakers
        var id: String { rawValue }
    }

    /// Where the player's overflow leads: the same links the titles are
    /// (`PlayerLinks`), and Add to playlist for the playing song, where the
    /// server edits playlists. Neither player had a way to any of them
    /// from a menu, and on Android the titles were not links at all.
    private var links: PlayerLinks { PlayerLinks(current: controller.queue.current, item: controller.item) }

    private var offersAddToPlaylist: Bool {
        guard let current = controller.queue.current, current.id == controller.item?.id else { return false }
        return current.actions(AppServices.shared.actionContext(for: current, isFavourite: false, available: [.addToPlaylist])).contains(.addToPlaylist)
    }

    var body: some View {
        NavigationStack {
            if let item = controller.item, item.kind.isSpokenWord {
                // The identical wrapper the music branch uses below — same
                // geometry, same cover sizing, same scroll behaviour. The two
                // players were laid out by two different pieces of code with
                // nothing shared but a colour, which is most of why one felt
                // finished and the other did not.
                GeometryReader { proxy in
                    ScrollView {
                        SpokenPlayerView(
                            controller: controller,
                            artworkURL: resolvedArtwork,
                            fitting: Self.fittingHeight(in: proxy.size),
                            spacing: Self.rowSpacing(in: proxy.size, typeSize: typeSize),
                            chooseSpeaker: { activeSheet = .speakers }
                        )
                        .padding(.horizontal, 24)
                        .padding(.vertical, Self.verticalPadding)
                        .frame(minHeight: proxy.size.height)
                        // See `QuietMetrics.screenWidth`: a defensive clamp
                        // against the whole layout drawing wider than the
                        // real screen, whatever width an ancestor proposes.
                        .frame(maxWidth: QuietMetrics.screenWidth)
                    }
                    // A defined top edge, because the cover scrolls under the
                    // bar. With the default effect the artwork ran straight into
                    // "Now Playing" — the words of the book jacket colliding
                    // with the words of the title bar, both black, neither with
                    // anything behind it.
                    .scrollEdgeEffectStyle(.hard, for: .top)
                    .scrollBounceBehavior(.basedOnSize)
                }
                .background(ambientBackground(for: item))
                .navigationTitle("Now Playing")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    dismissButton
                    moreButton
                    queueButton
                    lyricsButton
                    originTitle
                }
            } else if let item = controller.item {
                // A `GeometryReader`, so the cover can be given a **definite**
                // edge rather than being left to take whatever the rest of the
                // screen leaves.
                //
                // `QuietArtwork` is built on `Color.clear.aspectRatio(1, .fit)`,
                // which has no ideal size of its own — deliberately, so a
                // portrait cover cannot grow a grid row. In a `ScrollView` that
                // is harmless: height is unbounded and the ratio resolves from
                // the width, which is why the spoken player was always fine. In
                // *this* `VStack` it made the cover the one child with no claim
                // on the space, so the seven intrinsically-sized siblings below
                // took all of it and **the album cover collapsed to zero height
                // on every multi-track album** — rendering perfectly in the mini
                // player 400pt below at the same moment, which is what made it
                // look like anything but a layout bug.
                GeometryReader { proxy in
                    ScrollView {
                        musicLayout(
                            for: item,
                            fitting: Self.fittingHeight(in: proxy.size),
                            spacing: Self.rowSpacing(in: proxy.size, typeSize: typeSize)
                        )
                        .padding(.horizontal, 24)
                        .padding(.vertical, Self.verticalPadding)
                        // Centres the layout while it fits, and lets it grow
                        // past the screen when it cannot.
                        .frame(minHeight: proxy.size.height)
                        // See `QuietMetrics.screenWidth`: a defensive clamp
                        // against the whole layout drawing wider than the
                        // real screen, whatever width an ancestor proposes.
                        .frame(maxWidth: QuietMetrics.screenWidth)
                    }
                    // Scrolls only when it has to. A now-playing screen that
                    // scrolls by default is a settings form — but one that
                    // *cannot* scroll clipped its own transport off the bottom
                    // at accessibility text sizes, which is how the audit found
                    // "-1:25" rendered as "1:25" with the minus sign past the
                    // screen edge.
                    .scrollBounceBehavior(.basedOnSize)
                }
                // Music had a flat ground while books and podcasts got the accent
                // wash, so the app's most-used player was also its plainest. The
                // two branches now share one treatment.
                .background(ambientBackground(for: item))
                .navigationTitle("Now Playing")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    dismissButton
                    moreButton
                    queueButton
                    lyricsButton
                    originTitle
                }
            } else {
                ContentUnavailableView("Nothing playing", systemImage: "music.note")
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .queue:
                QueueSheet(controller: controller)
            case .speed:
                PlaybackSpeedSheet(controller: controller, accent: sheetAccent) {
                    activeSheet = nil
                }
            case .sleep:
                SleepTimerSheet(controller: controller, accent: sheetAccent) {
                    activeSheet = nil
                }
            case .addToPlaylist:
                if let current = controller.queue.current {
                    AddToPlaylistSheet(track: current)
                }
            case .speakers:
                // Here for books too, not in their own view: that view goes
                // when the phone's playback is put away, and would take the
                // sheet with it before it had said where the book went.
                SpeakerSheet(controller: controller, accent: sheetAccent) { speaker in
                    router.showToast("Playing on \(speaker.name)")
                    dismiss()
                }
            case .lyrics:
                if let lyrics {
                    LyricsSheet(controller: controller, lyrics: lyrics, accent: sheetAccent)
                }
            case .pro:
                // Raised from here, over the player, rather than through the
                // router: the root's one sheet is this player, and asking it
                // for another would put the player away.
                ProSheet(reason: .downloads)
            }
        }
        // Asked once per song, from the music server only, and only when it
        // advertises lyrics (the adapter answers nil otherwise, without a
        // request). Books and podcasts have none.
        .task(id: controller.item?.id) {
            lyrics = nil
            guard let item = controller.item else { return }
            // Which server, and only music: `AppServices.lyrics`, Android's too.
            let found = await AppServices.shared.lyrics(for: item)
            guard !Task.isCancelled, controller.item?.id == item.id else { return }
            lyrics = found
        }
        .task(id: controller.item?.id) {
            guard let item = controller.item else {
                resolvedArtwork = nil
                return
            }
            resolvedArtwork = await servers.artworkURL(for: item)
        }
        .confirmationDialog(
            "Remove this download?",
            isPresented: $confirmingRemoveDownload,
            titleVisibility: .visible
        ) {
            Button("Remove download", role: .destructive) {
                guard let item = controller.item else { return }
                QuietHaptics.removal.play()
                Task { await downloads.remove(item.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The audio file is deleted from this device. It stays on your server.")
        }
    }

    private var sheetAccent: Color {
        controller.item.map { accent(for: $0).colour } ?? QuietColours.accent
    }

    // MARK: - Music layout

    /// The cover, then everything else.
    ///
    /// `QuietCoverStack` rather than one `VStack`: the cover takes what the
    /// rows beneath it leave, so the whole player is on screen without
    /// scrolling whenever the screen can hold it. See that type for what a
    /// fixed share of the height used to cost.
    private func musicLayout(for item: PlaybackItem, fitting: CGFloat, spacing: CGFloat) -> some View {
        QuietCoverStack(fitting: fitting, spacing: spacing) {
            artwork(for: item)

            VStack(spacing: spacing) {
                PlayerTitles(item: item, links: PlayerLinks(current: controller.queue.current, item: item))

                PlayerInfoLine(item: item)

                if let chapter = controller.currentChapter {
                    Text(chapter.title)
                        .font(QuietTypography.caption)
                        .foregroundStyle(QuietColours.textSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .quietGlassControl(interactive: false)
                }

                scrubber
                seekUndo
                musicTransport
                // Not through CarPlay, where the car sets the volume and the system
                // slider hides itself (`PlaybackController.phoneSetsVolume`).
                if controller.phoneSetsVolume {
                    QuietVolumeSlider(tint: QuietAccent(item.kind).colour)
                }
                musicControlRow
            }
        }
    }

    /// Above and below the player's content, inside the scroll view.
    static let verticalPadding: CGFloat = 16

    /// The height both players fit their content to: what the scroll view
    /// shows, less its own padding.
    static func fittingHeight(in size: CGSize) -> CGFloat {
        max(0, size.height - verticalPadding * 2)
    }

    /// Between the player's rows.
    ///
    /// Tighter where height is short, so the cover keeps a sensible size on
    /// the phones most people hold rather than giving all of it to the gaps:
    /// 22pt between a dozen rows is a quarter of an iPhone 17's player.
    ///
    /// And tighter again on the shortest screen there is. On an iPhone SE
    /// (667pt) the audiobook player's cover is already at its floor, so the
    /// gaps are the only thing left to give: at 16pt its last row of controls
    /// ended a point and a half *past* the bottom of the screen, with no
    /// margin, and the player scrolled (measured by the UI test on iOS 26.0,
    /// 2026-10-02). Eight gaps at 12pt bring 32pt back and the row sits clear.
    static func rowSpacing(in size: CGSize, typeSize: DynamicTypeSize) -> CGFloat {
        if typeSize.isAccessibilitySize { return 16 }
        if size.height < 620 { return 12 }
        return size.height < 740 ? 16 : 22
    }

    // MARK: - Music actions

    /// Speed, the sleep timer and download.
    ///
    /// Music had none of the three while spoken audio had all of them, and there
    /// was never a reason for it: `PlaybackController` applies speed and the
    /// timer to whatever is loaded, and `DownloadManager` takes any resolved
    /// item. The asymmetry was simply where the work had stopped — and it landed
    /// on the player this app opens most.
    ///
    /// One row of small circular controls, not a grid of labelled slabs.
    ///
    /// This was three full-width rounded rectangles in a 2 + 1 arrangement — the
    /// last one orphaned across the bottom — which read as a settings form
    /// stapled under a player, competed with the transport for weight, and cost
    /// roughly 110pt of the height the album cover needed. The apps this one is
    /// measured against all use a single row of small glass buttons here.
    ///
    /// Download keeps a value line under its glyph because it is the only one
    /// that reports progress, and "42 %" is worth reading at a glance.
    ///
    /// One row, or two when one does not fit. At an accessibility text size
    /// the five circles were wider than the screen and the row simply ran off
    /// both edges, speed half gone on one side and AirPlay wholly gone on the
    /// other (seen at accessibility-extra-large on iOS 27, 2026-10-03). The
    /// audiobook player already wrapped; this is the same `ViewThatFits`.
    private var musicControlRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                musicPrimaryControls
                musicSecondaryControls
            }
            VStack(spacing: 12) {
                HStack(spacing: 14) { musicPrimaryControls }
                HStack(spacing: 14) { musicSecondaryControls }
            }
        }
    }

    /// Speed, the sleep timer and download.
    @ViewBuilder
    private var musicPrimaryControls: some View {
        let download = PlayerDownloadState(
            manifest: controller.item.flatMap { downloads.manifest(for: $0.id) }
        )

        Group {
            PlayerAction.icon(
                "gauge.with.dots.needle.50percent",
                label: "Playback speed",
                value: controller.speed == .x1 ? nil : controller.speed.label,
                isActive: controller.speed != .x1,
                accent: sheetAccent
            ) {
                activeSheet = .speed
            }

            PlayerAction.icon(
                "moon",
                label: "Sleep timer",
                value: controller.sleepTimer == nil ? nil : sleepTitle,
                isActive: controller.sleepTimer != nil,
                accent: sheetAccent
            ) {
                activeSheet = .sleep
            }

            PlayerAction.icon(
                download.symbol,
                label: "Download",
                value: download.rowValue,
                isActive: download.isDownloaded,
                accent: sheetAccent
            ) {
                guard let item = controller.item else { return }
                if download.isDownloaded {
                    // A mis-tap here throws away a file the listener may be
                    // offline and relying on, so it asks first — the same rule
                    // the spoken player follows.
                    confirmingRemoveDownload = true
                } else {
                    Task {
                        switch await downloads.download(item) {
                        case .needsPro: activeSheet = .pro
                        default: QuietHaptics.toggle.play()
                        }
                    }
                }
            }
            .accessibilityHint(download.accessibilityHint)
        }
    }

    /// The star and the route picker.
    @ViewBuilder
    private var musicSecondaryControls: some View {
        Group {
            // Only where the server can honour it. `setFavourite` and the star
            // in a Library row have both existed since favourites were built;
            // the player was the one screen that showed neither, so the state
            // was visible everywhere except where you are actually listening.
            if let isFavourite = controller.currentFavourite {
                PlayerAction.icon(
                    isFavourite ? "star.fill" : "star",
                    label: isFavourite ? "Remove from favourites" : "Add to favourites",
                    value: nil,
                    isActive: isFavourite,
                    accent: sheetAccent
                ) {
                    QuietHaptics.toggle.play()
                    Task { await controller.toggleCurrentFavourite() }
                }
            }

            // The app had no way to move audio to a speaker at all.
            PlayerOutputButton(accent: sheetAccent) { activeSheet = .speakers }
        }
    }

    /// Core's (`PlayerDisplay`), which Android's player shows too.
    private var sleepTitle: String {
        PlayerDisplay.sleepTitle(remaining: controller.sleepRemaining, timer: controller.sleepTimer, item: controller.item)
    }

    // MARK: - Pieces

    /// A chevron, not "Done".
    ///
    /// "Done" is the word a form uses when you have finished filling it in, and
    /// the player is not a form — nothing here is being confirmed. Every player
    /// worth comparing this one to collapses on a downward chevron, which also
    /// says which direction the sheet will go.
    /// Go to album, Go to artist (a book's page and author, an episode's
    /// show) and Add to playlist. Hidden when there is nothing to offer.
    @ToolbarContentBuilder
    private var moreButton: some ToolbarContent {
        let destinations = [links.title, links.subtitle].compactMap { $0 }
        if !destinations.isEmpty || offersAddToPlaylist {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    ForEach(Array(destinations.enumerated()), id: \.offset) { _, destination in
                        Button {
                            QuietHaptics.selection.play()
                            router.open(destination)
                        } label: {
                            Label {
                                PlayerTitles.goTo(destination)
                            } icon: {
                                Image(systemName: PlayerTitles.symbol(for: destination))
                            }
                        }
                    }
                    if offersAddToPlaylist {
                        Button {
                            activeSheet = .addToPlaylist
                        } label: {
                            Label(EntryAction.addToPlaylist.title, systemImage: "text.badge.plus")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .semibold))
                        .quietHitTarget()
                }
                .buttonStyle(.plain)
                .foregroundStyle(QuietColours.textSecondary)
                .accessibilityLabel("More")
            }
        }
    }

    @ToolbarContentBuilder
    private var dismissButton: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 15, weight: .semibold))
                    .quietHitTarget()
            }
            .buttonStyle(.plain)
            .foregroundStyle(QuietColours.textSecondary)
            .accessibilityLabel("Close player")
        }
    }

    /// "Playing from" the album, playlist or show the queue came from, in
    /// place of "Now Playing", and a tap opens it: the context Apple Music and
    /// Spotify both give at the top of their players, which this one had none
    /// of. Only when the caller knew the collection, and never for a book,
    /// which is its own origin.
    /// Lyrics, beside the queue: the row under the transport has no room
    /// left for a sixth control on a 375pt phone.
    @ToolbarContentBuilder
    private var lyricsButton: some ToolbarContent {
        if lyrics != nil {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    activeSheet = .lyrics
                } label: {
                    Image(systemName: "quote.bubble")
                        .font(QuietTypography.headline)
                        .quietHitTarget()
                }
                .buttonStyle(.plain)
                .foregroundStyle(QuietColours.textSecondary)
                .accessibilityLabel("Lyrics")
            }
        }
    }

    @ToolbarContentBuilder
    private var originTitle: some ToolbarContent {
        if let origin = controller.origin, origin.id != controller.item?.id {
            ToolbarItem(placement: .principal) {
                Button {
                    router.open(origin)
                } label: {
                    VStack(spacing: 0) {
                        Text("Playing from")
                            .font(QuietTypography.caption)
                            .foregroundStyle(QuietColours.textSecondary)
                        Text(origin.title)
                            .font(QuietTypography.itemTitle)
                            .foregroundStyle(QuietColours.textPrimary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: 220)
                    .frame(minHeight: QuietGlass.minimumHitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Playing from \(origin.title)"))
                .accessibilityHint("Opens it.")
            }
        }
    }

    /// Reaches the queue from both players.
    ///
    /// Spoken audio gets it too, despite the Up Next card being music-only: a
    /// book's queue is rarely interesting, but a run of podcast episodes is, and
    /// there was no way to see or edit either.
    @ToolbarContentBuilder
    private var queueButton: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                activeSheet = .queue
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 15, weight: .semibold))
                    .quietHitTarget()
            }
            .buttonStyle(.plain)
            .foregroundStyle(QuietColours.textSecondary)
            .accessibilityLabel("Queue")
        }
    }

    /// The adapter resolves cover art to a concrete URL when it builds the
    /// `PlaybackItem`, because the player has no route back to the server to
    /// look up an opaque coverArt token.
    private func artwork(for item: PlaybackItem) -> some View {
        QuietArtwork(
            url: resolvedArtwork,
            title: item.title,
            kind: item.kind,
            // No `edge`: `QuietCoverStack` proposes a definite square and the
            // cover takes it. It cannot collapse the way it once did in a
            // plain `VStack`, because the stack never proposes less than its
            // floor.
            pixelEdge: QuietMetrics.Artwork.player,
            cornerRadius: QuietMetrics.Radius.large
        )
        .shadow(color: .black.opacity(0.18), radius: 18, y: 10)
        .accessibilityHidden(true)
    }

    // The inline "Up next" card is gone, and its space went to the album cover.
    //
    // It was a second way into the queue on a screen that already had one — the
    // list button in the toolbar, three inches above it — and it was the worse
    // of the two: three entries, title pinned left and artist pinned right
    // across a ragged gutter that truncated both, no artwork, no way to reorder
    // or remove, and no indication of what was playing. Everything it did,
    // `QueueSheet` does properly.

    /// A wash of the content's accent behind the player, which is what gives the
    /// reference screen its sense of place. Kept subtle: it must not compete
    /// with the cover it sits behind.
    /// The ground, taken from the cover.
    ///
    /// This was a fixed wash per media kind, so every album in the library —
    /// and every book — sat on the same pale blue whatever was on its sleeve.
    /// The hue now comes from the artwork; the *lightness* deliberately does
    /// not, so the text over it has the same contrast on every cover rather
    /// than on most of them. Falls back to exactly what was here before when a
    /// cover has no usable hue, and under Increase Contrast.
    private func ambientBackground(for item: PlaybackItem) -> some View {
        Color.clear.quietArtworkBackground(
            url: resolvedArtwork,
            fallback: QuietAccent(item.kind).colour
        )
    }

    // Cover resolution lives on `ServerStore` now, shared with the mini player.
    // The local switch that was here dropped `.remote` — an unresolved cover
    // token the server can answer — into the same branch as "there is no
    // artwork", so anything arriving with one drew a placeholder forever.

    // `sourceLabel` moved to `PlayerSourceLabel` in `PlayerControls`, so the
    // spoken player can draw the same line. It had this and the other did not,
    // which is the shape most of the difference between the two screens took.

    /// The same control the book player uses. Music used a stock `Slider`, which
    /// meant the two players answered the same gesture differently and only one
    /// of them was comfortable to hit while moving.
    private var scrubber: some View {
        QuietScrubber(
            position: controller.itemTime,
            span: max(controller.duration, 1),
            accent: controller.item.map { accent(for: $0).colour } ?? QuietColours.accent
        ) { target in
            controller.seek(to: target, from: .scrubber)
        }
    }

    /// Sits directly under the scrubber, because that is what it undoes.
    private var seekUndo: some View {
        SeekUndoBar()
            .animation(.easeInOut(duration: 0.2), value: controller.undoableSeek)
    }

    /// Shuffle, previous, play, next, repeat — one row.
    ///
    /// Two things were wrong with the two-row version this replaces.
    ///
    /// **The skip glyphs were the wrong symbols.** `backward.fill` and
    /// `forward.fill` are the *scan* arrows — the ones that mean "rewind", as on
    /// a tape deck. Skipping a track is `backward.end.fill` / `forward.end.fill`,
    /// the arrow with a bar, which is what the spoken player had been using
    /// correctly all along. Readers of this screen decode that difference
    /// instantly and without thinking about it, which is exactly why getting it
    /// wrong is expensive.
    ///
    /// **Shuffle and repeat floated on a row of their own**, unlabelled, grey,
    /// and far enough from the transport to read as decoration. Spotify puts
    /// them at the ends of the transport row, which is where a thumb already
    /// is.
    private var musicTransport: some View {
        HStack(spacing: 0) {
            Button {
                QuietHaptics.toggle.play()
                controller.setShuffled(!controller.isShuffled)
            } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 18, weight: .medium))
                    .quietHitTarget()
            }
            .buttonStyle(.plain)
            .overlay(alignment: .bottom) { activeDot(controller.isShuffled) }
            .foregroundStyle(controller.isShuffled ? sheetAccent : QuietColours.textSecondary)
            .accessibilityLabel("Shuffle")
            .accessibilityValue(controller.isShuffled ? "On" : "Off")

            Spacer(minLength: 8)

            transportButton("backward.end.fill", label: "Previous track") {
                Task { await controller.previous() }
            }

            Spacer(minLength: 8)

            playButton

            Spacer(minLength: 8)

            transportButton("forward.end.fill", label: "Next track") {
                Task { await controller.next() }
            }

            Spacer(minLength: 8)

            Button {
                QuietHaptics.toggle.play()
                controller.repeatMode = nextRepeatMode
            } label: {
                Image(systemName: controller.repeatMode.symbolName)
                    .font(.system(size: 18, weight: .medium))
                    .contentTransition(.symbolEffect(.replace))
                    .quietHitTarget()
            }
            .buttonStyle(.plain)
            .overlay(alignment: .bottom) { activeDot(controller.repeatMode != .off) }
            .foregroundStyle(controller.repeatMode == .off ? QuietColours.textSecondary : sheetAccent)
            .accessibilityLabel("Repeat")
            .accessibilityValue(repeatValue)
        }
    }

    /// A dot under shuffle or repeat while it is on. Colour alone said so
    /// before, the same symbol in the accent or in grey, and repeat's "all"
    /// is the same symbol as its "off": nothing told the two apart for
    /// anyone who cannot tell those two colours apart.
    ///
    /// Over the button, not in its label: inside, it changed what the system
    /// called the button, and it stopped answering to its symbol's name.
    /// VoiceOver already says "On"; this is for the eye, so it takes no taps.
    @ViewBuilder
    private func activeDot(_ isOn: Bool) -> some View {
        if isOn {
            Circle()
                .fill(sheetAccent)
                .frame(width: 4, height: 4)
                .padding(.bottom, 5)
                .transition(.scale.combined(with: .opacity))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// What VoiceOver says the repeat button is set to. It read the enum's
    /// raw value, so it said "off" in English in every language.
    private var repeatValue: String {
        PlayerDisplay.repeatDescription(controller.repeatMode)
    }

    private var nextRepeatMode: RepeatMode {
        PlayerDisplay.nextRepeatMode(after: controller.repeatMode)
    }



    /// The one control on the screen that has to be unmissable.
    ///
    /// It was neutral glass on the accent wash, which in light mode is a white
    /// circle on a very pale blue ground — the *least* contrast on the screen,
    /// given to the most important button on it. The spoken player, meanwhile,
    /// drew a solid dark circle and read correctly. Both now take the kind's
    /// accent as a filled disc, so they agree and so the control is legible in
    /// either appearance.
    private var playButton: some View {
        Button {
            QuietHaptics.toggle.play()
            controller.togglePlayPause()
        } label: {
            ZStack {
                if controller.status == .loading {
                    // A slow server otherwise looks like a dead play button and
                    // gets tapped again, which pauses what had just started —
                    // the same fault the mini player already guards against.
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                } else {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 30, weight: .medium))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .foregroundStyle(.white)
            .frame(width: 72, height: 72)
            .background(sheetAccent, in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.quietPress)
        .shadow(color: sheetAccent.opacity(0.35), radius: 12, y: 5)
        .accessibilityLabel(controller.isPlaying ? "Pause" : "Play")
    }

    private func transportButton(
        _ systemImage: String,
        label: LocalizedStringResource,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            QuietHaptics.toggle.play()
            action()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 24))
                .quietHitTarget()
        }
        .buttonStyle(.plain)
        // Glass transport: semantic colours get the system's vibrancy.
        .foregroundStyle(.primary)
        .accessibilityLabel(Text(label))
    }

    private func accent(for item: PlaybackItem) -> QuietAccent {
        switch item.kind {
        case .music: .music
        case .audiobook: .audiobook
        case .podcast: .podcast
        }
    }

}
