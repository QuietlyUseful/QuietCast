import Foundation
import QuietCastCore

#if canImport(CarPlay)
import CarPlay
import OSLog
import UIKit

@MainActor
protocol CarPlayTemplateDelegate: AnyObject {
    func didSelect(_ row: CarPlayRow, in tab: CarPlayTab)
    func didSelect(category: CarPlayCategory, in tab: CarPlayTab)
    /// Play all, or shuffle, whatever list is on screen.
    ///
    /// **Takes entries, not rows, and that is the fix rather than a tidy-up.**
    /// It used to take `[CarPlayRow]` — the rows actually drawn, capped at
    /// `CarPlayContent.maximumRows` — so a whole-list action operated on the
    /// first 24 items of a collection and nothing said so. Rows are what a
    /// driver reads; entries are what a queue holds, and only the second is
    /// what "Play all" means.
    func didSelect(action: CarPlayListAction, entries: [MediaEntry], in tab: CarPlayTab)
    /// Resolves a row's cover. Returns `nil` when there is none, or when the
    /// server cannot be reached — a car often cannot.
    func artwork(for row: CarPlayRow) async -> UIImage?
}

/// Turns `CarPlayContent` into CarPlay's own types, and nothing else.
///
/// Every decision about *what* is shown lives in `QuietCastCore`; this file is
/// only the translation, because `CPListTemplate` cannot be built in a test.
enum CarPlayTemplates {
    private static let log = Logger(subsystem: "uk.co.quietlyuseful.quietcast", category: "carplay")

    /// How large a cover is drawn. CarPlay publishes the head unit's own
    /// maximum, which varies by vehicle; sending anything larger is scaled down
    /// by the system after being decoded at full size, which is the expensive
    /// half.
    @MainActor
    static var imageSize: CGSize {
        let maximum = CPListItem.maximumImageSize
        return maximum == .zero ? CGSize(width: 60, height: 60) : maximum
    }

    @MainActor
    static func list(
        for tab: CarPlayTab,
        rows: [CarPlayRow],
        isLoading: Bool,
        footnote: String? = nil,
        delegate: CarPlayTemplateDelegate
    ) -> CPListTemplate {
        let template = CPListTemplate(title: tab.title, sections: [])
        template.tabTitle = tab.title
        template.tabImage = UIImage(systemName: tab.symbolName)
        update(template, for: tab, rows: rows, isLoading: isLoading, footnote: footnote, delegate: delegate)
        return template
    }

    /// A browse tab's root: the categories, not a list of items.
    ///
    /// Music opened straight onto recently-added, so a driver could see the last
    /// two dozen albums and had no route to the rest of the library. This is the
    /// shape Apple Music uses in a car for the same reason.
    @MainActor
    static func categoryList(
        for tab: CarPlayTab,
        delegate: CarPlayTemplateDelegate
    ) -> CPListTemplate {
        let template = CPListTemplate(title: tab.title, sections: [])
        template.tabTitle = tab.title
        template.tabImage = UIImage(systemName: tab.symbolName)

        let items = CarPlayContent.categories(for: tab).map { category -> CPListItem in
            let item = CPListItem(text: category.title, detailText: nil)
            item.accessoryType = .disclosureIndicator
            item.setImage(rowSymbol(category.symbolName))
            item.handler = { [weak delegate] _, completion in
                delegate?.didSelect(category: category, in: tab)
                completion()
            }
            return item
        }
        template.updateSections([CPListSection(items: items)])
        return template
    }

    /// A row symbol drawn in the car's own text colour.
    ///
    /// A list row's image is not tinted by the system the way a tab's is, and
    /// the car draws it on its side, so a colour left to resolve against the
    /// phone came out dark on the car's dark screen: an empty circle. Resolved
    /// here against the car's trait collection instead.
    ///
    /// The car's traits are set once by `CarPlayCoordinator` when it starts;
    /// dark until then, which is what nearly every head unit uses.
    @MainActor static var carTraits = UITraitCollection(userInterfaceStyle: .dark)

    @MainActor
    static func rowSymbol(_ name: String) -> UIImage? {
        let colour = UIColor.label.resolvedColor(with: carTraits)
        return UIImage(systemName: name, compatibleWith: carTraits)?
            .withTintColor(colour, renderingMode: .alwaysOriginal)
    }

