import Foundation
import QuietCastCore

#if canImport(CarPlay)
import CarPlay
import CoreMedia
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
    /// Resolves a cover, for a slot `side` points across. Returns `nil` when
    /// there is none, or when the server cannot be reached — a car often
    /// cannot. `id` is the row or collection the cover belongs to.
    func artwork(_ artwork: ArtworkRef, for id: MediaID, side: CGFloat) async -> UIImage?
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

    ///
    /// **Centred on one square, the same for every row.** The car sets a small
    /// image beside its title at the image's own width, and symbols differ:
    /// "Authors" (two people) is half as wide again as "Downloaded" (a circle),
    /// so every title on a tab's list started somewhere different (seen in the
    /// CarPlay simulator, 19 Oct 2026). A symbol larger than the square is
    /// scaled down to fit it.
    @MainActor
    static func rowSymbol(_ name: String, side: CGFloat = rowSymbolSide) -> UIImage? {
        let colour = UIColor.label.resolvedColor(with: carTraits)
        // Drawn at the size of its square: a header button's symbol at a
        // row's size would sit small in the middle of it.
        let base = UIImage(systemName: name, compatibleWith: carTraits)
        let sized = side == rowSymbolSide
            ? base
            : base?.applyingSymbolConfiguration(UIImage.SymbolConfiguration(pointSize: side * 0.6, weight: .medium))
        guard let symbol = sized?.withTintColor(colour, renderingMode: .alwaysOriginal) else { return nil }
        let fit = min(1, side / max(symbol.size.width, symbol.size.height))
        let size = CGSize(width: symbol.size.width * fit, height: symbol.size.height * fit)
        let format = UIGraphicsImageRendererFormat(for: carTraits)
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            symbol.draw(in: CGRect(origin: CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2), size: size))
        }
    }

    /// Wide enough for the widest row symbol at its own size (`person.2`,
    /// about 27 points), so none is shrunk.
    static let rowSymbolSide: CGFloat = 28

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
        header: CarPlayHeader? = nil,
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

        // Resume's first few are cards across the top, with at most one row
        // under them, or it is all rows: cards over a list that scrolls hang
        // the car's screen (`CarPlayContent.resumeLayout`, §3.108). Every
        // other list is all rows.
        let layout = tab == .resume
            ? CarPlayContent.resumeLayout(rows, hasFootnote: footnote != nil)
            : (cards: [], rows: rows)
        let cardSection: [CPListSection] = layout.cards.isEmpty ? [] : [
            CPListSection(items: [imageRow(title: nil, rows: layout.cards, style: .cards, in: tab, knownArtwork: knownArtwork, delegate: delegate)])
        ]

        let items = layout.rows.map { row -> CPListItem in
            let item = CPListItem(text: row.title, detailText: row.subtitle)
            // How far through, as the car's own bar under the row.
            if let heard = row.heard { item.playbackProgress = CGFloat(heard.fraction) }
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
                guard let image = await delegate?.artwork(row.artwork, for: row.id, side: listSide) else { return }
                item?.setImage(image)
            }
            return item
        }

        // The collection's own cover and name above its rows, with as many of
        // the actions as the car draws beside it; any it has no room for stay
        // rows, so none is lost (1.3 F7).
        var actions = actions
        if #available(iOS 26.4, *) {
            if let header {
                let shown = Array(actions.prefix(max(0, CPListTemplateDetailsHeader.maximumActionButtonCount)))
                template.listHeader = detailsHeader(header, actions: shown, entries: actionEntries, in: tab, delegate: delegate)
                actions.removeFirst(shown.count)
            } else if template.listHeader != nil {
                template.listHeader = nil
            }
        }

        guard !actions.isEmpty else {
            template.updateSections(cardSection + [CPListSection(items: items)] + footnoteSection)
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

        template.updateSections(cardSection + [
            CPListSection(items: actionItems),
            CPListSection(items: items)
        ] + footnoteSection)
    }

    // MARK: - The redesign (1.3 F7)

    /// A cover beside a row's title.
    @MainActor static var listSide: CGFloat { max(imageSize.width, imageSize.height) }

    /// A browse tab's first screen: its categories as buttons across the
    /// top, and under them a shelf of covers.
    ///
    /// It was a list of four or five words. The categories are still the
    /// way into the library, and still Core's (`CarPlayContent.rootLayout`),
    /// but a button with a symbol is found without reading, and the shelf
    /// puts something to play one tap from the tab: the same new albums,
    /// books and episodes the phone's Home opens on.
    @MainActor
    static func tabRoot(
        for tab: CarPlayTab,
        shelf: CarPlayShelf?,
        delegate: CarPlayTemplateDelegate
    ) -> CPListTemplate {
        let layout = rootLayout(for: tab)
        let buttons = layout.buttons.map { category, image in
            CPGridButton(titleVariants: [category.title], image: image) { [weak delegate] _ in
                delegate?.didSelect(category: category, in: tab)
            }
        }
        let template = CPListTemplate(
            title: tab.title,
            sections: [],
            assistantCellConfiguration: nil,
            headerGridButtons: buttons
        )
        template.tabTitle = tab.title
        template.tabImage = UIImage(systemName: tab.symbolName)
        updateTabRoot(template, for: tab, shelf: shelf, delegate: delegate)
        return template
    }

    /// Core's split of a tab's categories, with one more rule only this side
    /// can know: a category whose symbol could not be drawn has no button to
    /// be, so it stays a row rather than disappearing.
    @MainActor
    private static func rootLayout(for tab: CarPlayTab) -> (buttons: [(CarPlayCategory, UIImage)], rows: [CarPlayCategory]) {
        let layout = CarPlayContent.rootLayout(
            for: tab,
            buttonLimit: Int(CPListTemplate.maximumHeaderGridButtonCount)
        )
        let size = CPListTemplate.maximumGridButtonImageSize
        let side = min(size.width, size.height) > 0 ? min(size.width, size.height) : 44
        var buttons: [(CarPlayCategory, UIImage)] = []
        var rows: [CarPlayCategory] = []
        for category in layout.buttons {
            if let image = rowSymbol(category.symbolName, side: side) {
                buttons.append((category, image))
            } else {
                rows.append(category)
            }
        }
        return (buttons, rows + layout.rows)
    }

    /// Fills in what is under a browse tab's buttons: the shelf once the
    /// server has answered, and any category the car had no button for.
    @MainActor
    static func updateTabRoot(
        _ template: CPListTemplate,
        for tab: CarPlayTab,
        shelf: CarPlayShelf?,
        knownArtwork: ((CarPlayRow) -> UIImage?)? = nil,
        delegate: CarPlayTemplateDelegate
    ) {
        var sections: [CPListSection] = []
        if let shelf, !shelf.rows.isEmpty {
            sections.append(CPListSection(items: [
                imageRow(title: shelf.title, rows: shelf.rows, style: .covers, in: tab, knownArtwork: knownArtwork, delegate: delegate)
            ]))
        }
        let rows = rootLayout(for: tab).rows.map { category -> CPListItem in
            let item = CPListItem(text: category.title, detailText: nil)
            item.accessoryType = .disclosureIndicator
            item.setImage(rowSymbol(category.symbolName))
            item.handler = { [weak delegate] _, completion in
                delegate?.didSelect(category: category, in: tab)
                completion()
            }
            return item
        }
        if !rows.isEmpty { sections.append(CPListSection(items: rows)) }
        template.updateSections(sections)
    }

    enum ImageRowStyle {
        /// A cover with its title and a line under it: a shelf.
        case covers
        /// A card per item, with how far through it is: Resume.
        case cards
    }

    /// A row of covers, each one choosable.
    ///
    /// Every element needs an image the moment it is made, and a cover
    /// arrives later, so each starts on a plain ground and is given its
    /// cover when it comes. The elements are handed back to the row then,
    /// which is what makes the car draw the change.
    @MainActor
    static func imageRow(
        title: String?,
        rows: [CarPlayRow],
        style: ImageRowStyle,
        in tab: CarPlayTab,
        knownArtwork: ((CarPlayRow) -> UIImage?)?,
        delegate: CarPlayTemplateDelegate
    ) -> CPListImageRowItem {
        let item: CPListImageRowItem
        let side: CGFloat
        switch style {
        case .covers:
            let size = CPListImageRowItemRowElement.maximumImageSize
            side = max(size.width, size.height) > 0 ? max(size.width, size.height) : 120
            let made = rows.map { row in
                CPListImageRowItemRowElement(
                    image: knownArtwork?(row).map(squared) ?? placeholder(side: side),
                    title: row.title,
                    subtitle: CarPlayContent.coverDetail(for: row)
                )
            }
            item = CPListImageRowItem(text: title, elements: made, allowsMultipleLines: false)
        case .cards:
            let size = CPListImageRowItemCardElement.maximumImageSize
            side = max(size.width, size.height) > 0 ? max(size.width, size.height) : 120
            let made = rows.map { row in card(for: row, image: knownArtwork?(row), side: side) }
            item = CPListImageRowItem(text: title, cardElements: made, allowsMultipleLines: false)
        }

        let chosen = rows
        item.listImageRowHandler = { [weak delegate] _, index, completion in
            if chosen.indices.contains(index) { delegate?.didSelect(chosen[index], in: tab) }
            completion()
        }
        // The cell around the covers is not a choice of its own.
        item.handler = { _, completion in completion() }

        for (index, row) in rows.enumerated() where knownArtwork?(row) == nil {
            Task { [weak delegate, weak item] in
                guard let image = await delegate?.artwork(row.artwork, for: row.id, side: side),
                      let item, item.elements.indices.contains(index) else { return }
                var elements = item.elements
                switch style {
                case .covers:
                    setCover(image, on: elements[index])
                case .cards:
                    // **A card is replaced, not changed.** Given a new
                    // picture in place, a card went on drawing the ground
                    // it was made with: seen in the CarPlay Simulator on
                    // 2026-11-14, three Resume cards with no covers beside
                    // shelves and a header whose covers had all arrived.
                    elements[index] = card(for: row, image: image, side: side)
                }
                item.elements = elements
            }
        }
        return item
    }

    /// One Resume card: the cover as a rounded square, with the title and
    /// what is left on the card's own ground beneath it. How far through it
    /// is, is drawn on the cover, as the phone's own cards draw it.
    ///
    /// **Neither of iOS 26.4's two offers**, each tried in the CarPlay
    /// Simulator on 2026-11-14:
    ///
    /// - A thumbnail card fills the whole card with the picture and the car
    ///   writes the title and a progress bar straight over it. Over a real
    ///   cover, which is mostly lettering, neither could be read.
    /// - A `playbackConfiguration` makes the car draw a play glyph and a bar
    ///   on the second line, then this card's line, then " · " and a time of
    ///   its own, in room for two or three characters: "18…", then with an
    ///   empty line "· 1…", and with none at all the title itself was moved
    ///   down there as "Ha…".
    @MainActor
    private static func card(for row: CarPlayRow, image: UIImage?, side: CGFloat) -> CPListImageRowItemCardElement {
        let cover = image.map(squared) ?? placeholder(side: side)
        return CPListImageRowItemCardElement(
            image: row.heard.map { marked(cover, heard: $0.fraction) } ?? cover,
            showsImageFullHeight: false,
            title: row.title,
            subtitle: CarPlayContent.coverDetail(for: row),
            tintColor: nil
        )
    }

    /// A square cover with a progress bar along its foot.
    @MainActor
    static func marked(_ cover: UIImage, heard fraction: Double) -> UIImage {
        let size = cover.size
        guard size.width > 0, size.height > 0 else { return cover }
        let format = UIGraphicsImageRendererFormat(for: carTraits)
        format.scale = cover.scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            cover.draw(in: CGRect(origin: .zero, size: size))
            // Edge to edge, as `QuietArtwork` draws it on the phone. A thin
            // inset bar was lost against a busy cover (CarPlay Simulator,
            // 2026-11-14): the track could not be seen at all.
            let height = max(4, size.height * 0.05)
            let track = CGRect(x: 0, y: size.height - height, width: size.width, height: height)
            UIColor.black.withAlphaComponent(0.6).setFill()
            UIRectFillUsingBlendMode(track, .normal)
            UIColor.white.setFill()
            UIRectFill(CGRect(x: 0, y: track.minY, width: max(height, track.width * min(1, max(0, fraction))), height: height))
        }
    }

    @MainActor
    private static func setCover(_ image: UIImage, on element: CPListImageRowItemElement) {
        element.image = squared(image)
    }

    /// The top of a collection's screen: its cover, its name, and Play and
    /// Shuffle as buttons. See `CarPlayHeader`.
    @available(iOS 26.4, *)
    @MainActor
    private static func detailsHeader(
        _ header: CarPlayHeader,
        actions: [CarPlayListAction],
        entries: [MediaEntry],
        in tab: CarPlayTab,
        delegate: CarPlayTemplateDelegate
    ) -> CPListTemplateDetailsHeader {
        let buttonSize = CPListTemplateDetailsHeader.maximumActionButtonSize
        let buttonSide = min(buttonSize.width, buttonSize.height) > 0 ? min(buttonSize.width, buttonSize.height) : 44
        let buttons = actions.map { action -> CPButton in
            let button = CPButton(image: rowSymbol(action.symbolName, side: buttonSide) ?? UIImage()) { [weak delegate] _ in
                delegate?.didSelect(action: action, entries: entries, in: tab)
            }
            button.title = action.title
            return button
        }
        let side: CGFloat = 240
        let details = CPListTemplateDetailsHeader(
            thumbnail: CPThumbnailImage(image: placeholder(side: side, portrait: header.id.kind == .audiobook)),
            title: header.title,
            subtitle: header.subtitle,
            actionButtons: buttons
        )
        // The car's own wash of the cover behind the header, light and dark.
        details.wantsAdaptiveBackgroundStyle = true
        Task { [weak delegate, weak details] in
            guard let image = await delegate?.artwork(header.artwork, for: header.id, side: side) else { return }
            details?.thumbnail = CPThumbnailImage(image: image)
        }
        return details
    }

    /// What stands in for a cover until it arrives, or for good when there
    /// is none: a plain rounded ground in the car's own fill colour.
    @MainActor
    static func placeholder(side: CGFloat, portrait: Bool = false) -> UIImage {
        let size = CGSize(width: portrait ? side * 2 / 3 : side, height: side)
        let key = "\(Int(size.width))x\(Int(size.height))-\(carTraits.userInterfaceStyle.rawValue)"
        if let made = placeholders[key] { return made }
        let colour = UIColor.secondarySystemFill.resolvedColor(with: carTraits)
        let format = UIGraphicsImageRendererFormat(for: carTraits)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            colour.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: side * 0.08).fill()
        }
        placeholders[key] = image
        return image
    }

    @MainActor private static var placeholders: [String: UIImage] = [:]

    /// A cover that is not square, centred on a clear square. A slot the car
    /// sizes itself is square, and it resizes whatever it is given to fit:
    /// a book's cover handed over as it is comes out stretched.
    @MainActor
    static func squared(_ image: UIImage) -> UIImage {
        let width = image.size.width, height = image.size.height
        guard width > 0, height > 0, abs(width - height) > 1 else { return image }
        let side = max(width, height)
        let format = UIGraphicsImageRendererFormat(for: carTraits)
        format.scale = image.scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            image.draw(in: CGRect(x: (side - width) / 2, y: (side - height) / 2, width: width, height: height))
        }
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
    /// Core's (`NowPlayingButtonLayout`), which Android Auto uses too.
    typealias ButtonLayout = NowPlayingButtonLayout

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
