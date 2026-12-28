import XCTest

/// Drives the real app the way a person does: by what is written on screen.
///
/// Nothing here reaches into the app. There are no accessibility identifiers,
/// no test-only launch arguments that change behaviour, and no demo mode, so
/// what these tests prove is what a reviewer or a new listener would meet.
/// The only arguments passed are the system's own (language and locale), so a
/// label read here is the label drawn.
@MainActor
struct QuietCastRobot {
    let app: XCUIApplication
    let test: XCTestCase

    /// The language the run is in. British English unless `QC_UI_LANGUAGE`
    /// says otherwise; the tour is run in German to find English left behind.
    static var language: String {
        let value = ProcessInfo.processInfo.environment["QC_UI_LANGUAGE"] ?? ""
        return value.isEmpty ? "en-GB" : value
    }

    static var isEnglish: Bool { language.hasPrefix("en") }

    /// Arabic lays the app out from the right: the first cover in a grid is
    /// the right-hand one.
    static var isRightToLeft: Bool { language.hasPrefix("ar") }

    /// Set by a run at an accessibility text size (`QC_UI_LARGE_TEXT=1`),
    /// where a player is allowed to scroll: the design says so, and the
    /// alternative is type too small for the person who asked for it.
    static var isLargeText: Bool {
        ProcessInfo.processInfo.environment["QC_UI_LARGE_TEXT"] == "1"
    }

    init(test: XCTestCase, extraArguments: [String] = []) {
        self.test = test
        let app = XCUIApplication()
        let language = Self.language
        app.launchArguments += [
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", language.replacingOccurrences(of: "-", with: "_"),
            // The simulator plays through the Mac's speakers (AVQueuePlayerEngine).
            "-quietcastMuted"
        ]
        app.launchArguments += extraArguments
        self.app = app
    }

    // MARK: - Waiting

    /// Waits for an element, and fails with what was on screen if it never
    /// comes. A UI test that only says "not found" is no use from a log.
    @discardableResult
    func wait(
        for element: XCUIElement,
        _ what: String,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        if element.appears(within: timeout) { return true }
        shot("FAILED-\(what.replacingOccurrences(of: " ", with: "-"))")
        dumpHierarchy("FAILED-\(what.replacingOccurrences(of: " ", with: "-"))")
        XCTFail("Never appeared: \(what). On screen: \(visibleText())", file: file, line: line)
        return false
    }

    /// The whole accessibility tree, written beside the screenshots. The
    /// one-line failure message says what was on screen; this says how the
    /// system describes it, which is what a query has to match.
    func dumpHierarchy(_ name: String) {
        guard let directory = Self.shotDirectory else { return }
        try? app.debugDescription.write(
            to: directory.appendingPathComponent("\(name).txt"),
            atomically: true,
            encoding: .utf8
        )
    }