    /// Replaces a template's contents in place.
    ///
    /// CarPlay templates are built when the car connects and filled in as the
    /// servers answer — replacing the template itself would throw away the
    /// user's place in the tab bar mid-drive.
    @MainActor
    /// - Parameter actions: Play all / Shuffle, above the rows. Empty for a list
    ///   of folders, and for a tab's own root — those are places to choose from,
    ///   not a collection someone meant to play.
    /// - Parameter actionEntries: what those actions queue. The **whole**
    ///   collection, not the truncated `rows` — see the delegate's own note.
    ///   Defaults to empty, which is right for every list that offers no
    ///   actions.
    /// - Parameter isReachable: whether the server behind this list answered.
    ///   `false` says so rather than reporting an empty library — see
    ///   `CarPlayContent.placeholderMessage`.
    static func update(
        _ template: CPListTemplate,
        for tab: CarPlayTab,
        rows: [CarPlayRow],
        isLoading: Bool,
        isReachable: Bool = true,
        actions: [CarPlayListAction] = [],
        actionEntries: [MediaEntry] = [],
        knownArtwork: ((CarPlayRow) -> UIImage?)? = nil,
        footnote: String? = nil,
        delegate: CarPlayTemplateDelegate
    ) {
        // A line of its own under everything else, never selectable: what a
        // free listener is told where the browse tabs would be. See
        // `CarPlayContent.libraryLockedMessage`.
        let footnoteSection: [CPListSection] = footnote.map { text in
            let item = CPListItem(text: text, detailText: nil)
            item.isEnabled = false
            return [CPListSection(items: [item])]
        } ?? []

        guard !rows.isEmpty else {
            // A driver cannot tell "nothing here" from "still loading" from
            // "your server isn't answering" unless it is said, and guessing
            // wrong makes them keep looking at the screen.
            let placeholder = CPListItem(
                text: CarPlayContent.placeholderMessage(
                    for: tab,
                    isLoading: isLoading,
                    isReachable: isReachable
                ),
                detailText: nil
            )
            placeholder.isEnabled = false
            template.updateSections([CPListSection(items: [placeholder])] + footnoteSection)
            return
        }

        let items = rows.map { row -> CPListItem in
            let item = CPListItem(text: row.title, detailText: row.subtitle)
            // Choosing a row either starts audio or opens the next list, and the
            // accessory is the only thing that says which before it is touched.
            item.accessoryType = row.isPlayable ? .none : .disclosureIndicator
            item.handler = { [weak delegate] _, completion in
                delegate?.didSelect(row, in: tab)
                completion()
            }

            // **A cover already resolved is set now, and starts nothing.**
            // Every call to this function builds fresh `CPListItem`s, so a
            // screen that refreshes itself — the Downloaded one, when a
            // transfer completes — would otherwise respawn a task per row each
            // time. `knownArtwork` is the caller's memo of what it has already
            // decoded.
            if let image = knownArtwork?(row) {
                item.setImage(image)
                return item
            }

            // Covers arrive after the list does. A car connects on a phone
            // network and blocking the whole template on artwork would leave the
            // screen empty for however long the slowest image takes.
            Task { [weak delegate, weak item] in
                guard let image = await delegate?.artwork(for: row) else { return }
                item?.setImage(image)
            }
            return item
        }

        guard !actions.isEmpty else {
            template.updateSections([CPListSection(items: items)] + footnoteSection)
            return
        }

        // Their own section, so the system draws a rule between "start this" and
        // "pick one of these" — a driver glancing at the top of the screen has
        // to be able to tell them apart without reading.
        //
        // The handler closes over `actionEntries`, which is the whole
        // collection. It used to close over `rows`, which is at most
        // `CarPlayContent.maximumRows` of it.
        let queued = actionEntries
        let actionItems = actions.map { action -> CPListItem in
            let item = CPListItem(text: action.title, detailText: nil)
            item.setImage(rowSymbol(action.symbolName))
            item.handler = { [weak delegate] _, completion in
                delegate?.didSelect(action: action, entries: queued, in: tab)
                completion()
            }
            return item
        }

        template.updateSections([
            CPListSection(items: actionItems),
            CPListSection(items: items)
        ] + footnoteSection)
    }

    /// The Now Playing screen.
    ///
    /// **The layout is Apple's and cannot be restyled.** No custom background,
    /// no font choices, no artwork frame — `CPNowPlayingTemplate` draws itself
    /// and a car's interface guidelines are not negotiable. What an app actually
    /// controls is three things, and this had none of them:
    ///
    /// 1. **The cover.** It is the whole visual identity of the screen — the
    ///    system blurs it into the background — and it comes from
    ///    `MPNowPlayingInfoCenter`, not from here. A music track playing with no
    ///    artwork drew a flat grey rectangle. See `NowPlayingPresenter`.
    /// 2. **The buttons.** Up to five, and the phone's player has controls the
    ///    car simply did not offer: speed for spoken audio, shuffle and repeat
    ///    for music.
    /// 3. **Up Next.** Disabled with a note saying the queue was a phone-side
    ///    concept. It has not been for some time — `PlaybackQueue` is the same
    ///    queue in both scenes.
    @MainActor
    static func nowPlaying(
        for controller: PlaybackController,
        delegate: CarPlayNowPlayingDelegate
    ) -> CPNowPlayingTemplate {
        let template = CPNowPlayingTemplate.shared
        configure(template, for: controller, delegate: delegate)
        return template
    }

