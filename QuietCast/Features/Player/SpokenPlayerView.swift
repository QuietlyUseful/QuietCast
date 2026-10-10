import SwiftUI
import QuietCastCore

/// The audiobook and podcast player.
///
/// Structured around a distinction the reference app gets right and most players
/// miss: **book position and chapter position are different questions.** How far
/// through the book am I, and how long until this chapter ends — the second is
/// what you actually check before deciding whether to keep listening.
///
/// So there are two progress readouts. A thin book-level bar at the top with
/// elapsed, percentage and remaining; and below the artwork a chapter scrubber
/// carrying the chapter name, with its own elapsed and remaining. Only the
/// chapter one is draggable, because that is the scale at which seeking by hand
/// is useful; the book bar is an indicator.
struct SpokenPlayerView: View {
    @Environment(DownloadManager.self) private var downloads
    @Environment(ListeningSettings.self) private var listening
    @Environment(ServerStore.self) private var servers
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

    @State private var bookmarks: [Bookmark] = []
    /// Whether the last attempt to load bookmarks failed, so the list can say
    /// so instead of looking as if there were none.
    @State private var bookmarksFailedToLoad = false
    /// A short line under the scrubber when a bookmark could not be saved or
    /// removed. The app's toast is drawn by the root view, underneath this
    /// sheet, so it cannot be seen from here.
    @State private var bookmarkNotice: String?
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
        .task(id: controller.item?.id) { await loadBookmarks() }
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