    func waitToVanish(
        _ element: XCUIElement,
        _ what: String,
        timeout: TimeInterval = 30,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let gone = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: gone, object: element)
        let result = XCTWaiter().wait(for: [expectation], timeout: timeout)
        if result != .completed {
            shot("FAILED-still-showing-\(what.replacingOccurrences(of: " ", with: "-"))")
            XCTFail("Still on screen: \(what). On screen: \(visibleText())", file: file, line: line)
        }
    }

    /// The first screenful of text, for a failure message.
    func visibleText(limit: Int = 40) -> String {
        // From one snapshot, so an element leaving the screen between the
        // count and the read cannot turn the report itself into the failure.
        guard let snapshot = try? app.snapshot() else { return "(no snapshot)" }
        var labels: [String] = []
        func walk(_ element: any XCUIElementSnapshot) {
            if labels.count >= limit * 2 { return }
            if !element.label.isEmpty, element.elementType == .staticText || element.elementType == .button {
                labels.append(element.label)
            }
            element.children.forEach(walk)
        }
        walk(snapshot)
        return labels.joined(separator: " | ")
    }

    func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Waits until the screen has stopped changing and nothing on it is
    /// loading, but never longer than `limit`: a page photographed as soon as
    /// it is ready, rather than after a guess at how long that takes. The
    /// tour waited by the clock, 201 seconds of it, most of it on pages that
    /// had long since loaded (2026-10-18).
    ///
    /// "Stopped changing" ignores positions and times (`0:29`, `-2:19`, "40%
    /// through"), which move every second while something plays, and the
    /// frames a scrolling title moves through. A spinner, or a loading
    /// placeholder's words in any of the app's languages, keeps it waiting.
    func settle(upTo limit: TimeInterval, quiet: TimeInterval = 0.7) {
        let deadline = Date().addingTimeInterval(limit)
        var last = ""
        var unchangedSince = Date()
        pause(0.3)
        while Date() < deadline {
            let now = screenSignature()
            if now == nil || now != last {
                last = now ?? ""
                unchangedSince = Date()
            } else if Date().timeIntervalSince(unchangedSince) >= quiet {
                return
            }
            pause(0.2)
        }
    }

    /// What is written on screen, or nil while anything on it is loading.
    private func screenSignature() -> String? {
        guard let snapshot = try? app.snapshot() else { return nil }
        var labels: [String] = []
        var loading = false
        func walk(_ element: any XCUIElementSnapshot) {
            if element.elementType == .activityIndicator { loading = true }
            let label = element.label
            if !label.isEmpty {
                if Self.loadingWords.contains(where: label.contains) { loading = true }
                if label.range(of: #"\d:\d\d|\d+ ?%"#, options: .regularExpression) == nil {
                    labels.append(label)
                }
            }
            element.children.forEach(walk)
        }
        walk(snapshot)
        return loading ? nil : labels.joined(separator: "\u{1F}")
    }

    /// A loading placeholder's words (`quietSkeleton`: "Loading %@", "Loading
    /// playlists", "Loading your library", "Searching") in every language,
    /// from the catalogue on 2026-10-18. Dutch "Zoeken" is left out: it is
    /// also the Search tab's name, which would keep every Dutch wait waiting
    /// to its limit. A word missing here costs only speed: the wait falls
    /// back to the screen having stopped changing.
    private static let loadingWords = [
        "Loading", "Searching",
        "تحميل", "البحث", "wird geladen", "werden geladen", "Suche läuft",
        "Cargando", "Buscando", "Chargement", "Recherche en cours",
        "Caricamento", "Ricerca in corso", " laden", "Carregando",
        "yükleniyor", "Aranıyor",
    ]

    // MARK: - Finding

    func button(_ label: String) -> XCUIElement {
        app.buttons[label].firstMatch
    }

    func button(startingWith prefix: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    func button(containing text: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    func text(_ label: String) -> XCUIElement {
        app.staticTexts[label].firstMatch
    }

    func text(containing text: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// A text field by what it is called. SwiftUI reports a field's title as
    /// its label on some releases and as its placeholder on others, so both
    /// are accepted.
    func field(labelled label: String, among query: XCUIElementQuery) -> XCUIElement {
        query.matching(
            NSPredicate(format: "label == %@ OR placeholderValue == %@", label, label)
        ).firstMatch
    }

    /// A simulator that has never shown a keyboard draws a "slide to type"
    /// tutorial over the lower half of the screen the first time one appears,
    /// and it swallows taps meant for whatever is underneath.
    func dismissKeyboardTutorialIfShown() {
        let tutorial = text(containing: "Speed up your typing")
        guard tutorial.appears(within: 2) else { return }
        // Its own Continue, which at this moment is the only one on screen.
        button("Continue").tap()
        pause(0.5)
    }

    /// iOS offers to keep a password that has just been used ("Save
    /// Password?"), over whatever the app shows next. It is the system's
    /// prompt, not the app's, and a reviewer will meet it too; "Not Now" is
    /// the answer that changes nothing.
    ///
    /// It can arrive several seconds after the form that caused it has gone,
    /// so it is looked for again before the next thing is tapped: once, it
    /// came up after a three second wait had given up, and swallowed the tap
    /// meant for the second server's row (2026-10-03).
    func dismissSavePasswordPromptIfShown(timeout: TimeInterval = 3) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            for candidate in [app.buttons["Not Now"].firstMatch, springboard.buttons["Not Now"].firstMatch]
            where candidate.exists {
                candidate.tap()
                pause(0.8)
                return
            }
            pause(0.25)
        } while Date() < deadline
    }

    // MARK: - Getting about, in any language

    /// The words the sign-in path needs. That path only ever runs in English;
    /// everything else on the tour is found by symbol or position.
    func word(_ english: String) -> String { english }

    /// Music, Audiobooks or Podcasts, by position.
    ///
    /// **Not until all three are there.** A tab is offered as its server
    /// connects, so for the first moments of a launch the control can hold
    /// two, and position 1 is then Podcasts: the tour's "book" stop
    /// photographed a podcast, and passed (the baseline of 2026-12-28).
    func selectLibrary(tab index: Int) {
        let control = app.segmentedControls.firstMatch
        guard control.appears(within: 8) else { return }
        // 25 seconds: the demo Audiobookshelf server was still connecting
        // at 12, and a dark lane failed "not on Audiobooks" (2026-12-28).
        let deadline = Date().addingTimeInterval(25)
        while control.buttons.count < 3, Date() < deadline { pause(0.4) }
        let segment = control.buttons.element(boundBy: index)
        guard segment.appears(within: 8) else { return }
        segment.tap()
        pause(1.2)
    }

    /// Whether the Library is showing the tab at `index`.
    func isShowingLibrary(tab index: Int) -> Bool {
        let control = app.segmentedControls.firstMatch
        return control.buttons.count == 3 && control.buttons.element(boundBy: index).isSelected
    }

    // MARK: - The player's actions (1.4)

    /// The row of at most four actions under the transport.
    var playerActions: XCUIElement { app.otherElements["player.actions"] }

    /// One of the row's controls, by its symbol.
    func playerAction(_ identifier: String) -> XCUIElement {
        playerActions.buttons.matching(identifier: identifier).firstMatch
    }

    /// Opens More, the last of the row. At the largest text sizes the
    /// player scrolls, so it is brought on to the screen first.
    @discardableResult
    func openPlayerMore(file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let more = app.buttons["player.more"]
        guard more.appears(within: 5) else {
            XCTFail("The player has no More", file: file, line: line)
            return false
        }
        for _ in 0..<3 where !more.isHittable {
            // From the titles, which keep no drag for themselves.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)))
            pause(1)
        }
        guard more.isHittable else {
            XCTFail("More could not be brought on to the screen", file: file, line: line)
            return false
        }
        more.tap()
        pause(1)
        return true
    }

    /// An item of More's menu, by its identifier (`more.speed`, and so on).
    /// **By its symbol, not its identifier.** An item of a menu reaches a
    /// test with no identifier, whatever the view gave it; the image in it
    /// keeps its symbol's name, which is the same in every language
    /// (measured 2026-12-28: every `more.` identifier came back empty).
    func moreItem(_ identifier: String) -> XCUIElement {
        let symbols = Self.moreSymbols[identifier] ?? [identifier]
        let items = app.collectionViews.firstMatch.buttons
        // The menu is still opening when it is first asked about.
        for attempt in 0..<6 {
            for symbol in symbols {
                let item = items.containing(.image, identifier: symbol).firstMatch
                if item.exists { return item }
            }
            // At an accessibility text size the system draws a menu with
            // no images at all (seen in the large tour, 2026-12-28), and
            // then the only thing left to go by is the item's words.
            if Self.isLargeText, Self.isEnglish {
                for words in Self.moreWords[identifier] ?? [] {
                    let item = items.matching(NSPredicate(format: "label BEGINSWITH %@", words)).firstMatch
                    if item.exists { return item }
                }
            }
            if attempt < 5 { pause(0.5) }
        }
        return items.containing(.image, identifier: symbols[0]).firstMatch
    }

    /// Whether `moreItem` can find anything: not in another language at an
    /// accessibility text size, where a menu's items have neither an
    /// identifier nor an image. A test asks before asserting on one.
    static var canFindMoreItems: Bool { !isLargeText || isEnglish }

    private static let moreWords: [String: [String]] = [
        "more.speed": ["Speed"],
        "more.addToPlaylist": ["Add to playlist"],
        "more.lyrics": ["Lyrics"],
        "more.download": ["Download", "Remove download"],
        "more.addBookmark": ["Add bookmark"],
        "more.bookmarks": ["Bookmarks"],
        "more.markPlayed": ["Mark played", "Mark unplayed"]
    ]

    /// The symbols `PlayerActionsBand` gives each of More's items; an item
    /// with two states has two, and a symbol may come back under the name
    /// the system now gives it.
    private static let moreSymbols: [String: [String]] = [
        "more.speed": ["gauge.with.dots.needle.50percent"],
        "more.addToPlaylist": ["text.badge.plus"],
        "more.lyrics": ["quote.bubble"],
        "more.download": ["arrow.down.circle", "trash"],
        "more.addBookmark": ["bookmark"],
        "more.bookmarks": ["list.bullet.page", "list.bullet.rectangle.portrait"],
        "more.markPlayed": ["checkmark.circle", "arrow.counterclockwise.circle"]
    ]

    /// What a test can see of an open menu: each button's identifier, label
    /// and the identifiers of the images in it, beside the pictures.
    func noteMenu(_ name: String) {
        guard let directory = Self.shotDirectory else { return }
        var lines: [String] = []
        for button in app.collectionViews.buttons.allElementsBoundByIndex where button.exists {
            let images = button.images.allElementsBoundByIndex.map(\.identifier).joined(separator: ",")
            lines.append("[\(button.identifier)] \(button.label) images=\(images)")
        }
        try? lines.joined(separator: "\n").write(
            to: directory.appendingPathComponent("\(name).menu.txt"), atomically: true, encoding: .utf8
        )
    }

    /// Puts More's menu away without choosing from it.
    func closeMenu() {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.09)).tap()
        pause(1)
    }

    /// Opens the Output sheet from the player's bar.
    @discardableResult
    func openOutput(file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let output = app.buttons["player.output"]
        guard output.appears(within: 5), output.isHittable else {
            XCTFail("The player's bar has no Output", file: file, line: line)
            return false
        }
        output.tap()
        pause(1.5)
        return true
    }

    /// The row of filter chips under the Library's tabs: the one short,
    /// horizontal scroll view on the screen.
    private var filterChips: XCUIElement? {
        app.scrollViews.allElementsBoundByIndex.first { view in
            view.exists && view.frame.height > 0 && view.frame.height < 80
        }
    }

    func selectLibrary(filter index: Int) {
        guard let chips = filterChips else { return }
        let chip = chips.buttons.element(boundBy: index)
        guard chip.appears(within: 5) else { return }
        // The chips scroll sideways, and at a large text size the later ones
        // start off the screen, where a tap has no point to land on. Judged by
        // the frame: asking an off-screen element whether it is hittable is
        // itself an error.
        let screen = app.windows.firstMatch.frame
        var attempts = 0
        while attempts < 4, chip.frame.maxX > screen.maxX - 8 || chip.frame.minX < screen.minX + 8 {
            if chip.frame.maxX > screen.maxX - 8 { chips.swipeLeft() } else { chips.swipeRight() }
            pause(0.8)
            attempts += 1
        }
        chip.tap()
        pause(1.2)
    }

    /// The first cover in the Library's grid (or the first row of its list):
    /// just under the filter chips.
    func tapFirstCover(column: Int = 0) {
        firstCover(column: column).tap()
    }

    /// A long press on that cover, for its menu: in a grid the menu is the
    /// only way to those actions and nothing on screen says it is there.
    func pressFirstCover(column: Int = 0) {
        firstCover(column: column).press(forDuration: 1.2)
        pause(1.0)
    }

    private func firstCover(column: Int) -> XCUICoordinate {
        // From the window's own origin, not the screen's: on an iPad the
        // iPhone app's window sits part way across the screen, and a tap
        // measured from the corner landed beside it (pre-submission
        // hardening R4).
        let window = app.windows.firstMatch.frame
        let width = window.width
        let top = filterChips?.frame.maxY ?? (window.minY + 300)
        // Columns counted in reading order, so "the first cover" is the same
        // album in Arabic as in English.
        let fromLeft = Self.isRightToLeft ? 1 - column : column
        let x = window.minX + (fromLeft == 0 ? width * 0.27 : width * 0.73)
        return app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: x, dy: top + 96))
    }

    /// The page's own Play button, as opposed to the mini player's: both
    /// carry the same symbol, and the page's is the wide one.
    func pagePlayButton() -> XCUIElement? {
        // By the symbol inside it as well as by its words: "Play" and
        // "Resume" are English, and in Arabic the only match was the mini
        // player's own button, which played the wrong thing.
        let named = app.buttons.matching(
            NSPredicate(format: "identifier == 'play.fill' OR label == 'Play' OR label == 'Resume'")
        ).allElementsBoundByIndex
        let drawn = app.buttons.containing(.image, identifier: "play.fill").allElementsBoundByIndex
        let candidates = (named + drawn).filter { $0.exists && $0.isHittable }
        return candidates.max { $0.frame.width < $1.frame.width }
    }

    var isPushed: Bool {
        app.navigationBars.buttons["BackButton"].firstMatch.exists
    }

    func goBack() {
        let back = app.navigationBars.buttons["BackButton"].firstMatch
        guard back.appears(within: 4) else { return }
        back.tap()
        pause(1.2)
    }

    func scrollDown() {
        app.swipeUp(velocity: .slow)
        pause(1.5)
    }

    func scrollUp() {
        app.swipeDown(velocity: .slow)
        pause(1.5)
    }

    @discardableResult
    func tapIfPresent(_ element: XCUIElement, timeout: TimeInterval = 4) -> Bool {
        guard element.appears(within: timeout), element.isHittable else { return false }
        element.tap()
        return true
    }

    /// Opens the full player from the mini player, which is found by its
    /// transport button: the title beside it is the part that opens.
    @discardableResult
    func openPlayer() -> Bool {
        let transport = app.buttons.matching(
            NSPredicate(format: "identifier == 'pause.fill' OR identifier == 'play.fill'")
        ).allElementsBoundByIndex.last { $0.exists && $0.frame.width < 60 }
        guard let transport else {
            shot("FAILED-no-mini-player")
            XCTFail("The mini player never appeared")
            return false
        }
        // The title is beside the transport, on whichever side the language
        // puts it: to its left in English, to its right in Arabic, where the
        // whole bar is mirrored. Tapping 140pt to the left regardless tapped
        // off the screen in Arabic, and the stop ended early without a word.
        let screen = app.windows.firstMatch.frame
        let isMirrored = transport.frame.midX < screen.midX
        let x = isMirrored ? transport.frame.maxX + 140 : transport.frame.minX - 140
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: x, dy: transport.frame.midY))
            .tap()
        let opened = app.buttons.matching(identifier: "chevron.down").firstMatch.appears(within: 8)
        if !opened {
            shot("FAILED-player-did-not-open")
            XCTFail("Tapping the mini player did not open the player")
        }
        return opened
    }

    func closePlayer() {
        tapIfPresent(app.buttons.matching(identifier: "chevron.down").firstMatch)
        pause(1.5)
    }

    /// Stops the audio, so a tour does not leave a simulator playing.
    func pausePlayback() {
        let pause = app.buttons.matching(identifier: "pause.fill").firstMatch
        if pause.exists, pause.isHittable { pause.tap() }
        self.pause(0.8)
    }

    /// Puts away a sheet that covers part of the screen, by touching what is
    /// left showing above it.
    func dismissSheet() {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.11)).tap()
        pause(1.5)
    }

    /// For something presented with no back button: a system sheet, a share
    /// sheet, a review prompt.
    func dismissAnythingPresented() {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)).tap()
        pause(1.2)
    }

    /// Whether the player is the five bands it is meant to be, every control
    /// in it can be used, and, where the design says so, the whole of it is
    /// on screen without scrolling (1.4, the quiet player).
    ///
    /// **It never counts rows.** A band is a kind of thing (titles, status,
    /// scrubber, transport, actions), and the actions may be one row or two:
    /// two rows that stay readable at a large text size are right.
    ///
    /// - At every size: the five bands exist; the actions are at most four
    ///   and end in More; nothing is left over from the busier player; each
    ///   control of the transport and the actions is at least 44 points each
    ///   way; none overlaps another.
    /// - At ordinary sizes: one row of actions, ending above the home
    ///   indicator, nothing scrolling.
    /// - At accessibility sizes: fitting is asserted on a 6.3 inch phone in
    ///   English, where the book player ran 41 points off the screen (915 of
    ///   874). Anywhere smaller or wordier, scrolling is recorded, not failed.
    func assertPlayerIsUsable(_ which: String, file: StaticString = #filePath, line: UInt = #line) {
        let actions = playerActions
        guard actions.appears(within: 5) else {
            XCTFail("The \(which) player has no row of actions to measure", file: file, line: line)
            return
        }
        let screen = app.windows.firstMatch.frame
        var notes: [String] = []

        // Structure.
        let bands = ["player.titles", "player.status", "player.scrubber", "player.transport", "player.actions"]
        for band in bands {
            XCTAssertTrue(app.otherElements[band].exists, "The \(which) player has no \(band)", file: file, line: line)
        }
        // A menu is two buttons to a test, one inside the other in the same
        // frame, and only the outer has the identifier: the first at each
        // frame is the control (measured 2026-12-28, "5 actions").
        var seen: [CGRect] = []
        let actionButtons = actions.buttons.allElementsBoundByIndex.filter(\.exists).filter { button in
            let frame = button.frame
            if seen.contains(where: { $0.insetBy(dx: -1, dy: -1).contains(frame) }) { return false }
            seen.append(frame)
            return true
        }
        XCTAssertLessThanOrEqual(actionButtons.count, 4, "The \(which) player has \(actionButtons.count) actions", file: file, line: line)
        XCTAssertGreaterThanOrEqual(actionButtons.count, 2, "The \(which) player's actions were not found", file: file, line: line)
        XCTAssertEqual(actionButtons.last?.identifier, "player.more", "The \(which) player's last action is not More", file: file, line: line)
        XCTAssertTrue(app.buttons["player.output"].exists, "The \(which) player's bar has no Output", file: file, line: line)
        XCTAssertFalse(
            app.navigationBars.buttons.matching(identifier: "ellipsis").firstMatch.exists,
            "The \(which) player's bar still has its own More", file: file, line: line
        )
        XCTAssertFalse(app.buttons["player.chapter"].exists, "The chapter's name is still drawn as a control", file: file, line: line)

        // Usable.
        let transport = app.otherElements["player.transport"].buttons.allElementsBoundByIndex.filter(\.exists)
        let controls = transport + actionButtons
        for control in controls {
            let frame = control.frame
            if frame.width < 43.5 || frame.height < 43.5 {
                XCTFail(
                    "\(control.identifier) in the \(which) player is \(Int(frame.width)) by \(Int(frame.height)) points",
                    file: file, line: line
                )
            }
        }
        for (index, one) in controls.enumerated() {
            for other in controls.dropFirst(index + 1)
            where one.frame.insetBy(dx: 0.5, dy: 0.5).intersects(other.frame.insetBy(dx: 0.5, dy: 0.5)) {
                XCTFail("\(one.identifier) and \(other.identifier) overlap in the \(which) player", file: file, line: line)
            }
        }

        // Fits. The word under each round control is hidden from
        // accessibility, which has the control's label, so it is not in the
        // frame: 4pt of gap and a line of the smallest type. At an
        // accessibility size the word is inside the control.
        let rows = Set(actionButtons.map { Int($0.frame.minY.rounded()) }).count
        let lowest = actionButtons.map(\.frame.maxY).max() ?? 0
        let foot = lowest + (Self.isLargeText ? 0 : 18)
        // The home indicator's strip, which content should stay clear of. A
        // phone with a home button (the iPhone SE, 667pt) has no indicator,
        // and there the row only has to be on the screen with some air under
        // it: holding it to 30pt called a player that fitted a failure.
        let hasHomeButton = screen.height <= 700
        let limit = screen.maxY - (hasHomeButton ? 8 : 30)
        let fits = foot <= limit
        notes.append("\(which) player: last control ends at \(Int(foot)) of \(Int(screen.maxY))pt")
        notes.append("actions: \(actionButtons.count) in \(rows) row(s)")
        for button in actionButtons {
            let frame = button.frame
            notes.append("  [\(button.identifier)] \(button.label): \(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))")
        }
        notes.append(fits ? "fits without scrolling" : "scrolls")
        // On the screen and not under anything, when it is meant to be.
        if fits {
            for control in controls where control.isEnabled && !control.isHittable {
                XCTFail("\(control.identifier) in the \(which) player cannot be tapped", file: file, line: line)
            }
        }

        let report = notes.joined(separator: "\n")
        let attachment = XCTAttachment(string: report)
        attachment.name = "player-fit-\(which)"
        attachment.lifetime = .keepAlways
        test.add(attachment)
        if let directory = Self.shotDirectory {
            try? report.write(
                to: directory.appendingPathComponent("player-fit-\(which).txt"),
                atomically: true,
                encoding: .utf8
            )
        }

        if !Self.isLargeText {
            XCTAssertEqual(rows, 1, "The \(which) player's actions take \(rows) rows at an ordinary text size", file: file, line: line)
            XCTAssertTrue(
                fits,
                "The \(which) player does not fit: its last control ends at \(Int(foot))pt on a \(Int(screen.maxY))pt screen",
                file: file, line: line
            )
        } else if screen.height >= 874, Self.language.hasPrefix("en") {
            XCTAssertTrue(
                fits,
                "The \(which) player does not fit at a large text size: its last control ends at \(Int(foot))pt on a \(Int(screen.maxY))pt screen",
                file: file, line: line
            )
        }
    }

    // MARK: - Photographs

    /// Where screenshots are written, when the run asks for them. Set
    /// `TEST_RUNNER_QC_SHOT_DIR` for `xcodebuild`; it arrives here without the
    /// prefix. Every screenshot is attached to the result bundle either way.
    static let shotDirectory: URL? = {
        guard let path = ProcessInfo.processInfo.environment["QC_SHOT_DIR"], !path.isEmpty else {
            return nil
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// A photograph and, beside it, every label the system reports on screen.
    func record(_ name: String) {
        shot(name)
        guard let directory = Self.shotDirectory, let snapshot = try? app.snapshot() else { return }
        var lines: [String] = []
        func walk(_ element: any XCUIElementSnapshot) {
            let label = element.label
            if !label.isEmpty {
                lines.append("\(element.elementType.rawValue)\t\(label)")
            }
            if let value = element.value as? String, !value.isEmpty, value != label {
                lines.append("value\t\(value)")
            }
            element.children.forEach(walk)
        }
        walk(snapshot)
        try? lines.joined(separator: "\n").write(
            to: directory.appendingPathComponent("\(name).labels.txt"),
            atomically: true,
            encoding: .utf8
        )
    }

    func shot(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        test.add(attachment)
        guard let directory = Self.shotDirectory else { return }
        try? screenshot.pngRepresentation.write(to: directory.appendingPathComponent("\(name).png"))
    }

    // MARK: - The journeys

    /// Whether the app opened on its introduction rather than its tabs.
    ///
    /// Answered by whichever appears first. It waited six seconds for a
    /// Continue that a signed-in app never shows, at the start of every
    /// stop: 72 seconds of each tour spent proving a negative.
    var isShowingOnboarding: Bool {
        let introduction = button("Continue")
        let tabs = tab("Home")
        let deadline = Date().addingTimeInterval(15)
        repeat {
            if introduction.exists { return true }
            if tabs.exists { return false }
            pause(0.25)
        } while Date() < deadline
        return introduction.exists
    }

    /// A tab, by its symbol rather than its title, so the tour runs in any
    /// language. iOS 26 draws the search tab as a button of its own beside the
    /// bar and iOS 27 draws it inside, so the lookup is not limited to the bar.
    func tab(_ name: String) -> XCUIElement {
        let symbol = switch name {
        case "Home": "house"
        case "Library": "square.grid.2x2"
        case "Downloads": "arrow.down.to.line"
        case "Search": "magnifyingglass"
        default: name
        }
        // Either variant, in one query: a selected tab reports the filled
        // symbol. This used to try the plain name, then the filled one, then
        // fall back to the plain name again, each with `exists`, which does
        // not wait. Asked before the tab bar had drawn, it returned a query
        // that could never match the selected Home tab, and the first stop of
        // a tour failed with the tab bar plainly on screen.
        //
        // And the bar is waited for first, because which element carries the
        // symbol's name differs by release: on iOS 27 a predicate finds it on
        // the tab's button, on iOS 26.0 only on the image inside the button
        // (where every unselected tab's image is the filled variant as well).
        // Choosing between those needs the bar to be there to ask.
        _ = app.tabBars.firstMatch.appears(within: 15)
        let either = NSPredicate(format: "identifier IN %@", [symbol, symbol + ".fill"])
        let candidates = [
            app.tabBars.buttons.matching(either).firstMatch,
            app.tabBars.images.matching(either).firstMatch,
            app.buttons.matching(either).firstMatch
        ]
        if let found = candidates.first(where: { $0.exists }) { return found }
        // iOS 26.0 draws Search as a button of its own beside the bar.
        return app.images.matching(either).firstMatch
    }

    /// Waits for the launch splash to finish dissolving.
    ///
    /// **The splash is modal, and it is what XCUITest calls an alert named
    /// "QuietCast".** A tap that lands while it fades finds it "interrupting",
    /// goes to deal with it, finds it gone, and fails the test with "No
    /// matches found for Descendants matching type Alert". It depends on how
    /// busy the Mac is: two stops of the German tour on 2026-11-15, one the
    /// time before, none the time before that. (First taken for the App Store
    /// review prompt, which it was not.)
    func waitForSplash(upTo limit: TimeInterval = 8) {
        let splash = app.alerts.firstMatch
        let deadline = Date().addingTimeInterval(limit)
        while splash.exists, Date() < deadline { pause(0.2) }
        // The dissolve's last frames, after it has left the hierarchy.
        pause(0.3)
    }

    func openTab(_ name: String) {
        let target = tab(name)
        guard wait(for: target, "the \(name) tab", timeout: 15) else { return }
        waitForSplash()
        target.tap()
        pause(1.5)
        // **A tap just after launch can be lost** while Home is still
        // drawing: twice in three runs on 2026-10-18 the stop photographed
        // Home as the book page and as Search. Once more if the tab did not
        // take it; a tab bar button says whether it is selected.
        if target.elementType == .button, !target.isSelected {
            target.tap()
            pause(1.5)
        }
    }

    /// Step 1 and 2 of the review notes: three Continues, then Connect a server.
    func walkThroughOnboarding(photograph: Bool = false) {
        for page in 1...3 {
            if photograph { shot("onboarding-\(page)") }
            let next = button("Continue")
            wait(for: next, "Continue on introduction page \(page)")
            next.tap()
            pause(0.6)
        }
        if photograph { shot("onboarding-4") }
        let connect = button("Connect a server")
        wait(for: connect, "Connect a server on the last introduction page")
        connect.tap()
    }

    /// Steps 3 to 6 of the review notes for one server, typed by hand exactly
    /// as the notes say, with no `https://` prefix.
    func connect(
        server name: String,
        address: String,
        username: String,
        password: String,
        photograph: Bool = false
    ) {
        // A prompt left over from the server before would take this tap.
        dismissSavePasswordPromptIfShown(timeout: 1)
        let row = button(startingWith: name)
        wait(for: row, "\(name) in the server list")
        row.tap()

        // The form opens with the address field focused and the keyboard up.
        let addressField = app.textFields.firstMatch
        wait(for: addressField, "the Address field")
        dismissKeyboardTutorialIfShown()
        addressField.tap()
        addressField.typeText(address)

        let usernameField = field(labelled: "Username", among: app.textFields)
        usernameField.tap()
        usernameField.typeText(username)

        let passwordField = app.secureTextFields.firstMatch
        passwordField.tap()
        passwordField.typeText(password)

        if photograph { shot("connect-\(name.lowercased())-filled") }

        let connect = app.navigationBars.buttons["Connect"].firstMatch
        wait(for: connect, "the Connect button")
        XCTAssertTrue(connect.isEnabled, "Connect stayed disabled with every field filled")
        connect.tap()

        // The sheet lists what it found, then closes itself.
        waitToVanish(app.secureTextFields.firstMatch, "the \(name) connect form", timeout: 45)
        dismissSavePasswordPromptIfShown(timeout: 6)

        let connected = button(containing: address)
        wait(for: connected, "\(name) showing \(address) as connected", timeout: 20)
        if photograph { shot("connect-\(name.lowercased())-done") }
    }
}

extension XCUIElement {
    /// `waitForExistence`, without its floor: it looks once, then again a
    /// second later, so it cost a second even for an element already on
    /// screen. The tour did that before nearly every tap (measured from its
    /// step log, 2026-10-18). Looks now, and waits only when it is not there.
    func appears(within timeout: TimeInterval) -> Bool {
        exists || waitForExistence(timeout: timeout)
    }
}