    /// Brings the buttons and Up Next back into agreement with what is playing.
    ///
    /// Called again whenever playback changes, because the template is a
    /// singleton that outlives any one item: a book's speed button must not
    /// still be there once an album starts.
    ///
    /// **The buttons are replaced only when what they show changes** (C9):
    /// which set it is, and for music whether shuffle and repeat are on.
    @MainActor
    static func configure(
        _ template: some NowPlayingButtonHost,
        for controller: PlaybackController,
        delegate: CarPlayNowPlayingDelegate
    ) {
        configure(
            template,
            state: ButtonState(
                layout: ButtonLayout(controller.item?.kind),
                shuffled: controller.isShuffled,
                repeatMode: controller.repeatMode
            ),
            hasUpNext: !controller.queue.upNext.isEmpty,
            item: controller.item?.id.description,
            delegate: delegate
        )
    }

    /// The same, from the values alone, so a test can drive it without a
    /// player.
    @MainActor
    static func configure(
        _ template: some NowPlayingButtonHost,
        state: ButtonState,
        hasUpNext: Bool,
        item: String?,
        delegate: CarPlayNowPlayingDelegate
    ) {
        // Enabled only when there is something behind it. An Up Next button
        // opening an empty screen at 70mph is worse than no button.
        //
        // Each written only when it differs: every write to the template is
        // sent to the car, which redraws Now Playing for it, so writing the
        // same values on each shuffle press was part of the flicker (C9).
        let upNext = hasUpNext
        NowPlayingTrace.note("template.configure: upNext \(template.isUpNextButtonEnabled) -> \(upNext), title \"\(template.upNextTitle)\", albumArtist \(template.isAlbumArtistButtonEnabled), item \(item ?? "none")")
        if template.isUpNextButtonEnabled != upNext {
            NowPlayingTrace.note("template.isUpNextButtonEnabled written: \(upNext)")
            template.isUpNextButtonEnabled = upNext
        }
        let upNextTitle = String(localized: "Up next")
        if template.upNextTitle != upNextTitle {
            NowPlayingTrace.note("template.upNextTitle written")
            template.upNextTitle = upNextTitle
        }
        if template.isAlbumArtistButtonEnabled {
            NowPlayingTrace.note("template.isAlbumArtistButtonEnabled written: false")
            template.isAlbumArtistButtonEnabled = false
        }

        let key = ObjectIdentifier(template)
        if let installed = installedButtons[key], installed.state == state, installed.delegate === delegate {
            NowPlayingTrace.note("template buttons kept: \(String(describing: state))")
            return
        }
        NowPlayingTrace.note("template buttons replaced: \(String(describing: state)), had \(String(describing: installedButtons[key]?.state)), same delegate \(installedButtons[key]?.delegate === delegate)")
        installedButtons[key] = InstalledButtons(state: state, delegate: delegate)
        log.info("Now Playing buttons replaced: \(String(describing: state), privacy: .public)")
        template.updateNowPlayingButtons(buttons(for: state, delegate: delegate))
    }

    /// What the Now Playing buttons show: which set, and for music whether
    /// shuffle and repeat are lit.
    ///
    /// **Shuffle and repeat are image buttons, and carry their own lit state**
    /// (C9, the fourth round). As `CPNowPlayingShuffleButton` and
    /// `CPNowPlayingRepeatButton` they held no state: Apple's header says they
    /// "change their selected states depending on what your app reports", so
    /// every time the car redrew Now Playing it drew them in their default,
    /// unlit state until the reported state reached it. It redraws on play and
    /// pause, so shuffle went dark for about 150 milliseconds on every press
    /// of play (the developer's recording, 2026-10-03, at 20 frames a second),
    /// with nothing written by this app at all: three rounds of fixes had
    /// already stopped every write that was not a change. Only an image
    /// button's selected state is the app's own, and Spotify's shuffle, with
    /// three states the system button cannot draw, has to be one. The
    /// command centre is still told (`RemoteCommandBridge.syncModes`), for
    /// everything else that asks.
    struct ButtonState: Equatable, CustomStringConvertible {
        let layout: ButtonLayout
        let shuffled: Bool
        let repeatMode: RepeatMode

        init(layout: ButtonLayout, shuffled: Bool, repeatMode: RepeatMode) {
            self.layout = layout
            // Only music shows them, so a mode changing under a book is no
            // reason to redraw anything.
            self.shuffled = layout == .music && shuffled
            self.repeatMode = layout == .music ? repeatMode : .off
        }

        var description: String {
            layout == .music ? "music, shuffle \(shuffled), repeat \(repeatMode)" : String(describing: layout)
        }
    }