    /// Everything under the cover, measured as one piece by `QuietCoverStack`.
    private var controlsStack: some View {
        VStack(spacing: spacing) {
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
                PlayerTitles(item: item, links: PlayerLinks(current: controller.queue.current, item: item))

                PlayerInfoLine(item: item)
            }

            chapterName
            chapterScrubber
            seekUndo
            bookmarkNoticeLine
            bookProgress
            transport
            // Not through CarPlay, where the car sets the volume and the system
            // slider hides itself (`PlaybackController.phoneSetsVolume`).
            if controller.phoneSetsVolume {
                QuietVolumeSlider(tint: accent.colour)
            }
            controlRow
        }
    }

    // MARK: - Book level

    /// The whole-book position, as one quiet line under the chapter scrubber.
    ///
    /// This was the loudest thing on the screen: a bar, then elapsed, then
    /// **"58.7%"** in accent colour, then remaining — three readouts across the
    /// full width, with the colour drawn to the least actionable of them. How far
    /// through the book you are is context, not a control; how long is left in
    /// the chapter is the thing people check, and that is now the line above.
    ///
    /// No bar of its own any more, either. The chapter scrubber immediately
    /// above already reads as a progress bar, and having two — a draggable
    /// one for the chapter and a plain, static one for the book right under
    /// it — read as one control that had stopped working rather than two
    /// answering different questions. The words already say which is which.
    private var bookProgress: some View {
        HStack(spacing: 6) {
            Text("\(Int(saturating: controller.progress * 100))% through")
            Text("·")
            Text("\(Timecode.long(max(0, controller.duration - controller.itemTime))) left")
        }
        .font(QuietTypography.caption)
        .foregroundStyle(QuietColours.textSecondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Book progress")
        .accessibilityValue(
            String(localized: "\(Int(saturating: controller.progress * 100)) percent through, \(Timecode.long(max(0, controller.duration - controller.itemTime))) remaining")
        )
    }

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

    /// The chapter name, as its own line.
    ///
    /// It used to be printed *inside* the scrubber track, which made a draggable
    /// control look like a button with a caption — and at an accessibility text
    /// size the name overflowed the track at both ends and collided with the
    /// fill. It sits on the glass chip the music player uses for the same job.
    @ViewBuilder
    private var chapterName: some View {
        if let title = chapterRange.title {
            Text(title)
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .quietGlassControl(interactive: false)
        }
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

        // No `label:` — the chapter name is its own line above. This is now the
        // identical control the music player draws, thumb and all.
        return QuietScrubber(
            position: withinChapter,
            span: span,
            accent: accent.colour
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

            // The same button the music player draws: the kind's accent as a
            // filled disc, white glyph, 72pt. It was a black-on-background disc
            // at 78pt here and neutral glass over there, so the single most
            // important control on each screen looked like two different
            // controls — and the music one had almost no contrast at all.
            Button {
                QuietHaptics.toggle.play()
                controller.togglePlayPause()
            } label: {
                ZStack {
                    if controller.status == .loading {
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
                .background(accent.colour, in: Circle())
                .contentShape(Circle())
            }
            .buttonStyle(.quietPress)
            .shadow(color: accent.colour.opacity(0.35), radius: 12, y: 5)
            .accessibilityLabel(controller.isPlaying ? "Pause" : "Play")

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

    /// One row of small circular controls — the same row the music player has.
    ///
    /// This was **seven** identical full-width white slabs in a 2 × 3 grid plus a
    /// full-width download: a settings form stapled under a player, competing
    /// with the transport for weight and pushing the cover into the middle of the
    /// screen. Music now uses a single row of glass circles, and there was never
    /// a reason for the two to differ.
    ///
    /// `ViewThatFits` rather than a fixed count: a book carries two controls a
    /// podcast does not, and at an accessibility text size nothing fits in one
    /// row. It tries one row, then two, rather than truncating or clipping.
    private var controlRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { controls }
            VStack(spacing: 10) {
                HStack(spacing: 10) { primaryControls }
                HStack(spacing: 10) { secondaryControls }
            }
        }
    }

    @ViewBuilder
    private var controls: some View {
        primaryControls
        secondaryControls
    }

    @ViewBuilder
    private var primaryControls: some View {
        PlayerAction.icon(
            "list.bullet",
            label: chaptersTitle,
            isActive: false,
            accent: accent.colour
        ) {
            activeSheet = .chapters
        }
        .disabled(controller.item?.chapters.isEmpty ?? true)

        PlayerAction.icon(
            "gauge.with.dots.needle.50percent",
            label: "Playback speed",
            value: controller.speed == .x1 ? nil : controller.speed.label,
            isActive: controller.speed != .x1,
            accent: accent.colour
        ) {
            activeSheet = .speed
        }

        PlayerAction.icon(
            "moon",
            label: "Sleep timer",
            value: controller.sleepTimer == nil ? nil : sleepTitle,
            isActive: controller.sleepTimer != nil,
            accent: accent.colour
        ) {
            activeSheet = .sleep
        }
    }

    @ViewBuilder
    private var secondaryControls: some View {
        // Bookmarking stays one tap. It is the action an audiobook listener
        // reaches for most, and Apple Books keeps it at the top level too.
        if supportsBookmarks {
            PlayerAction.icon(
                bookmarks.isEmpty ? "bookmark" : "bookmark.fill",
                label: "Bookmark",
                value: bookmarks.isEmpty ? nil : "\(bookmarks.count)",
                isActive: !bookmarks.isEmpty,
                accent: accent.colour
            ) {
                addBookmark()
            }
            // The list, without a second control for it. A button that existed
            // only to say "No bookmarks" is gone; the ones that exist are behind
            // a long press on the button that makes them.
            .contextMenu {
                if !bookmarks.isEmpty {
                    Button {
                        activeSheet = .bookmarks
                    } label: {
                        Label("\(bookmarks.count) bookmarks", systemImage: "bookmark.fill")
                    }
                }
                Button {
                    QuietHaptics.toggle.play()
                    controller.markFinished(!isFinished)
                } label: {
                    Label(
                        isFinished ? "Mark unplayed" : "Mark played",
                        systemImage: isFinished ? "arrow.counterclockwise.circle" : "checkmark.circle"
                    )
                }
            }
        } else {
            // A podcast has no bookmarks, so "played" takes the slot rather than
            // leaving a gap where a control used to be.
            PlayerAction.icon(
                isFinished ? "arrow.counterclockwise.circle" : "checkmark.circle",
                label: isFinished ? "Mark unplayed" : "Mark played",
                isActive: isFinished,
                accent: accent.colour
            ) {
                QuietHaptics.toggle.play()
                controller.markFinished(!isFinished)
            }
        }

        PlayerAction.icon(
            download.symbol,
            label: "Download",
            value: download.rowValue,
            isActive: isDownloaded,
            accent: accent.colour
        ) {
            guard let item = controller.item else { return }
            if isDownloaded {
                // Was a one-tap delete behind a button reading "Downloaded",
                // which describes a state rather than what the tap does. A
                // mis-tap here throws away a file the user may be offline and
                // relying on.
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

        // Output routing, which neither player had. A book is the thing most
        // likely to be moved to a speaker at the end of a walk.
        QuietRoutePicker.control(tint: QuietColours.textPrimary)
            .quietGlassControl(in: Circle())
    }

    /// Says when there are none, rather than leaving a disabled button with no
    /// explanation for why it will not open.
    private var chaptersTitle: LocalizedStringResource {
        (controller.item?.chapters.isEmpty ?? true) ? "No chapters" : "Chapters"
    }

    /// Within a few seconds of the end counts as played, matching how the
    /// progress store decides the same thing.
    private var isFinished: Bool {
        controller.duration > 0 && controller.itemTime >= controller.duration - 5
    }

    /// Shared with the music player, so the two cannot come to disagree about
    /// what a part-finished download is called.
    private var download: PlayerDownloadState {
        PlayerDownloadState(manifest: controller.item.flatMap { downloads.manifest(for: $0.id) })
    }

    private var isDownloaded: Bool { download.isDownloaded }

    private var sleepTitle: String {
        if let remaining = controller.sleepRemaining {
            return Timecode.short(remaining)
        }
        if let timer = controller.sleepTimer {
            return SleepTimerSheet.label(for: timer, kind: controller.item?.kind)
        }
        return String(localized: "Timer")
    }


    // MARK: - Sheets

    // MARK: - Bookmarks

    /// Bookmarks belong to a whole Audiobookshelf item, and a podcast episode is
    /// not one — it is a track inside the show, which is what the item actually
    /// is. Offering the button there would save marks that then appeared in
    /// every other episode of the same show. See `AudiobookshelfServer.bookmarks`.
    private var supportsBookmarks: Bool {
        guard controller.item?.id.subID == nil else { return false }
        return servers.connection(kind: .audiobookshelf)?.capabilities?.supportsBookmarks ?? false
    }

    private func server() -> (any MediaServer)? {
        controller.item.flatMap { servers.server(providing: $0.id.kind) }
    }

    private func loadBookmarks() async {
        guard supportsBookmarks, let item = controller.item, let server = server() else {
            bookmarks = []
            bookmarksFailedToLoad = supportsBookmarks && controller.item != nil
            return
        }
        do {
            bookmarks = try await server.bookmarks(for: item.id)
            bookmarksFailedToLoad = false
        } catch {
            // Kept as they were rather than blanked: an empty list after a
            // failed request reads as "you have no bookmarks", which is false.
            bookmarksFailedToLoad = true
        }
    }

    /// Says briefly that a bookmark change did not reach the server.
    private func noteBookmarkFailure(_ message: String) {
        QuietHaptics.failure.play()
        bookmarkNoticeTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) { bookmarkNotice = message }
        bookmarkNoticeTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) { bookmarkNotice = nil }
        }
    }

    @ViewBuilder
    private var bookmarkNoticeLine: some View {
        if let bookmarkNotice {
            Label(bookmarkNotice, systemImage: "exclamationmark.circle.fill")
                .font(QuietTypography.caption.weight(.semibold))
                .foregroundStyle(QuietColours.textSecondary)
                .transition(.opacity)
                .accessibilityAddTraits(.isStaticText)
        }
    }

    /// Names the bookmark after where it is, because the alternative is prompting
    /// for a title at the exact moment the listener wanted to keep listening.
    /// It can be renamed on the server; here, speed matters more.
    private func addBookmark() {
        guard let item = controller.item, let server = server() else { return }
        let time = controller.itemTime
        let title = controller.currentChapter?.title ?? Timecode.short(time)
        Task {
            // The success haptic played before the request was even sent, so
            // a bookmark the server refused was announced as saved.
            do {
                _ = try await server.addBookmark(item.id, at: time, title: title)
                QuietHaptics.success.play()
            } catch {
                noteBookmarkFailure(String(localized: "Couldn't save the bookmark"))
            }
            await loadBookmarks()
        }
    }

    private func removeBookmark(_ bookmark: Bookmark) {
        guard let server = server() else { return }
        Task {
            do {
                try await server.removeBookmark(bookmark.itemID, at: bookmark.time)
                QuietHaptics.removal.play()
            } catch {
                noteBookmarkFailure(String(localized: "Couldn't remove the bookmark"))
            }
            await loadBookmarks()
        }
    }

    private var bookmarkList: some View {
        NavigationStack {
            List {
                if bookmarks.isEmpty {
                    // A blank sheet used to stand for both of these, and they
                    // want different things from the listener.
                    if bookmarksFailedToLoad {
                        ContentUnavailableView {
                            Label("Couldn't load bookmarks", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text("Your server didn't answer.")
                        } actions: {
                            Button("Try again") { Task { await loadBookmarks() } }
                                .buttonStyle(.glassProminent)
                        }
                        .listRowBackground(Color.clear)
                    } else {
                        ContentUnavailableView {
                            Label("No bookmarks yet", systemImage: "bookmark")
                        } description: {
                            Text("Tap Bookmark in the player to mark where you are.")
                        }
                        .listRowBackground(Color.clear)
                    }
                }
                ForEach(bookmarks) { bookmark in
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
                        removeBookmark(bookmarks[offset])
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

