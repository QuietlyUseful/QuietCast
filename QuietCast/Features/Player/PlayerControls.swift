import SwiftUI
import QuietCastCore

/// The controls both players share.
///
/// Speed, the sleep timer and download were built for spoken audio and never
/// offered to music, which left the app's most-used player as its least capable:
/// no way to slow a podcast-length live set down, no way to fall asleep to an
/// album, and no way to take one on a plane from the screen that is playing it.
/// There was no reason behind the asymmetry — the controller supports all three
/// for every kind — so the pieces live here and both players draw them.
///
/// One file rather than two copies, because the last time this app had two of
/// something that should have been one, they drifted: the music player kept a
/// stock `Slider` while the book player had `QuietScrubber`, and the same gesture
/// behaved differently depending on what was playing.
/// The widest a round control may be in the row it is in, where the row
/// has to hold four at an accessibility text size (`PlayerActionsBand`).
private struct PlayerControlCap: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    var playerControlCap: CGFloat? {
        get { self[PlayerControlCap.self] }
        set { self[PlayerControlCap.self] = newValue }
    }
}

@MainActor
enum PlayerAction {

    /// A symbol-only control for a player's secondary row.
    ///
    /// A labelled button is right where a control *reports* something
    /// — "Downloaded", "42%", "1.5x" — and wrong where it merely offers an
    /// action. Six of those stacked in a grid is what made both players read as
    /// a settings form rather than a player: seven identical white rounded
    /// rectangles on the spoken side, three on the music side, all of them
    /// competing with the transport for weight.
    ///
    /// This is what the apps this one is measured against use for the same job —
    /// a row of small circular glass controls under the transport — and it is
    /// also what freed the vertical space the music player needed to show its
    /// cover at all.
    ///
    /// `value` is drawn under the glyph when there is something worth reporting,
    /// so speed and a running sleep timer keep the state the labelled version
    /// carried.
    struct IconButton: View {
        let symbol: String
        /// Spoken aloud, and shown as a tooltip-free accessibility label. The
        /// glyph alone is not a label.
        ///
        /// A `LocalizedStringResource`, not a `String`: `.accessibilityLabel`
        /// with a `String` is verbatim, so every control on both players spoke
        /// English to VoiceOver whatever language the phone was in, and none of
        /// these labels reached the catalogue.
        let label: LocalizedStringResource
        var value: String?
        /// Drawn where the symbol would be. For the one control whose state
        /// is its own best picture: the speed button reads "1.2x", as it does
        /// in every player this one is measured against.
        var glyph: String?
        /// One word under the circle, saying what it is (`PlayerCaption`).
        var caption: Text?
        /// Said after the label. Here and not as a modifier on the result,
        /// which with a caption is the circle and its word, not the button.
        var hint: Text?
        var isActive: Bool = false
        let accent: Color
        let action: () -> Void

        /// Grows with the text size, from the project's 44pt floor.
        ///
        /// Not a fixed 44: a control row of fixed-size buttons always fits, so
        /// the `ViewThatFits` fallback the players wrap this in would have
        /// been a branch that could never be taken — the same
        /// built-but-unreachable shape this project keeps finding. Scaling also
        /// gives the buttons the same size relationship to the labels beside
        /// them at every text size, which is the actual point.
        @ScaledMetric(relativeTo: .body) private var diameter: CGFloat = QuietGlass.minimumHitTarget

        /// `.disabled` greys nothing whose colour is set by hand, as this
        /// one's is: Chapters on a book with none looked ready and did
        /// nothing when tapped.
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            PlayerCaption(caption, diameter: diameter, action: action) { button }
                .opacity(isEnabled ? 1 : 0.4)
        }

