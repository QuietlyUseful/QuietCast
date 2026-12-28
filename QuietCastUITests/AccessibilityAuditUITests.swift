import XCTest

/// Apple's own accessibility audit, run screen by screen.
///
/// `performAccessibilityAudit` checks what a person using VoiceOver, Switch
/// Control or a large text size depends on and a sighted tester does not
/// notice: controls with no description, hit targets too small to press,
/// contrast too low to read, text that clips at a larger size, elements that
/// cannot be reached. The tracker has owed a VoiceOver pass since 2026-09-06;
/// this is the part of it a simulator can do.
///
/// Over the showcase library, so it needs no network and shows the same
/// screens every time. Each screen's findings are written to
/// `audit-<screen>.txt` beside the tour's pictures, all of them, and every
/// finding fails the test except the kinds `Exception` names, each for a
/// reason written beside it. A new kind of finding fails until someone has
/// read it and decided.
final class AccessibilityAuditUITests: XCTestCase {

    /// What the audit reports and this test does not fail on.
    private enum Exception: String {
        /// The keyboard's prediction bar: the system's, not the app's.
        case systemKeyboard = "system keyboard"
        /// A control the system draws inside its own search field: its clear
        /// button, 19 points square on iOS 26.0.
        case systemSearchField = "inside the system's search field"
        /// Text scrolled under the glass of the mini player and the tab bar.
        /// Its contrast is measured through the glass, which is the material
        /// working as intended: what is under it is meant to be scrolled out.
        case underGlass = "under the glass bars"
        /// Contrast is the palette's to meet, and `PaletteContrastTests`
        /// measures every text colour against every ground by the WCAG
        /// formula, failing below 4.5 to 1. The audit reads the pixels of
        /// small anti-aliased text instead, and through glass, which runs
        /// stricter than the formula: stricter than the system's own grey
        /// labels would pass, and it fails white on a prominent glass button
        /// that the system's glass lightens. Kept in the report, for reading.
        case contrastByPixels = "contrast, gated by PaletteContrastTests"
        /// A size check on something that does nothing when touched: a
        /// scrolling title, a quality badge. There is nothing to miss.
        case notAControl = "not a control"
        /// Dynamic Type is checked by the large-text tour, against the screen
        /// (`qc uitest tour 27 en large`). The audit's own check reports the
        /// two caps that are deliberate: the mini player inside the system's
        /// fixed-height bar (forensic audit A26) and the navigation bar,
        /// which the system limits itself.
        case dynamicType = "Dynamic Type, checked by the large-text tour"
        /// One-line titles in a grid, by design; each tile hands VoiceOver
        /// the whole title in its own label.
        case clippedByDesign = "one-line title"
    }


    @MainActor
    private func launch() -> QuietCastRobot {
        continueAfterFailure = true
        let robot = QuietCastRobot(
            test: self,
            extraArguments: [
                "-quietcastShowcase",
                "-quietcastPro", "owned",
                "-quietcast.onboardingComplete", "YES"
            ]
        )
        robot.app.launch()
        robot.wait(for: robot.tab("Home"), "the tab bar", timeout: 30)
        robot.pause(4)
        return robot
    }

    /// Where the glass over the bottom of the content begins: the mini
    /// player when there is one, otherwise the tab bar.
    @MainActor
    private func glassTop(_ robot: QuietCastRobot) -> CGFloat {
        let bar = robot.app.tabBars.firstMatch
        var top = bar.exists ? bar.frame.minY : robot.app.windows.firstMatch.frame.maxY
        let miniPlayer = robot.app.otherElements["miniPlayer"]
        if miniPlayer.exists, miniPlayer.frame.height > 0 {
            top = min(top, miniPlayer.frame.minY)
        }
        return top
    }

    @MainActor
    private func exception(
        for issue: XCUIAccessibilityAuditIssue,
        glassTop: CGFloat,
        searchFields: [CGRect]
    ) -> Exception? {
        if issue.detailedDescription.contains("TUIPredictionView") || issue.element?.elementType == .key {
            return .systemKeyboard
        }
        if let element = issue.element, element.elementType != .searchField,
           searchFields.contains(where: { $0.contains(element.frame) }) {
            return .systemSearchField
        }
        switch issue.auditType {
        case .dynamicType:
            return .dynamicType
        case .textClipped:
            return .clippedByDesign
        case .hitRegion:
            return issue.element?.elementType == .button ? nil : .notAControl
        case .contrast:
            if let frame = issue.element?.frame, frame.maxY > glassTop { return .underGlass }
            return .contrastByPixels
        default:
            return nil
        }
    }

