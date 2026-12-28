import SwiftUI
import QuietCastCore

/// The audiobook and podcast player.
///
/// Structured around a distinction the reference app gets right and most players
/// miss: **book position and chapter position are different questions.** How far
/// through the book am I, and how long until this chapter ends — the second is
/// what you actually check before deciding whether to keep listening.
///
/// So there are two readouts, on one control. The scrubber spans the chapter,
/// with its own elapsed and remaining, because that is the scale at which
/// seeking by hand is useful; and between its two times is the book's own
/// place, "30% · 5h 10m left", which is context and not a control.
///
/// The same five bands under the cover as the music player (1.4, the quiet
/// player): titles, one line of status, the scrubber, the transport, and at
/// most four actions, the last of them More.
struct SpokenPlayerView: View {
    @Environment(DownloadManager.self) private var downloads
    @Environment(ListeningSettings.self) private var listening
    @Environment(ServerStore.self) private var servers
    @Environment(ProgressCoordinator.self) private var progress
    @Environment(\.dynamicTypeSize) private var typeSize
    let controller: PlaybackController
    var artworkURL: URL?
    /// The height to fit within and the gap between rows, both supplied by
    /// the player so the two screens are laid out by the same rule. See
    /// `QuietCoverStack`.
    var fitting: CGFloat
    var spacing: CGFloat = 22

    @State private var scrubPosition: Double?
    @State private var confirmingRemoveDownload = false
    /// One sheet selection rather than three booleans.
    ///
    /// Chaining several `.sheet(isPresented:)` onto the same view silently keeps
    /// only one of them, which is why Chapters, Speed and the sleep timer all
    /// appeared to do nothing.
    @State private var activeSheet: PlayerSheet?

    /// Core's (`PlayerBookmarks`), which Android's player keeps too.
    @State private var marks = PlayerBookmarks(services: AppServices.shared)
    /// A short line under the scrubber when a bookmark was made, or could not
    /// be saved or removed. The app's toast is drawn by the root view,
    /// underneath this sheet, so it cannot be seen from here.
    @State private var bookmarkNotice: String?
    @State private var bookmarkNoticeIsFailure = false
    @State private var bookmarkNoticeTask: Task<Void, Never>?

    private enum PlayerSheet: String, Identifiable {
        case chapters, speed, sleep, bookmarks, pro
        var id: String { rawValue }
    }

    private var accent: QuietAccent {
        controller.item.map { QuietAccent($0.kind) } ?? .audiobook
    }

