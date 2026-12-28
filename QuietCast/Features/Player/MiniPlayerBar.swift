import SwiftUI
import QuietCastCore

/// The mini player, in the iOS 26 tab view's bottom accessory slot.
///
/// This is the most-seen control in the app: it is on screen for every minute of
/// listening, on all three tabs. It had one gesture — tap — and reported almost
/// nothing.
///
/// What it does now, and why each earns its place:
///
/// - **Swipe left or right to change track.** The gesture Apple Music and
///   Spotify both use, and the fastest way to skip without opening anything.
///   Suppressed for spoken audio, where "next" means the next book and nobody
///   swipes for that by accident on purpose.
/// - **Swipe up to open the player.** Tap still works; the swipe is what people
///   coming from either heavyweight will try first.
/// - **A hairline progress line along the bottom edge**, rather than a
///   `ProgressView` taking a row of its own. It reads as part of the bar's edge
///   and survives the inline placement, where there is no room for a row.
/// - **A buffering state.** `status == .loading` was invisible, so a slow server
///   looked like a dead play button and got tapped again.
/// - **A long-press menu** for speed, sleep and download, so the three things
///   people adjust mid-listen do not require opening the full player.
///
/// The system gives this view two placements. `.inline` is the narrow one shared
/// with the tab bar: it keeps the artwork, at a smaller size, and drops the
/// subtitle and the secondary transport buttons instead. The cover is what makes
/// the bar recognisable at a glance, so it is the last thing to go rather than
/// the first.
struct MiniPlayerBar: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @Environment(DownloadManager.self) private var downloads
    @Environment(ServerStore.self) private var servers
    /// Optional, so a bar rendered on its own (a snapshot test) needs no
    /// router to exist. It is only asked for when a download wants the paywall.
    @Environment(AppRouter.self) private var router: AppRouter?
    let controller: PlaybackController
    var openPlayer: () -> Void

    @State private var horizontalDrag: CGFloat = 0
    /// Resolved rather than read straight off the item, so a `.remote` cover
    /// token is asked about rather than silently dropped.
    @State private var resolvedArtwork: URL?

    private var isInline: Bool { placement == .inline }

    var body: some View {
        if let item = controller.item {
            content(for: item)
                .contentShape(Rectangle())
                .offset(x: horizontalDrag)
                .gesture(swipeGesture(for: item))
                .onTapGesture {
                    QuietHaptics.selection.play()
                    openPlayer()
                }
                .contextMenu { menu(for: item) }
                .task(id: item.id) {
                    resolvedArtwork = await servers.artworkURL(for: item, size: 120)
                }
                // A track ending and the next beginning is the most common
                // unprompted change on screen, and the text simply swapped.
                .animation(.easeInOut(duration: 0.25), value: item.id)
                .animation(.interactiveSpring(response: 0.3), value: horizontalDrag)
                // `children: .combine` used to be here, and it was quietly the
                // worst accessibility bug in the app: combining merges every
                // descendant into one element and **discards their actions**,
                // so play/pause and skip-back — on the control that is on
                // screen for every minute of listening — were unreachable to
                // VoiceOver entirely. The single merged element's only action
                // was "open the player".
                //
                // `.contain` keeps the children addressable. The custom actions
                // are then a convenience on top: they put play/pause and skip
                // in the rotor, so someone can use them without hunting for the
                // buttons inside the bar.
                .accessibilityElement(children: .contain)
                .accessibilityLabel(accessibilityLabel(for: item))
                .accessibilityAction(named: controller.isPlaying ? "Pause" : "Play") {
                    controller.togglePlayPause()
                }
                .accessibilityAction(named: "Open player") { openPlayer() }
                // The swipe-down dismiss has no other accessible equivalent
                // — VoiceOver users get a gesture nobody using it would
                // otherwise be able to reach at all, same reasoning as the
                // two actions above it.
                .accessibilityAction(named: "Stop playing") { controller.dismiss() }
                // For tests: where the glass over the content begins.
                .accessibilityIdentifier("miniPlayer")
                // For the toast, which is drawn above this while it is above
                // the tab bar (`AppRouter.miniPlayerTop`).
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { top in
                    router?.miniPlayerTop = isInline ? nil : top
                }
                .onChange(of: isInline) { _, inline in
                    if inline { router?.miniPlayerTop = nil }
                }
                .onDisappear { router?.miniPlayerTop = nil }
        }
    }

    // MARK: - Layout

    private func content(for item: PlaybackItem) -> some View {
        HStack(spacing: isInline ? 8 : QuietMetrics.Spacing.row) {
            // Artwork in **both** placements.
            //
            // The inline layout used to drop it, on the theory that the narrow
            // slot beside the tab bar had no room. What that actually produced
            // was a bare line of text sitting next to the Home tab's icon, with
            // nothing to say it was a player at all — the cover is the one thing
            // that makes this bar glanceable, and it is the first thing that
            // should survive a squeeze rather than the first to go. It shrinks
            // instead.
            //
            // The roomier placement was drawing it at `Self.controlSize` (18pt)
            // — the *button glyph's* size, not an artwork size, and smaller
            // than what the squeezed inline placement gets. At 18pt, rounded
            // and against a dark background, it read as no cover at all. A
            // compact-row size the rest of the app already uses for the same
            // job (the queue) reads as a cover again.
            QuietArtwork(
                url: resolvedArtwork,
                title: item.title,
                kind: item.kind,
                edge: isInline ? 24 : QuietMetrics.Artwork.queueRow,
                cornerRadius: QuietMetrics.Radius.small
            )

            VStack(alignment: .leading, spacing: 1) {
                // **Plain text that truncates, not a marquee.** The scrolling
                // title had to report its full natural width to scroll, so
                // this bar had to guess the room left beside the cover and
                // the buttons, and the guess was made on iOS 26. iOS 27 draws
                // the inline capsule narrower: the title overflowed, pushed
                // the cover off the leading edge and the pause button off the
                // trailing one, and a long title sat blank through its settle
                // delay before crawling past with every artist in tow (device
                // screenshot, 2026-09-26). A `Text` with a line limit is
                // flexible, so the row can never starve its siblings whatever
                // width the system gives it. The whole title is one tap away
                // on the full player, which still scrolls.
                //
                // `QuietColours.textPrimary`, not `.primary`: the semantic
                // colour resolved light over the light page on a real device,
                // and the title disappeared.
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(QuietColours.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .contentTransition(.opacity)

                // In both placements now. The album (or chapter) is what
                // tells two tracks with the same name apart, and the inline
                // capsule has the height for a second, smaller line.
                // Why it stopped, while it has: the play button beside it
                // tries again (§3.99).
                if let detail = controller.status.failureReason ?? subtitle(for: item) {
                    // Three quarters of the title's colour, not the page's
                    // secondary grey. That grey is measured against the
                    // page's ground; this line sits on glass over whatever
                    // has scrolled under it, and over a bright or busy cover
                    // it thinned to nearly nothing (2026-12-27).
                    Text(detail)
                        .font(isInline ? .caption2 : QuietTypography.caption)
                        .foregroundStyle(QuietColours.textPrimary.opacity(0.76))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .contentTransition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // **The bar's height is the system's, not this view's.** The
            // accessory capsule does not grow with the text, so at an
            // accessibility text size the title rose out of the top of it and
            // the second line fell out of the bottom (seen at
            // accessibility-extra-large on iOS 27, 2026-10-03). The text stops
            // at the largest standard size, as the system's own tab bar labels
            // do; the full player, one tap away, has room for every size.
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)

            Spacer(minLength: 8)

            // Spoken audio gets a skip-back, which is the control people
            // actually reach for mid-sentence.
            if !isInline, item.kind.isSpokenWord {
                transportButton(
                    ListeningSettings.backSymbol(skipBack),
                    label: "Skip back \(Int(skipBack)) seconds"
                ) {
                    controller.skip(by: -skipBack)
                }
            }

            playButton

            // Music gets a visible skip-forward.
            //
            // It had none: track skip existed only as a horizontal swipe, a
            // gesture with no affordance whatsoever, so the mini player offered
            // exactly one button where Apple Music and Spotify both offer two.
            // The swipe stays — it is faster once you know it — but it is no
            // longer the only way.
            if !isInline, canSwipeTracks(item) {
                transportButton("forward.end.fill", label: "Next track") {
                    Task { await controller.next() }
                }
            }
        }
        .padding(.horizontal, QuietMetrics.Spacing.row)
        .padding(.top, 2)
        // The progress line is an overlay, not a row in this `VStack` — its
        // position is fixed relative to the bar's own bottom edge regardless
        // of how tall the content beside it is. When the bar's overall height
        // came down to fit the system's glass capsule, this padding came down
        // with it symmetrically, and stopped being enough room for a
        // two-line title/subtitle stack to clear the line sitting under it —
        // the subtitle and the line were drawn on top of each other. Only the
        // bottom edge needs the extra clearance; the top has nothing under it
        // to collide with.
        .padding(.bottom, 7)
        .overlay(alignment: .bottom) { progressLine(for: item) }
        // A little of the page's own ground in the glass, for the same
        // reason: the capsule is the system's and clear, and the words in it
        // have to be read over album covers. Behind the content, where the
        // capsule clips it.
        .background { QuietColours.surface.opacity(0.42).padding(-40) }
    }

    /// A hairline of progress along the foot of the bar. Deliberately not a
    /// `ProgressView`: that wanted a row of its own, which the inline placement
    /// has no room for, so progress simply vanished at the size where the bar is
    /// all you can see.
    ///
    /// It was invisible in every screenshot taken of it, for two compounding
    /// reasons. The accessory is clipped to a **capsule**, and a full-width
    /// rectangle pinned to the bottom edge of a capsule survives only as the
    /// narrow chord across the very bottom of the curve — so most of the line
    /// was being cut away by the shape around it. What was left was drawn in
    /// `separator` at 40 % over glass, which is close to nothing.
    ///
    /// Inset horizontally so it sits inside the curve rather than under it,
    /// lifted clear of the edge, and given a track with enough weight to read.
    @ViewBuilder
    private func progressLine(for item: PlaybackItem) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(QuietColours.textPrimary.opacity(0.14))
                Capsule()
                    .fill(accent(for: item).colour)
                    .frame(width: proxy.size.width * min(max(controller.progress, 0), 1))
            }
        }
        .frame(height: 3)
        .padding(.horizontal, 14)
        .padding(.bottom, 3)
        .animation(.linear(duration: 0.4), value: controller.progress)
        .accessibilityHidden(true)
    }

    /// The button's own drawn size. Smaller than `QuietGlass.minimumHitTarget`
    /// on purpose — see `expandedHitArea(around:)`.
    private static let controlSize: CGFloat = 18

    private var playButton: some View {
        Button {
            QuietHaptics.toggle.play()
            controller.togglePlayPause()
        } label: {
            ZStack {
                if controller.status == .loading {
                    // A slow server used to look like a dead play button, and
                    // got tapped a second time — which paused what had just
                    // started.
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: Self.controlSize * 0.85, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            // Same reasoning as the title: the semantic colour resolves light
            // in light mode here, so the glyph vanished against the page.
            .foregroundStyle(QuietColours.textPrimary)
            .frame(width: Self.controlSize, height: Self.controlSize)
            // A glyph at or near its frame's own size can paint a hair past
            // it — invisible in an ordinary layout, but this bar sits in a
            // system glass capsule that clips *tightly* to its content, so
            // even that much was enough to show past the capsule's curve.
            .clipped()
        }
        .buttonStyle(.plain)
        .expandedHitArea(around: Self.controlSize)
        .accessibilityLabel(controller.isPlaying ? "Pause" : "Play")
    }

    private func transportButton(
        _ symbol: String,
        label: LocalizedStringResource,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            QuietHaptics.toggle.play()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: Self.controlSize * 0.85, weight: .medium))
                .foregroundStyle(QuietColours.textPrimary)
                .frame(width: Self.controlSize, height: Self.controlSize)
                .clipped()
        }
        .buttonStyle(.plain)
        .expandedHitArea(around: Self.controlSize)
        .accessibilityLabel(Text(label))
    }

    // MARK: - Gestures

    /// Horizontal for track changes, upward to open the player.
    ///
    /// `minimumDistance` matters: the bar sits directly above the tab bar and
    /// below scrolling content, and a gesture that claims every touch would
    /// swallow taps meant for the play button.
    private func swipeGesture(for item: PlaybackItem) -> some Gesture {
        DragGesture(minimumDistance: 18)
            .onChanged { value in
                guard canSwipeTracks(item) else { return }
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                // Damped, so the bar acknowledges the drag without sliding off.
                horizontalDrag = value.translation.width / 3
            }
            .onEnded { value in
                defer { horizontalDrag = 0 }

                let horizontal = value.translation.width
                let vertical = value.translation.height

                if vertical < -40, abs(vertical) > abs(horizontal) {
                    QuietHaptics.selection.play()
                    openPlayer()
                    return
                }

                // Swipe down to dismiss — the direction this bar's own
                // upward swipe (and the sheet it opens) both use to mean
                // "put this away," so a downward one reads as "put this
                // away for good" rather than doing nothing. `dismiss()`
                // records the position first, so this loses no more than
                // closing the app mid-episode would — and then forgets the
                // saved queue, so Home stops offering the album back on a
                // shelf the listener has just said they are finished with.
                if vertical > 40, abs(vertical) > abs(horizontal) {
                    QuietHaptics.removal.play()
                    controller.dismiss()
                    return
                }

                // **Clearly horizontal, and clearly deliberate.**
                //
                // `onChanged` checked that the drag was more horizontal than
                // vertical; `onEnded` did not. So any gesture that finished with
                // 60pt of sideways drift changed the track — including a
                // diagonal flick down a grid of albums, which is a scroll with a
                // wobble in it. That is what "it skipped songs when I picked up
                // my phone" was, and what seven unexplained track changes during
                // a playlist download were.
                //
                // Twice as horizontal as vertical, and further, so a scroll
                // cannot reach it. The visible next button is the ordinary way
                // to do this now; the swipe is a shortcut for people who know
                // it, and a shortcut may be strict.
                guard canSwipeTracks(item),
                      abs(horizontal) > 90,
                      abs(horizontal) > abs(vertical) * 2
                else { return }
                QuietHaptics.selection.play()
                Task {
                    if horizontal < 0 {
                        await controller.next()
                    } else {
                        await controller.previous()
                    }
                }
            }
    }

    /// Swiping between tracks only makes sense where "next" is a track. For a
    /// book it is the next *book*, which is not something to trigger with a
    /// thumb on the way past.
    private func canSwipeTracks(_ item: PlaybackItem) -> Bool {
        !item.kind.isSpokenWord && controller.queue.count > 1
    }

    // MARK: - Menu

    @ViewBuilder
    private func menu(for item: PlaybackItem) -> some View {
        Menu("Speed") {
            // A menu cannot hold a slider, so the nudges are how fine control
            // reaches this gesture. They come first because from here the
            // listener is adjusting by ear, not choosing from a list.
            Button {
                controller.setSpeed(controller.speed.adjusted(bySteps: 1))
            } label: {
                Label("Faster", systemImage: "plus")
            }
            .disabled(controller.speed.rawValue >= PlaybackSpeed.range.upperBound)

            Button {
                controller.setSpeed(controller.speed.adjusted(bySteps: -1))
            } label: {
                Label("Slower", systemImage: "minus")
            }
            .disabled(controller.speed.rawValue <= PlaybackSpeed.range.lowerBound)

            Divider()

            ForEach(PlaybackSpeed.presets, id: \.self) { speed in
                Button {
                    controller.setSpeed(speed)
                } label: {
                    if speed == controller.speed {
                        Label(speed.label, systemImage: "checkmark")
                    } else {
                        Text(speed.label)
                    }
                }
            }
        }

        Menu("Sleep timer") {
            ForEach(SleepTimer.supported, id: \.self) { option in
                // Core's label, as the sheet uses, rather than a second copy
                // that always said "End of chapter" — wrong for a podcast, and
                // wrong for music, which has no chapters at all.
                Button(option.label(for: item)) {
                    controller.startSleepTimer(option)
                }
            }
            if controller.sleepTimer != nil {
                Divider()
                Button("Turn off timer", role: .destructive) {
                    controller.cancelSleepTimer()
                }
            }
        }

        Divider()

        if downloads.manifest(for: item.id)?.state.isPlayableOffline == true {
            Label("Downloaded", systemImage: "arrow.down.circle.fill")
        } else {
            Button {
                Task {
                    let outcome = await downloads.download(item)
                    if outcome == .needsPro {
                        router?.route(to: .pro(.downloads))
                    } else {
                        QuietHaptics.toggle.play()
                    }
                }
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
        }
    }

    // MARK: - Pieces

    private var skipBack: TimeInterval {
        controller.listening?.skipBackSeconds ?? 15
    }

    private func subtitle(for item: PlaybackItem) -> String? {
        MiniPlayerText.detail(for: item, chapterTitle: controller.currentChapter?.title)
    }

    private func accent(for item: PlaybackItem) -> QuietAccent {
        QuietAccent(item.kind)
    }

    private func accessibilityLabel(for item: PlaybackItem) -> String {
        var parts = [item.title]
        if let subtitle = subtitle(for: item) { parts.append(subtitle) }
        if let reason = controller.status.failureReason { parts.append(reason) }
        parts.append(
            controller.status == .loading
                ? String(localized: "loading")
                : (controller.isPlaying ? String(localized: "playing") : String(localized: "paused"))
        )
        return parts.joined(separator: ", ")
    }
}

private extension View {
    /// Meets `QuietGlass.minimumHitTarget` (44pt) without the view's own
    /// *drawn* size ever reaching it.
    ///
    /// The transport buttons used to be laid out at the full 44pt tap target,
    /// which is what the accessibility floor asks for — but this bar lives
    /// inside `tabViewBottomAccessory`, a system-sized glass capsule, and a
    /// 44pt button plus this bar's own vertical padding added up to a taller
    /// HStack than the capsule the system actually draws. The result was the
    /// artwork and the play button's corners drawn past the capsule's curved
    /// ends — visible outside the glass rather than inside it. `contentShape`
    /// extends *hit-testing*, not layout: the view still reports its small
    /// drawn size to the HStack that sizes this bar, while still accepting a
    /// tap anywhere within the full 44pt.
    func expandedHitArea(around size: CGFloat) -> some View {
        let inset = (size - QuietGlass.minimumHitTarget) / 2
        return contentShape(Rectangle().inset(by: inset))
    }
}