    /// Audits what is on screen now, writes down every finding, and fails on
    /// each one that is not an `Exception`.
    @MainActor
    private func audit(_ screen: String, _ robot: QuietCastRobot) {
        let glassTop = glassTop(robot)
        let searchFields = robot.app.searchFields.allElementsBoundByIndex.filter(\.exists).map(\.frame)
        var findings: [String] = []
        var failures: [String] = []
        do {
            try robot.app.performAccessibilityAudit(for: .all) { issue in
                let element = issue.element.map { element -> String in
                    let frame = element.frame
                    let at = "\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))"
                    return "\(element.elementType.rawValue) '\(element.label)' \(element.identifier) @\(at)"
                } ?? "no element"
                let line = "\(issue.compactDescription) | \(element) | \(issue.detailedDescription)"
                if let exception = self.exception(for: issue, glassTop: glassTop, searchFields: searchFields) {
                    findings.append("allowed (\(exception.rawValue)): \(line)")
                } else {
                    findings.append("FAILS: \(line)")
                    failures.append(line)
                }
                return true
            }
        } catch {
            XCTFail("\(screen): the audit itself failed: \(error)")
        }
        let report = findings.isEmpty ? "no findings\n" : findings.joined(separator: "\n") + "\n"
        if let directory = QuietCastRobot.shotDirectory {
            try? report.write(
                to: directory.appendingPathComponent("audit-\(screen).txt"),
                atomically: true,
                encoding: .utf8
            )
        }
        robot.shot("audit-\(screen)")
        for failure in failures {
            XCTFail("\(screen): \(failure)")
        }
    }

    @MainActor
    func testTheMainScreens() {
        let robot = launch()
        audit("home", robot)

        robot.openTab("Library")
        robot.selectLibrary(tab: 0)
        robot.selectLibrary(filter: 0)
        robot.pause(3)
        audit("library", robot)

        robot.tapFirstCover()
        robot.pause(3)
        audit("album", robot)

        if let play = robot.pagePlayButton() {
            play.tap()
            robot.pause(4)
        }
        if robot.openPlayer() {
            robot.pause(2)
            audit("player-music", robot)
            if robot.tapIfPresent(robot.app.buttons.matching(identifier: "list.bullet").firstMatch) {
                robot.pause(2)
                audit("queue", robot)
                robot.app.swipeDown(velocity: .fast)
                robot.pause(1.5)
            }
            // The two places the quiet player moved things to (1.4).
            if robot.openOutput() {
                robot.pause(2)
                audit("output", robot)
                robot.app.swipeDown(velocity: .fast)
                robot.pause(1.5)
            }
            if robot.openPlayerMore() {
                audit("player-music-more", robot)
                robot.closeMenu()
            }
            robot.closePlayer()
        }
        robot.pausePlayback()
        robot.goBack()

        robot.selectLibrary(tab: 1)
        robot.selectLibrary(filter: 0)
        robot.pause(3)
        robot.tapFirstCover()
        robot.pause(3)
        audit("book", robot)
        if let play = robot.pagePlayButton() {
            play.tap()
            robot.pause(4)
        }
        if robot.openPlayer() {
            robot.pause(2)
            audit("player-book", robot)
            if robot.openPlayerMore() {
                audit("player-book-more", robot)
                robot.closeMenu()
            }
            robot.closePlayer()
        }
        robot.pausePlayback()
        robot.goBack()

        robot.selectLibrary(tab: 2)
        robot.selectLibrary(filter: 0)
        robot.pause(3)
        robot.tapFirstCover()
        robot.pause(3)
        audit("podcast", robot)
        robot.goBack()
        robot.selectLibrary(tab: 0)

        robot.openTab("Downloads")
        robot.pause(2)
        audit("downloads", robot)

        // Search last: on iOS 26.0 the tab bar folds away while it is in
        // use, and the other tabs are not there to go back to.
        robot.openTab("Search")
        robot.pause(2)
        let field = robot.app.searchFields.firstMatch
        if field.appears(within: 5) {
            field.tap()
            field.typeText("harbour")
            robot.pause(3)
            audit("search", robot)
        }
    }