        private var button: some View {
            SwiftUI.Button(action: action) {
                Face(symbol: symbol, value: value, glyph: glyph, isActive: isActive, accent: accent)
            }
            .buttonStyle(.quietPress)
            .quietGlassControl(in: Capsule())
            .accessibilityLabel(Text(label))
            .accessibilityValue(value ?? glyph ?? "")
            // What a UI test finds it by, in every language. It was the
            // symbol's own name, which a button drawn as "1.2x" has none of.
            .accessibilityIdentifier(symbol)
            .accessibilityHint(hint ?? Text(verbatim: ""))
        }
    }

    /// What a round control looks like, apart from what pressing it does:
    /// a button wears it, and so does the More menu, which is not a button.
    struct Face: View {
        let symbol: String
        var value: String?
        var glyph: String?
        var isActive = false
        let accent: Color

        @ScaledMetric(relativeTo: .body) private var diameter: CGFloat = QuietGlass.minimumHitTarget

        /// The symbol grows with the text size too, a little. It was 17pt in
        /// a circle that had grown to 105: the largest text size got the
        /// largest target and the same speck in the middle of it.
        @ScaledMetric(relativeTo: .body) private var scaledGlyph: CGFloat = 17
        private var glyphSize: CGFloat { min(scaledGlyph, 28) }

        /// As tall as it is wide up to here, and no taller.
        private static let tallest: CGFloat = 64
        private var height: CGFloat { min(diameter, Self.tallest) }
        @Environment(\.playerControlCap) private var cap
        private var width: CGFloat { min(diameter, cap ?? diameter) }

        var body: some View {
            VStack(spacing: 2) {
                if let glyph {
                    Text(glyph)
                        .font(.system(size: glyphSize - 2, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .padding(.horizontal, 4)
                        .contentTransition(.numericText())
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: glyphSize, weight: .medium))
                        .contentTransition(.symbolEffect(.replace))
                }
                if let value {
                    Text(value)
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
            .foregroundStyle(isActive ? accent : QuietColours.textPrimary)
            // A capsule as wide as it is tall is the circle it was.
            .frame(width: width, height: height)
            .contentShape(Capsule())
        }
    }

    static func icon(
        _ symbol: String,
        label: LocalizedStringResource,
        value: String? = nil,
        glyph: String? = nil,
        caption: Text? = nil,
        hint: Text? = nil,
        isActive: Bool = false,
        accent: Color,
        action: @escaping () -> Void
    ) -> IconButton {
        IconButton(
            symbol: symbol,
            label: label,
            value: value,
            glyph: glyph,
            caption: caption,
            hint: hint,
            isActive: isActive,
            accent: accent,
            action: action
        )
    }
}

/// One word under a player's round control, saying what it is (1.4).
///
/// **A row of glass circles is quiet, and it was also a row of riddles**:
/// "six unlabelled circles", "I cannot tell which is speed", "the gauge and
/// the moon need learning", from six of the eight listeners the 1.4 research
/// asked. The slabs with a title each that this row replaced were too loud;
/// a word in the smallest type under each circle is the part of them worth
/// having back.
///
/// **The word has its control's whole column, and is counted as no wider
/// than the circle**: the row's fit (`ViewThatFits`, one row or two) is still
/// decided by the circles, so a long German word cannot push a control off
/// the screen, only shrink itself. With four controls in a row and not six
/// (1.4, the quiet player) a column is twice a circle, and "Heruntergeladen"
/// is whole in it.
///
/// Hidden from VoiceOver, which is told the control's full label already,
/// and a tap on it is a tap on its control.
struct PlayerCaption<Control: View>: View {
    private let caption: Text?
    private let diameter: CGFloat
    private let action: (() -> Void)?
    private let control: Control

    /// A size of its own, a point under the system's smallest: at that one
    /// "Bookmark" and "Download" were each as wide as the space between two
    /// circles and read as one word (seen in the first picture of it). Still
    /// grows with the text size, as the circles do.
    @ScaledMetric(relativeTo: .caption2) private var size: CGFloat = 10
    /// The control above may be held narrower than its size (the compact
    /// row at an accessibility size); the word's own width follows it.
    @Environment(\.playerControlCap) private var cap

    /// In the compact row every word is the same size, and no larger than
    /// fits "Chapters" in a column of four. Left to shrink one by one, the
    /// longest word came out visibly smaller than its neighbours (the large
    /// tour, 2026-12-28). Twice the usual caption, and larger than the
    /// app's ordinary text at its usual size.
    static var compactSize: CGFloat { 20 }
    private var shown: CGFloat { cap == nil ? size : min(size, Self.compactSize) }

    init(_ caption: Text?, diameter: CGFloat, action: (() -> Void)? = nil, @ViewBuilder control: () -> Control) {
        self.caption = caption
        self.diameter = diameter
        self.action = action
        self.control = control()
    }

    /// How far the word may shrink to stay whole: to 7 points and no
    /// smaller. One factor for every text size was right at the usual size
    /// (0.7 of 10 points) and wrong at the accessibility ones, where the
    /// word is three times the size and the circle is not three times as
    /// wide: "Downloaded" was cut to "Downloa…" where a little smaller it would
    /// have been whole (seen in the large tour, 2026-12-27).
    static func shrink(from size: CGFloat) -> CGFloat {
        guard size > 0 else { return 0.7 }
        return min(0.7, max(0.35, 7 / size))
    }

    var body: some View {
        if let caption {
            VStack(spacing: 4) {
                control
                caption
                    .font(.system(size: shown, weight: .medium))
                    .foregroundStyle(QuietColours.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(Self.shrink(from: shown))
                    .frame(minWidth: 0, idealWidth: min(diameter, cap ?? diameter), maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { action?() }
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity)
        } else {
            control
        }
    }
}

// MARK: - Status

/// Where this audio is coming from, and where in it the listener is: the
/// player's one line of status (1.4, the quiet player).
///
/// **One line where there were three.** The source and the file's format
/// shared a line, the chapter's name sat under them on a glass chip, and a
/// book's progress had a row further down: three captions answering "what
/// am I hearing" in three places, one of them drawn as a control that did
/// nothing. They are one line now: "Streaming · Chapter 4".
///
/// **A file's format is shown only where it is worth a glance**: lossless and
/// better, the rule the Library's badge already follows. For anything else
/// ("MP3 · 192 kbps") it is a tap away, shown with the server's address for
/// a few seconds, and it is in More's menu and said to VoiceOver always.
///
/// **The address is still not on the screen** (decided with the developer,
/// 2026-09-26): a listener's home server stays out of the screenshots they
/// share.
///
/// **Its shape does not depend on what the chapter is called.** At ordinary
/// text sizes it is one line and a long name is cut short; at the
/// accessibility sizes it is always two. A chapter changing never moves the
/// controls under it.
struct PlayerInfoLine: View {
    let item: PlaybackItem
    /// The chapter being heard, for anything that has chapters.
    var chapter: String?
    @State private var revealsDetail = false
    /// Optional, so a line rendered on its own needs neither to exist.
    @Environment(PlaybackController.self) private var player: PlaybackController?
    @Environment(AppRouter.self) private var router: AppRouter?
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Lossless and better is shown; anything else is one tap away.
    private var showsQuality: Bool {
        guard item.quality?.detailLine != nil, let tier = item.quality?.tier else { return false }
        return tier >= .lossless
    }

    /// The format, when the line does not already show it.
    private var hiddenDetail: String? {
        showsQuality ? nil : item.quality?.detailLine
    }

    var body: some View {
        if let player, let reason = player.status.failureReason {
            failure(reason, player: player)
        } else if revealsDetail {
            // The line to itself while it is up, so a tap never reflows
            // the screen.
            source
        } else if typeSize.isAccessibilitySize {
            VStack(spacing: 6) {
                source
                if showsQuality { PlayerQualityLabel(item: item) }
                chapterName
            }
        } else if showsQuality {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    source.fixedSize()
                    dot
                    PlayerQualityLabel(item: item).fixedSize()
                    if chapter != nil {
                        dot
                        chapterName.fixedSize()
                    }
                }
                VStack(spacing: 6) {
                    sourceAndChapter
                    PlayerQualityLabel(item: item)
                }
            }
        } else {
            sourceAndChapter
        }
    }

    private var source: some View {
        PlayerSourceLabel(item: item, hiddenDetail: hiddenDetail, revealsDetail: $revealsDetail)
    }

    /// The source whole, and as much of the chapter's name as is left.
    private var sourceAndChapter: some View {
        HStack(spacing: 8) {
            source
                .fixedSize()
                .layoutPriority(1)
            if chapter != nil {
                dot
                chapterName
            }
        }
    }

    private var dot: some View {
        Text(verbatim: "·")
            .font(QuietTypography.caption)
            .foregroundStyle(QuietColours.textSecondary)
            .accessibilityHidden(true)
    }

    /// Plain text. It was a glass chip, the shape this app gives a control,
    /// and it did nothing when tapped.
    @ViewBuilder
    private var chapterName: some View {
        if let chapter {
            Text(chapter)
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityIdentifier("player.chapter")
        }
    }

    /// Why it will not play, and the one thing that can help (§3.99). In
    /// place of where the audio comes from: there is none.
    private func failure(_ reason: String, player: PlaybackController) -> some View {
        VStack(spacing: 8) {
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textPrimary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Group {
                if let kind = player.signInNeeded {
                    Button("Sign in") { router?.route(to: .signIn(kind)) }
                } else {
                    Button("Retry") { player.resume() }
                }
            }
            .buttonStyle(.glass)
            .font(QuietTypography.itemSubtitle.weight(.semibold))
        }
    }
}

/// "Streaming" or "Downloaded", and behind a tap what the line leaves out.
///
/// On a self-hosted client this is not decoration: the whole promise is that
/// the audio comes from *your* machine, and "playing from downloads" is the
/// answer to the only question worth asking before a flight.
struct PlayerSourceLabel: View {
    @Environment(ServerStore.self) private var servers
    @Environment(DownloadManager.self) private var downloads
    let item: PlaybackItem
    /// The file's format, when the line is not showing it.
    var hiddenDetail: String?

    /// Whether the address and the format are showing. They hide again by
    /// themselves, so a screenshot taken later does not carry them. Owned
    /// by `PlayerInfoLine`, which gives them the line while they are up.
    @Binding var revealsDetail: Bool

    var body: some View {
        let isOffline = downloads.manifest(for: item.id)?.state.isPlayableOffline ?? false
        // The address in use: a server with a home address and another has
        // two, and this line is where a listener looks to see which.
        let host = servers.activeAddress(of: item.id.serverID)?.host()
        let short = PlayerDisplay.source(isDownloaded: isOffline)
        let long = isOffline ? short : host.map(PlayerDisplay.streaming(from:)) ?? short
        let revealed = [long, hiddenDetail].compactMap { $0 }.joined(separator: " · ")
        let symbol = isOffline ? "arrow.down.circle.fill" : "dot.radiowaves.left.and.right"

        if revealed == short {
            // Nothing a tap could add: a file on this device whose format
            // is on the line already, or is not known.
            Label(short, systemImage: symbol)
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
                .accessibilityLabel(spoken(isOffline: isOffline, long: long))
        } else {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { revealsDetail.toggle() }
            } label: {
                Label(revealsDetail ? revealed : short, systemImage: symbol)
                    .font(QuietTypography.caption)
                    .foregroundStyle(QuietColours.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .contentTransition(.opacity)
                    // **Drawn at the height of its text, tappable at 44pt.** This
                    // was `frame(minHeight: 44)`, which made a caption-sized line
                    // take a transport button's worth of the player's height: one
                    // of the rows that pushed the last controls off the bottom of
                    // a 6.3 inch screen. A content shape reaches past the frame
                    // without the layout paying for it, the same arrangement the
                    // mini player's buttons use.
                    .contentShape(Rectangle().inset(by: -14))
            }
            .buttonStyle(.plain)
            // Said whole, always: VoiceOver has no need of the tap, and
            // four seconds is no time to hear a line in.
            .accessibilityLabel(spoken(isOffline: isOffline, long: long))
            .accessibilityValue(hiddenDetail ?? "")
            .accessibilityHint(isOffline ? Text("Shows what the file is.") : Text("Shows the server's address."))
            .accessibilityIdentifier("player.source")
            .task(id: revealsDetail) {
                guard revealsDetail else { return }
                try? await Task.sleep(for: .seconds(4))
                withAnimation(.easeInOut(duration: 0.2)) { revealsDetail = false }
            }
        }
    }

    private func spoken(isOffline: Bool, long: String) -> Text {
        isOffline ? Text("Playing from a downloaded file on this device") : Text(long)
    }
}

/// What the file is, beside "Streaming" when it is lossless or better.
///
/// The badge stays selective, and since 1.4 so does this line: the numbers
/// for a lossy file ("MP3 · 128 kbps") were on the player all the time, for
/// everyone, to answer a question few people ask twice. They are behind a
/// tap on the source and in More's menu, where someone asking finds them.
///
/// Draws nothing for an audiobook or a podcast: Audiobookshelf's play session
/// reports a MIME type and nothing else, so there are no numbers to show and
/// spoken-word bitrate is not a thing anyone is auditing.
struct PlayerQualityLabel: View {
    let item: PlaybackItem

    var body: some View {
        if let quality = item.quality, let detail = quality.detailLine {
            HStack(spacing: 6) {
                // `.summary`, so the badge says "Hi-Res" and the line beside it
                // carries the numbers, rather than "24/96" appearing twice a
                // few pixels apart.
                QuietQualityBadge(quality: quality, accent: QuietAccent(item.kind), style: .summary)
                Text(detail)
                    .font(QuietTypography.caption)
                    .foregroundStyle(QuietColours.textSecondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

// MARK: - Artwork

extension ServerStore {

    /// A concrete cover URL for whatever is playing.
    ///
    /// Both players resolved this with the same local switch, and both had the
    /// same hole in it: `.remote` — an opaque cover token the server has to be
    /// asked about — fell into the `nil` case alongside "there is no artwork".
    /// Anything reaching the player with an unresolved token therefore drew the
    /// initial placeholder forever, even though the cover was sitting on the
    /// server waiting to be asked for. The adapters usually resolve it when
    /// they build the item, which is why this was invisible for music; a
    /// podcast episode arriving from a browse list is the case that was not.
    ///
    /// Shared rather than copied, so the next branch added to `ArtworkRef`
    /// cannot be handled in one player and forgotten in the other.
    func artworkURL(for item: PlaybackItem, size: Int = 600) async -> URL? {
        await artworkURL(for: item.artwork, size: size)
    }

    // The same resolution for a bare reference is Core's own
    // `ServerStore.artworkURL(for: ArtworkRef, size:)`: one copy, both apps.
}

// MARK: - Download

/// The glyph for Core's `PlayerDownloadState`, which says everything else.
extension PlayerDownloadState {
    var symbol: String {
        switch phase {
        case .downloaded: "arrow.down.circle.fill"
        case .arriving: "arrow.down.circle.dotted"
        case .needsAttention: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90"
        case .notDownloaded: "arrow.down.circle"
        }
    }
}

// MARK: - The actions under the transport

/// The player's last band: at most four controls, each with its word, the
/// last of them More (1.4, the quiet player).
///
/// **Which controls, and what More holds, is Core's answer**
/// (`PlayerActions`); this draws it, for both players, so they cannot come to
/// differ. What each control does is the player's own (`perform`), since the
/// sheets it opens are the player's.
///
/// **Its form is measured, not chosen by device.** At ordinary text sizes:
/// one row with a word under each control, or two rows of two if a row will
/// not hold them. At the accessibility sizes the controls and their words
/// are two or three times the size, and four no longer go across: two rows
/// of two, each word whole at its full size, while the player still fits
/// the screen with them (`PlayerBandStack` says how much height is left);
/// one row of four narrower controls where it would not; and two rows
/// again, scrolling, where nothing fits. A layout that takes more height to
/// stay readable is the right one, and the cover gives the height up first.
///
/// The first version drew a word beside its symbol in a pill at those
/// sizes. Two pills did not fit side by side, so each took a row of its
/// own: four rows, and a book's player ending at 993 points on a screen of
/// 874, further off it than the six controls this replaced (the large
/// tour, 2026-12-28).
///
/// **More is a menu, and everything that left the row is in it**: the same
/// function builds it for both players. A book's list of bookmarks used to
/// be behind a long press on the button that makes one, and nowhere else.
struct PlayerActionsBand: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(AppRouter.self) private var router
    @Environment(ServerStore.self) private var servers

    let controller: PlaybackController
    let actions: PlayerActions
    let accent: Color
    let download: PlayerDownloadState
    /// Spoken word: whether it counts as played, by the server's rule.
    var isFinished = false
    var bookmarkCount = 0
    let links: PlayerLinks
    let perform: (PlayerActions.Action) -> Void

    /// The size the row's controls are (`PlayerAction.IconButton`).
    @ScaledMetric(relativeTo: .body) private var diameter: CGFloat = QuietGlass.minimumHitTarget

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                // Chosen by height. Each keeps its own height whatever it is
                // offered, so the one that does not fit is passed over and
                // not squeezed; the last is what scrolls when none fits.
                ViewThatFits(in: .vertical) {
                    roomy.fixedSize(horizontal: false, vertical: true)
                    compact.fixedSize(horizontal: false, vertical: true)
                    roomy.fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    rows(of: actions.row.count, spacing: 8) { circle($0) }
                    rows(of: 2, spacing: 12) { circle($0) }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.actions")
    }

    /// Two rows of two: room for each word at its full size.
    private var roomy: some View {
        rows(of: 2, spacing: 12) { circle($0) }
    }

    /// One row, each control no wider than lets four go across the
    /// narrowest phone; its word shrinks to its column if it has to
    /// (`PlayerCaption.shrink`).
    private var compact: some View {
        rows(of: actions.row.count, spacing: 8) { circle($0) }
            .environment(\.playerControlCap, Self.compactWidth)
    }

    /// Four of these and three gaps are 312 points: inside the 327 a 375
    /// point phone leaves between the player's margins.
    private static let compactWidth: CGFloat = 72

    private func rows<Control: View>(
        of columns: Int,
        spacing: CGFloat,
        @ViewBuilder control: @escaping (PlayerActions.Action) -> Control
    ) -> some View {
        let all = actions.row
        let width = max(columns, 1)
        let starts = Array(stride(from: 0, to: all.count, by: width))
        return VStack(spacing: spacing) {
            ForEach(starts, id: \.self) { start in
                HStack(alignment: .top, spacing: spacing) {
                    ForEach(all[start..<min(start + width, all.count)], id: \.self) { control($0) }
                }
            }
        }
    }

    // MARK: What each control looks like

    private struct Look {
        var symbol: String
        var glyph: String?
        var value: String?
        var word: Text
        var label: LocalizedStringResource
        var hint: Text?
        var isActive = false
        var isEnabled = true
    }

    private func look(_ action: PlayerActions.Action) -> Look {
        switch action {
        case .favourite:
            let isFavourite = controller.currentFavourite == true
            return Look(
                symbol: isFavourite ? "star.fill" : "star",
                word: Text("Favourite"),
                label: isFavourite ? "Remove from favourites" : "Add to favourites",
                isActive: isFavourite
            )
        case .download:
            return Look(
                symbol: download.symbol,
                value: download.rowValue,
                word: Text(verbatim: download.caption),
                label: "Download",
                hint: Text(verbatim: download.accessibilityHint),
                isActive: download.isDownloaded
            )
        case .sleep:
            return Look(
                symbol: "moon",
                value: controller.sleepTimer == nil ? nil : sleepTitle,
                word: Text("Sleep"),
                label: "Sleep timer",
                isActive: controller.sleepTimer != nil
            )
        case .chapters:
            // Says when there are none, rather than leaving a dimmed button
            // with no explanation for why it will not open.
            return Look(
                symbol: "list.bullet",
                word: Text("Chapters"),
                label: actions.chaptersAreEmpty ? "No chapters" : "Chapters",
                isEnabled: !actions.chaptersAreEmpty
            )
        case .speed:
            // The speed itself where a symbol would be, because a dial told
            // nobody what it was or what it was set to (five of the eight
            // listeners asked in the 1.4 research said so).
            return Look(
                symbol: "gauge.with.dots.needle.50percent",
                glyph: controller.speed.label,
                word: Text("Speed"),
                label: "Playback speed",
                isActive: controller.speed != .x1
            )
        case .more, .addToPlaylist, .lyrics, .addBookmark, .bookmarks, .markPlayed:
            return Look(symbol: "ellipsis", word: Text("More"), label: "More")
        }
    }

    /// Core's (`PlayerDisplay`), which Android's player shows too.
    private var sleepTitle: String {
        PlayerDisplay.sleepTitle(remaining: controller.sleepRemaining, timer: controller.sleepTimer, item: controller.item)
    }

    @ViewBuilder
    private func circle(_ action: PlayerActions.Action) -> some View {
        let look = look(action)
        if action == .more {
            // The glass goes on the menu, as it goes on the buttons beside
            // it, and never inside its label: a menu draws glass of its own
            // round a label that has some, and More was a capsule the width
            // of its column with no circle in it (seen in the first picture).
            PlayerCaption(look.word, diameter: diameter) {
                Menu {
                    menu
                } label: {
                    PlayerAction.Face(symbol: look.symbol, accent: accent)
                }
                .buttonStyle(.plain)
                .quietGlassControl(in: Capsule())
                .accessibilityLabel(Text(look.label))
                .accessibilityIdentifier("player.more")
            }
        } else {
            PlayerAction.icon(
                look.symbol,
                label: look.label,
                value: look.value,
                glyph: look.glyph,
                caption: look.word,
                hint: look.hint,
                isActive: look.isActive,
                accent: accent
            ) {
                perform(action)
            }
            .disabled(!look.isEnabled)
        }
    }

    // MARK: More

    /// What left the row, then where the titles lead, then what the file is
    /// and where it comes from.
    @ViewBuilder
    private var menu: some View {
        Section {
            ForEach(actions.more, id: \.self) { item($0) }
        }
        let destinations = [links.title, links.subtitle].compactMap { $0 }
        if !destinations.isEmpty {
            Section {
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
            }
        }
        Section {
            if let detail = controller.item?.quality?.detailLine {
                Text(verbatim: detail)
            }
            Text(verbatim: sourceLine)
        }
    }

    /// "Downloaded", or "Streaming from" the address in use.
    private var sourceLine: String {
        if download.isDownloaded { return PlayerDisplay.source(isDownloaded: true) }
        let host = controller.item.flatMap { servers.activeAddress(of: $0.id.serverID)?.host() }
        return host.map(PlayerDisplay.streaming(from:)) ?? PlayerDisplay.source(isDownloaded: false)
    }

    @ViewBuilder
    private func item(_ action: PlayerActions.Action) -> some View {
        switch action {
        case .speed:
            Button {
                perform(.speed)
            } label: {
                Label("Speed", systemImage: "gauge.with.dots.needle.50percent")
                Text(verbatim: controller.speed.label)
            }
            .accessibilityIdentifier("more.speed")
        case .addToPlaylist:
            Button {
                perform(.addToPlaylist)
            } label: {
                Label(EntryAction.addToPlaylist.title, systemImage: "text.badge.plus")
            }
            .accessibilityIdentifier("more.addToPlaylist")
        case .lyrics:
            Button {
                perform(.lyrics)
            } label: {
                Label("Lyrics", systemImage: "quote.bubble")
            }
            .accessibilityIdentifier("more.lyrics")
        case .download:
            Button {
                perform(.download)
            } label: {
                if download.isDownloaded {
                    // What the tap does, not the state it is in. It asks first.
                    Label("Remove download", systemImage: "trash")
                } else {
                    Label {
                        Text(verbatim: download.caption)
                    } icon: {
                        Image(systemName: download.symbol)
                    }
                    if let progress = download.rowValue {
                        Text(verbatim: progress)
                    }
                }
            }
            .accessibilityIdentifier("more.download")
        case .addBookmark:
            Button {
                perform(.addBookmark)
            } label: {
                Label("Add bookmark", systemImage: "bookmark")
            }
            .accessibilityIdentifier("more.addBookmark")
        case .bookmarks:
            Button {
                perform(.bookmarks)
            } label: {
                Label("Bookmarks", systemImage: "list.bullet.rectangle.portrait")
                if bookmarkCount > 0 {
                    Text(verbatim: bookmarkCount.formatted())
                }
            }
            .accessibilityIdentifier("more.bookmarks")
        case .markPlayed:
            Button {
                perform(.markPlayed)
            } label: {
                Label(
                    isFinished ? "Mark unplayed" : "Mark played",
                    systemImage: isFinished ? "arrow.counterclockwise.circle" : "checkmark.circle"
                )
            }
            .accessibilityIdentifier("more.markPlayed")
        case .favourite, .sleep, .chapters, .more:
            // Never in the menu (`PlayerActions`).
            EmptyView()
        }
    }
}

/// The bands under a player's cover, one under another, where the last (the
/// actions) is told how much height is left for it.
///
/// A `VStack` asks each band how tall it is and adds them up, so the
/// actions could not know whether their roomier form would push the player
/// off the screen. This measures every band but the last as a `VStack`
/// does, then offers the last what remains of `budget`: one pass, no state,
/// nothing measured and fed back (the way the speaker's sheet came to
/// resize itself, §3.120).
struct PlayerBandStack: Layout {
    var spacing: CGFloat
    /// What the bands may take before the player has to scroll: the height
    /// the player fits to, less the gap under the cover and the cover at
    /// its smallest.
    var budget: CGFloat

    static func budget(fitting: CGFloat, spacing: CGFloat) -> CGFloat {
        max(0, fitting - spacing - QuietMetrics.Artwork.playerMinimum)
    }

    /// What is left for the last band once the others and the gaps are in.
    static func remainder(budget: CGFloat, others: [CGFloat], spacing: CGFloat) -> CGFloat {
        max(0, budget - others.reduce(0, +) - spacing * CGFloat(others.count))
    }

    private func measure(width: CGFloat?, subviews: Subviews) -> (sizes: [CGSize], left: CGFloat) {
        guard let last = subviews.last else { return ([], 0) }
        var sizes = subviews.dropLast().map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
        let left = Self.remainder(budget: budget, others: sizes.map(\.height), spacing: spacing)
        sizes.append(last.sizeThatFits(ProposedViewSize(width: width, height: left)))
        return (sizes, left)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let measured = measure(width: proposal.width, subviews: subviews).sizes
        guard !measured.isEmpty else { return .zero }
        let height = measured.reduce(0) { $0 + $1.height } + spacing * CGFloat(measured.count - 1)
        return CGSize(width: proposal.width ?? measured.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let measured = measure(width: bounds.width, subviews: subviews)
        var y = bounds.minY
        for (index, subview) in subviews.enumerated() {
            let size = measured.sizes[index]
            // The last is offered what it was measured against, so it makes
            // the same choice here as it did there.
            let height = index == subviews.count - 1 ? measured.left : size.height
            subview.place(
                at: CGPoint(x: bounds.midX, y: y),
                anchor: .top,
                proposal: ProposedViewSize(width: bounds.width, height: height)
            )
            y += size.height + spacing
        }
    }
}

extension View {
    /// One of the five kinds of thing under a player's cover, as a group
    /// VoiceOver and a UI test can find: `player.titles`, `player.status`,
    /// `player.scrubber`, `player.transport`, `player.actions`. A container,
    /// so every control in it keeps its own label and action.
    func playerBand(_ identifier: String) -> some View {
        accessibilityElement(children: .contain)
            .accessibilityIdentifier(identifier)
    }
}

// MARK: - Play

/// The one control on the screen that has to be unmissable.
///
/// It was neutral glass on the accent wash, which in light mode is a white
/// circle on a very pale blue ground: the *least* contrast on the screen,
/// given to the most important button on it. The spoken player, meanwhile,
/// drew a solid dark circle. Both took the kind's accent as a filled disc,
/// in two copies of the same forty lines; this is the one copy.
struct PlayerPlayButton: View {
    let controller: PlaybackController
    let accent: Color

    var body: some View {
        Button {
            QuietHaptics.toggle.play()
            controller.togglePlayPause()
        } label: {
            ZStack {
                if controller.status == .loading {
                    // A slow server otherwise looks like a dead play button and
                    // gets tapped again, which pauses what had just started:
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
            .background(accent, in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.quietPress)
        .shadow(color: accent.opacity(0.35), radius: 12, y: 5)
        .accessibilityLabel(controller.isPlaying ? "Pause" : "Play")
    }
}

// MARK: - Download, from either player

extension PlayerDownloadState {
    /// What the player's download control does, from the row or from More.
    ///
    /// Removing asks first: a mis-tap throws away a file the listener may be
    /// offline and relying on. Each player had its own copy of this and of
    /// the question it asks.
    func act(
        on item: PlaybackItem?,
        in downloads: DownloadManager,
        confirmRemoval: () -> Void,
        needsPro: @escaping @MainActor () -> Void
    ) {
        guard let item else { return }
        if isDownloaded {
            confirmRemoval()
        } else {
            Task {
                switch await downloads.download(item) {
                case .needsPro: needsPro()
                default: QuietHaptics.toggle.play()
                }
            }
        }
    }
}

private struct RemoveDownloadDialog: ViewModifier {
    @Environment(DownloadManager.self) private var downloads
    @Binding var isPresented: Bool
    let controller: PlaybackController

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Remove this download?",
            isPresented: $isPresented,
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
}

extension View {
    /// Asks before the playing item's download is removed.
    func confirmsRemovingDownload(isPresented: Binding<Bool>, of controller: PlaybackController) -> some View {
        modifier(RemoveDownloadDialog(isPresented: isPresented, controller: controller))
    }
}

// MARK: - Sheets

/// The speed picker: the current value, fine control, and the presets.
///
/// This was a checkmark list of eight fixed speeds, and it closed on every tap
/// — so finding the speed that suits a narrator meant opening the sheet, trying
/// one, opening it again. It now stays open while you adjust, because adjusting
/// is a thing you do *by ear* against audio that is still playing, and it can
/// reach 1.05× and 1.1×, which is where the difference actually is.
struct PlaybackSpeedSheet: View {
    let controller: PlaybackController
    let accent: Color
    var onPick: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                readout
                slider
                presetRow
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .background(QuietColours.background.ignoresSafeArea())
            .navigationTitle("Speed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onPick)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Reset") {
                        QuietHaptics.toggle.play()
                        controller.setSpeed(.x1)
                    }
                    .disabled(controller.speed == .x1)
                }
            }
        }
        .presentationDetents([.height(320)])
    }

    private var readout: some View {
        Text(controller.speed.label)
            .font(.system(size: 44, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(accent)
            .contentTransition(.numericText())
            .animation(.easeOut(duration: 0.15), value: controller.speed)
            .accessibilityHidden(true)
    }

    /// Bound through `PlaybackSpeed`, so the slider cannot produce a value the
    /// presets below would then fail to match.
    private var slider: some View {
        Slider(
            value: Binding(
                get: { controller.speed.rawValue },
                set: { controller.setSpeed(PlaybackSpeed($0)) }
            ),
            in: PlaybackSpeed.range,
            step: PlaybackSpeed.step
        ) {
            Text("Playback speed")
        } minimumValueLabel: {
            Text(PlaybackSpeed(PlaybackSpeed.range.lowerBound).label)
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
        } maximumValueLabel: {
            Text(PlaybackSpeed(PlaybackSpeed.range.upperBound).label)
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
        }
        .tint(accent)
        .accessibilityValue(controller.speed.label)
    }

    /// The presets stay, because most of the time the answer is 1× or 1.5× and
    /// a slider is a worse way to say so.
    private var presetRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(PlaybackSpeed.presets, id: \.self) { speed in
                    let isCurrent = speed == controller.speed
                    Button {
                        QuietHaptics.selection.play()
                        controller.setSpeed(speed)
                    } label: {
                        Text(speed.label)
                            .font(QuietTypography.itemSubtitle.weight(isCurrent ? .semibold : .regular))
                            .monospacedDigit()
                            .foregroundStyle(isCurrent ? Color.white : QuietColours.textPrimary)
                            .padding(.horizontal, 14)
                            .frame(height: QuietGlass.minimumHitTarget)
                            .background(
                                Capsule().fill(isCurrent ? accent : QuietColours.surface)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(speed.label) speed")
                    .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
                }
            }
            .padding(.horizontal, 2)
        }
        .scrollIndicators(.hidden)
    }
}

/// The sleep timer picker.
struct SleepTimerSheet: View {
    let controller: PlaybackController
    let accent: Color
    var onPick: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(SleepTimer.supported, id: \.self) { option in
                        Button {
                            controller.startSleepTimer(option)
                            onPick()
                        } label: {
                            HStack {
                                Text(option.label(for: controller.item))
                                    .foregroundStyle(QuietColours.textPrimary)
                                Spacer()
                                if controller.sleepTimer == option {
                                    Image(systemName: "checkmark").foregroundStyle(accent)
                                }
                            }
                            .quietTappableRow()
                        }
                        .buttonStyle(.plain)
                    }
                }

                if controller.sleepTimer != nil {
                    Section {
                        Button("Turn off timer", role: .destructive) {
                            controller.cancelSleepTimer()
                            onPick()
                        }
                    }
                }
            }
            // Under the title, not a third of the way down the sheet: the
            // list's own top margin pushed "End of track" off the foot of it.
            .contentMargins(.top, 8, for: .scrollContent)
            .contentMargins(.bottom, 24, for: .scrollContent)
            .quietSheetGround()
            .navigationTitle("Sleep timer")
            .navigationBarTitleDisplayMode(.inline)
            // A way out that is not a choice. The speed sheet beside this one
            // has Done; this had only the swipe, which nobody using Switch
            // Control or VoiceOver's gestures has (2026-12-27).
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onPick)
                }
            }
        }
        // Half the screen, and the whole of it for a listener whose text
        // size makes the list longer than that. The list scrolls first.
        .presentationDetents([.medium, .large])
        .presentationContentInteraction(.scrolls)
    }
}