    /// Which buttons the Now Playing screen carries: none with nothing
    /// loaded, speed for spoken word, shuffle and repeat for music.
    enum ButtonLayout: Equatable {
        case none, spokenWord, music

        init(_ kind: MediaKind?) {
            guard let kind else { self = .none; return }
            self = kind.isSpokenWord ? .spokenWord : .music
        }
    }

    private struct InstalledButtons {
        let state: ButtonState
        weak var delegate: CarPlayNowPlayingDelegate?
    }

    /// What each template was last given, so an unchanged set is left alone.
    /// Keyed by template because the real one is a process-wide singleton and
    /// a test's stand-in is not.
    @MainActor private static var installedButtons: [ObjectIdentifier: InstalledButtons] = [:]

    /// The transport extras, split by what is playing — the same split the
    /// phone's player makes, and for the same reason: shuffling a book is
    /// meaningless, and 1.5× on an album is not what anyone wants.
    @MainActor
    static func buttons(
        for state: ButtonState,
        delegate: CarPlayNowPlayingDelegate
    ) -> [CPNowPlayingButton] {
        switch state.layout {
        case .none:
            return []
        case .spokenWord:
            return [
                CPNowPlayingPlaybackRateButton { [weak delegate] _ in
                    delegate?.cycleSpeed()
                }
            ]
        case .music:
            break
        }

        let shuffle = CPNowPlayingImageButton(
            image: symbol("shuffle", label: String(localized: "Shuffle"))
        ) { [weak delegate] _ in
            delegate?.toggleShuffle()
        }
        shuffle.isSelected = state.shuffled

        let repeating = CPNowPlayingImageButton(
            image: symbol(state.repeatMode == .one ? "repeat.1" : "repeat", label: String(localized: "Repeat"))
        ) { [weak delegate] _ in
            delegate?.cycleRepeat()
        }
        repeating.isSelected = state.repeatMode != .off
        return [shuffle, repeating]
    }

    /// A symbol for a Now Playing image button. The car recolours it, and
    /// scales down anything larger than `CPNowPlayingButtonMaximumImageSize`,
    /// so it is drawn generously and in plain black.
    @MainActor
    private static func symbol(_ name: String, label: String) -> UIImage {
        let configuration = UIImage.SymbolConfiguration(pointSize: 30, weight: .medium)
        let image = UIImage(systemName: name, withConfiguration: configuration) ?? UIImage()
        image.accessibilityLabel = label
        return image
    }

    /// The queue, as a list a driver can jump within.
    ///
    /// **Each row carries its queue slot, not its position in this list.** The
    /// template is built once and pushed; the audio keeps playing while the
    /// driver reads it, and every track boundary used to shift what each row
    /// meant, because the handler captured an offset that `jumpToUpNext`
    /// resolved as `position + 1 + offset`. Read the fourth row, glance at the
    /// road, tap it, get the fifth — silently, intermittently, and never on a
    /// desk. See `PlaybackQueue.upNextSlots`.
    @MainActor
    static func upNext(
        slots: [(index: Int, entry: MediaEntry)],
        delegate: CarPlayNowPlayingDelegate
    ) -> CPListTemplate {
        let items = slots.prefix(CarPlayContent.maximumRows).map { slot -> CPListItem in
            let item = CPListItem(
                text: CarPlayContent.trimmed(slot.entry.title),
                detailText: slot.entry.subtitle.map { CarPlayContent.trimmed($0) }
            )
            item.handler = { [weak delegate] _, completion in
                delegate?.jumpToQueueSlot(at: slot.index)
                completion()
            }
            return item
        }

        let template = CPListTemplate(title: String(localized: "Up next"), sections: [CPListSection(items: items)])
        return template
    }
}

/// The parts of `CPNowPlayingTemplate` that `configure` sets, so a test can
/// count how often the buttons are replaced without a car.
@MainActor
protocol NowPlayingButtonHost: AnyObject {
    var isUpNextButtonEnabled: Bool { get set }
    var upNextTitle: String { get set }
    var isAlbumArtistButtonEnabled: Bool { get set }
    func updateNowPlayingButtons(_ buttons: [CPNowPlayingButton])
}

extension CPNowPlayingTemplate: NowPlayingButtonHost {}

/// What the Now Playing screen can ask of the player.
///
/// Separate from `CarPlayTemplateDelegate` because it is a different
/// conversation: that one is about choosing something to play, this one is about
/// what is already playing.
@MainActor
protocol CarPlayNowPlayingDelegate: AnyObject {
    func toggleShuffle()
    func cycleRepeat()
    func cycleSpeed()
    /// Jumps to a queue slot by its index into `PlaybackQueue.entries` — not
    /// by an offset into Up Next, which goes stale as the queue advances.
    func jumpToQueueSlot(at entryIndex: Int)
}
#endif