    /// The same shape as the music player, in the same order.
    ///
    /// It used to open on a thin bar and three timecodes, put the cover in the
    /// *middle* of the screen, and finish with seven identical white slabs — so
    /// the two players read as different apps depending on what you happened to
    /// tap. Cover first, then what it is, then where it is coming from, then the
    /// controls: the same rhythm on both, with only the parts a book genuinely
    /// needs differing.
    var body: some View {
        QuietCoverStack(fitting: fitting, spacing: spacing) {
            artwork
            controlsStack
        }
        // On the body, not on the control row. These were attached to the old
        // action grid, which no longer exists as one view.
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .chapters: chapterList
            case .speed:
                PlaybackSpeedSheet(controller: controller, accent: accent.colour) {
                    activeSheet = nil
                }
            case .sleep:
                SleepTimerSheet(controller: controller, accent: accent.colour) {
                    activeSheet = nil
                }
            case .bookmarks: bookmarkList
            case .pro: ProSheet(reason: .downloads)
            }
        }
        .task(id: controller.item?.id) { await marks.load() }
        .confirmsRemovingDownload(isPresented: $confirmingRemoveDownload, of: controller)
    }

    /// Everything under the cover, measured as one piece by `QuietCoverStack`.
    private var controlsStack: some View {
        PlayerBandStack(spacing: spacing, budget: PlayerBandStack.budget(fitting: fitting, spacing: spacing)) {
            if let item = controller.item {
                // Book titles are the longest in the app — a subtitle and a
                // series name are routine. See the note in `PlayerView`: this
                // layout is height-constrained and a wrapping title takes its
                // space from the cover.
                // Each title is given `QuietMarquee`'s own `maxWidth`
                // directly, matching the 24pt horizontal padding `PlayerView`
                // wraps this screen in — see the parameter's own doc comment.
                // This `VStack` has no sibling competing with it for width
                // the way `MiniPlayerBar`'s row does, so nothing here was
                // ever losing that negotiation the way the mini player's
                // cover and buttons were — but it is the same title, the
                // same risk if it is ever moved into a row that does have
                // siblings, and one mechanism used everywhere is safer than
                // trusting each call site to remember why.
                PlayerTitles(item: item, links: links)
                    .playerBand("player.titles")

                // The chapter's name is here, as words. It was a glass chip
                // on a row of its own: content drawn as a control.
                PlayerInfoLine(item: item, chapter: chapterRange.title)
                    .playerBand("player.status")
            }

            VStack(spacing: QuietMetrics.Spacing.row) {
                chapterScrubber
                seekUndo
                bookmarkNoticeLine
            }
            .playerBand("player.scrubber")

            transport
                .playerBand("player.transport")

            // The volume slider that was here is in the Output sheet, and
            // Output is in the bar (`PlayerView.outputButton`).
            PlayerActionsBand(
                controller: controller,
                actions: actions,
                accent: accent.colour,
                download: download,
                isFinished: isFinished,
                bookmarkCount: marks.bookmarks.count,
                links: links,
                perform: perform
            )
        }
    }

    private var links: PlayerLinks { PlayerLinks(current: controller.queue.current, item: controller.item) }

    private var artwork: some View {
        QuietArtwork(
            url: artworkURL,
            title: controller.item?.title ?? "",
            kind: controller.item?.kind,
            // No `edge`: `QuietCoverStack` proposes a definite square, never
            // less than its floor, and the cover takes it.
            pixelEdge: QuietMetrics.Artwork.player,
            cornerRadius: QuietMetrics.Radius.large
        )
        .shadow(color: .black.opacity(0.28), radius: 22, y: 12)
        .accessibilityHidden(true)
    }

    // MARK: - Chapter level

    /// The window the scrubber works within: the current chapter, or the whole
    /// item when there are none.
    ///
    /// `PlaybackItem.scrubWindow`, the same answer the lock screen, the car
    /// and the Watch are given.
    private var chapterRange: (start: TimeInterval, end: TimeInterval, title: String?) {
        guard let window = controller.item?.scrubWindow(at: controller.itemTime, duration: controller.duration) else {
            return (0, max(controller.duration, 1), nil)
        }
        return (window.start, max(window.end, window.start + 1), window.chapter?.title)
    }

    /// The chapter scrubber, now the shared `QuietScrubber` — the same control
    /// the music player uses, rather than a second one that behaved differently
    /// under the finger.
    private var chapterScrubber: some View {
        let range = chapterRange
        let span = max(range.end - range.start, 1)
        let withinChapter = min(max(0, controller.itemTime - range.start), span)
        // The book's own place, only while the scrubber spans a chapter.
        // Over a whole item the two said one thing twice: "100% through ·
        // 0:00:00 left" under "-0:00" (H5).
        let window = controller.item?.scrubWindow(at: controller.itemTime, duration: controller.duration)
        let showsBook = PlayerDisplay.showsBookProgress(window: window)

        // No `label:` — the chapter name is on the status line above. This is
        // the identical control the music player draws, thumb and all.
        return QuietScrubber(
            position: withinChapter,
            span: span,
            accent: accent.colour,
            // The words are Core's (`PlayerDisplay`).
            detail: showsBook
                ? PlayerDisplay.bookProgressShort(progress: controller.progress, itemTime: controller.itemTime, duration: controller.duration)
                : nil,
            detailLabel: Text("Book progress"),
            detailValue: PlayerDisplay.progressDescription(
                progress: controller.progress, itemTime: controller.itemTime, duration: controller.duration
            )
        ) { target in
            controller.seek(to: range.start + target, from: .scrubber)
        }
    }

    /// Sits directly under the scrubber, because that is what it undoes.
    private var seekUndo: some View {
        SeekUndoBar()
            .animation(.easeInOut(duration: 0.2), value: controller.undoableSeek)
    }

    // MARK: - Transport

    private var transport: some View {
        HStack(spacing: 20) {
            iconButton("backward.end.fill", label: "Previous chapter", size: 20) {
                controller.skipToPreviousChapter()
            }
            .disabled(controller.item?.chapters.isEmpty ?? true)

            // Reads the listener's interval instead of a hard-coded 10. The
            // setting existed and drove nothing these buttons did.
            iconButton(
                ListeningSettings.backSymbol(listening.skipBackSeconds),
                label: "Skip back \(Int(listening.skipBackSeconds)) seconds",
                size: 28
            ) {
                controller.skip(by: -listening.skipBackSeconds)
            }

            // The same button the music player draws (`PlayerPlayButton`).
            PlayerPlayButton(controller: controller, accent: accent.colour)

            iconButton(
                ListeningSettings.forwardSymbol(listening.skipForwardSeconds),
                label: "Skip forward \(Int(listening.skipForwardSeconds)) seconds",
                size: 28
            ) {
                controller.skip(by: listening.skipForwardSeconds)
            }

            iconButton("forward.end.fill", label: "Next chapter", size: 20) {
                controller.skipToNextChapter()
            }
            .disabled(controller.item?.chapters.isEmpty ?? true)
        }
    }

    private func iconButton(
        _ symbol: String,
        label: LocalizedStringResource,
        size: CGFloat,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            QuietHaptics.toggle.play()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .regular))
                .quietHitTarget()
        }
        .buttonStyle(.quietPress)
        .foregroundStyle(QuietColours.textPrimary)
        .accessibilityLabel(Text(label))
    }

    // MARK: - Actions

    /// What is under the transport and what is behind More: Core's answer
    /// (`PlayerActions`), from what this book or episode has and what its
    /// server keeps.
    private var actions: PlayerActions {
        PlayerActions(
            kind: controller.item?.kind ?? .audiobook,
            storesFavourites: false,
            hasChapters: !(controller.item?.chapters.isEmpty ?? true),
            offersBookmarks: supportsBookmarks,
            hasLyrics: false,
            offersAddToPlaylist: false
        )
    }

    /// What each of this player's actions does, from the row or from More's
    /// menu.
    private func perform(_ action: PlayerActions.Action) {
        switch action {
        case .chapters: activeSheet = .chapters
        case .speed: activeSheet = .speed
        case .sleep: activeSheet = .sleep
        case .download:
            download.act(
                on: controller.item,
                in: downloads,
                confirmRemoval: { confirmingRemoveDownload = true },
                needsPro: { activeSheet = .pro }
            )
        case .addBookmark: addBookmark()
        // **The list had no visible way to it.** It was behind a long press
        // on the button that makes a bookmark, with Mark played: a gesture
        // nothing on the screen suggested.
        case .bookmarks: activeSheet = .bookmarks
        case .markPlayed:
            QuietHaptics.toggle.play()
            controller.markFinished(!isFinished)
        case .favourite, .addToPlaylist, .lyrics, .more:
            // A song's, in `PlayerView`.
            break
        }
    }

    /// Near enough the end counts as played **by the server's own rule**,
    /// asked of the progress coordinator. This was a hard-coded five seconds
    /// while the store used the server's (ten by default), so between the two
    /// the button offered "Mark played" for a book already finished.
    private var isFinished: Bool {
        guard let item = controller.item else { return false }
        return progress.isFinished(item.id, position: controller.itemTime, duration: controller.duration)
    }

    /// Shared with the music player, so the two cannot come to disagree about
    /// what a part-finished download is called.
    private var download: PlayerDownloadState {
        PlayerDownloadState(manifest: controller.item.flatMap { downloads.manifest(for: $0.id) })
    }


    // MARK: - Sheets

    // MARK: - Bookmarks

    private var supportsBookmarks: Bool { marks.isOffered }

    /// Says briefly what became of a bookmark: made, or not saved.
    private func noteBookmark(_ message: String, isFailure: Bool) {
        bookmarkNoticeTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            bookmarkNoticeIsFailure = isFailure
            bookmarkNotice = message
        }
        bookmarkNoticeTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) { bookmarkNotice = nil }
        }
    }

    private func noteBookmarkFailure(_ message: String) {
        QuietHaptics.failure.play()
        noteBookmark(message, isFailure: true)
    }

    @ViewBuilder
    private var bookmarkNoticeLine: some View {
        if let bookmarkNotice {
            Label(bookmarkNotice, systemImage: bookmarkNoticeIsFailure ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                .font(QuietTypography.caption.weight(.semibold))
                .foregroundStyle(QuietColours.textSecondary)
                .transition(.opacity)
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("player.bookmarkNotice")
        }
    }

    private func addBookmark() {
        Task {
            if let failure = await marks.add() {
                noteBookmarkFailure(failure)
            } else {
                QuietHaptics.success.play()
                // Said, since the button that showed it filled is now an
                // item in a menu that has closed.
                noteBookmark(String(localized: "Bookmark added"), isFailure: false)
            }
        }
    }

    private func removeBookmark(_ bookmark: Bookmark) {
        Task {
            if let failure = await marks.remove(bookmark) {
                noteBookmarkFailure(failure)
            } else {
                QuietHaptics.removal.play()
            }
        }
    }

    private var bookmarkList: some View {
        NavigationStack {
            List {
                if marks.bookmarks.isEmpty {
                    // A blank sheet used to stand for both of these, and they
                    // want different things from the listener.
                    if marks.failedToLoad {
                        ContentUnavailableView {
                            Label("Couldn't load bookmarks", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text("Your server didn't answer.")
                        } actions: {
                            Button("Try again") { Task { await marks.load() } }
                                .quietEmptyStateAction()
                        }
                        .listRowBackground(Color.clear)
                    } else {
                        ContentUnavailableView {
                            Label("No bookmarks yet", systemImage: "bookmark")
                        } description: {
                            Text("Choose Add bookmark under More in the player to mark where you are.")
                        }
                        .listRowBackground(Color.clear)
                    }
                }
                ForEach(marks.bookmarks) { bookmark in
                    Button {
                        controller.seek(to: bookmark.time)
                        activeSheet = nil
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(bookmark.title)
                                    .foregroundStyle(QuietColours.textPrimary)
                                Text(Timecode.long(bookmark.time))
                                    .font(QuietTypography.timecode)
                                    .foregroundStyle(QuietColours.textSecondary)
                            }
                            Spacer()
                        }
                        .quietTappableRow()
                    }
                    .buttonStyle(.plain)
                }
                .onDelete { offsets in
                    for offset in offsets {
                        removeBookmark(marks.bookmarks[offset])
                    }
                }
            }
            .quietSheetGround()
            .navigationTitle("Bookmarks")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }

    private var chapterList: some View {
        NavigationStack {
            List(controller.item?.chapters ?? []) { chapter in
                Button {
                    controller.seek(to: chapter.start)
                    activeSheet = nil
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(chapter.title)
                                .foregroundStyle(QuietColours.textPrimary)
                            Text(Timecode.long(chapter.start))
                                .font(QuietTypography.timecode)
                                .foregroundStyle(QuietColours.textSecondary)
                        }
                        Spacer()
                        if chapter.contains(controller.itemTime) {
                            Image(systemName: "speaker.wave.2.fill")
                                .foregroundStyle(accent.colour)
                                .accessibilityLabel("Playing")
                        }
                    }
                    .quietTappableRow()
                }
                .buttonStyle(.plain)
            }
            .quietSheetGround()
            .navigationTitle("Chapters")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }

}