/// "Jump back to 1:02:14" — the way out of a scrub nobody meant to make.
///
/// The Lock Screen, Control Centre, Notification Centre and the Dynamic Island
/// all draw a Now Playing scrubber, and all of them move playback through
/// `changePlaybackPositionCommand`. A listener reaching past one of them —
/// swiping down for notifications over a paused episode — went from an hour in
/// to nearly finished, and because a position is pushed to Audiobookshelf the
/// moment it changes, the real one was gone from the server too.
///
/// **The input cannot be prevented.** It lands on Apple's own controls, whose
/// hit area is not this app's to change. So the answer is that it can be taken
/// back: `PlaybackController` remembers where a scrub started and this offers
/// it back, in the one place the listener will look when they notice.
///
/// Deliberately not on a timer — see `PlaybackController.undoableSeek`. The
/// scrub usually happens on a locked phone, and the app may not be opened for
/// minutes.
struct SeekUndoBar: View {
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        if let undo = controller.offeredSeekUndo {
            Button {
                QuietHaptics.selection.play()
                controller.undoSeek()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.uturn.backward")
                    Text(undo.title)
                }
                .font(QuietTypography.caption.weight(.semibold))
                .foregroundStyle(QuietColours.accent)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .contentShape(Capsule())
            }
            .buttonStyle(.quietPressRow)
            .glassEffect(.regular, in: .capsule)
            .transition(.opacity.combined(with: .scale(scale: 0.94)))
            .accessibilityLabel(undo.accessibilityLabel)
            .accessibilityHint(PlaybackController.SeekUndo.accessibilityHint)
        }
    }
}