    /// Settings and the purchase, from a launch of their own: Settings is a
    /// sheet over the tabs, and nothing after it could be reached.
    @MainActor
    func testSettingsAndThePurchase() {
        let robot = launch()
        let settings = robot.app.navigationBars.buttons.firstMatch
        guard robot.tapIfPresent(settings) else {
            XCTFail("No Settings button on Home")
            return
        }
        robot.pause(2)
        audit("settings", robot)
        let proRow = robot.app.cells.element(boundBy: 2)
        guard robot.tapIfPresent(proRow) else {
            XCTFail("No QuietCast Pro row in Settings")
            return
        }
        robot.pause(2)
        audit("pro", robot)
    }

    /// A symbol button is its whole 44 point square, to a finger and to
    /// VoiceOver.
    ///
    /// The audit measured the player's Next track at 22 by 18 points and
    /// Close player at 16 by 9, inside frames of 44. A finger was never short
    /// changed: a tap in the margin already landed, and this checks it still
    /// does. VoiceOver's frame was the glyph; this checks it is the square.
    @MainActor
    func testSymbolButtonsAreTheirWholeSquare() {
        let robot = launch()
        robot.openTab("Library")
        robot.selectLibrary(tab: 0)
        robot.selectLibrary(filter: 0)
        robot.pause(2)
        robot.tapFirstCover()
        robot.pause(2)
        if let play = robot.pagePlayButton() {
            play.tap()
            robot.pause(3)
        }
        guard robot.openPlayer() else { return }
        robot.pause(1.5)

        // Shuffle says whether it is on, so a tap that landed shows. Below
        // the glyph and inside the square: 19 points down from the middle.
        let shuffle = robot.app.buttons.matching(identifier: "shuffle").firstMatch
        guard robot.wait(for: shuffle, "Shuffle") else { return }
        let before = shuffle.value as? String
        tap(shuffle, offsetBy: CGVector(dx: 0, dy: 19), robot)
        robot.pause(1)
        XCTAssertNotEqual(
            shuffle.value as? String, before,
            "A tap inside Shuffle's square, below its glyph, did nothing"
        )
        // Shuffle on: a dot under it, not only a colour.
        robot.shot("player-shuffle-on")

        // And VoiceOver's frame round each of them, which is what someone
        // exploring the player by touch has to find: it was the glyph alone.
        for symbol in ["shuffle", "backward.end.fill", "forward.end.fill", "list.bullet", "chevron.down"] {
            let buttons = robot.app.buttons.matching(identifier: symbol).allElementsBoundByIndex
                .filter { $0.exists && $0.isHittable }
            // The mini player under the sheet carries some of the same
            // symbols; the player's own is the one higher up the screen.
            guard let button = buttons.min(by: { $0.frame.minY < $1.frame.minY }) else {
                XCTFail("No \(symbol) button in the player")
                continue
            }
            // Less a third of a point: a frame lands on the screen's pixel
            // grid, so 44 can be drawn as 43.67.
            XCTAssertGreaterThanOrEqual(button.frame.width, 43.5, "\(symbol) is \(button.frame.size) to VoiceOver")
            XCTAssertGreaterThanOrEqual(button.frame.height, 43.5, "\(symbol) is \(button.frame.size) to VoiceOver")
        }

        // Close player, which is a toolbar item: beside its chevron.
        let close = robot.app.buttons.matching(identifier: "chevron.down").firstMatch
        guard robot.wait(for: close, "Close player") else { return }
        tap(close, offsetBy: CGVector(dx: -17, dy: 0), robot)
        robot.pause(2)
        XCTAssertFalse(close.exists, "A tap beside Close player's chevron, inside its square, did not close the player")
        robot.pausePlayback()
    }

    /// Taps a point measured from the middle of an element. The middle of
    /// the glyph and the middle of its square are the same point, so this
    /// lands in the same place whichever of the two the element reports.
    @MainActor
    private func tap(_ element: XCUIElement, offsetBy offset: CGVector, _ robot: QuietCastRobot) {
        let frame = element.frame
        robot.app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX + offset.dx, dy: frame.midY + offset.dy))
            .tap()
    }
}
