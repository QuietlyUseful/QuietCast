import XCTest

/// A long press's Go to album and Go to artist open their pages on the tab
/// the menu was in (tester, 2026-10-25: a search for an artist found only
/// their songs, and nothing led from a song to the artist).
///
/// Over the showcase library, as `PlayerLinksUITests`. The menu is a context
/// menu, which cannot hold a `NavigationLink`; what this proves is that the
/// stack's `quietOpenPage` reaches it, in Search and on a pushed page.
final class EntryMenuGoToUITests: XCTestCase {

    @MainActor
    private func launch() -> QuietCastRobot {
        continueAfterFailure = false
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
        robot.pause(2)
        return robot
    }

    /// Long-presses the first hittable cell whose text starts `title`, and
    /// chooses `item` from its menu.
    @MainActor
    private func choose(_ item: String, onRowStartingWith title: String, _ robot: QuietCastRobot) -> Bool {
        let row = robot.app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title))
            .allElementsBoundByIndex.first { $0.exists && $0.isHittable }
        guard let row else {
            robot.shot("FAILED-no-row")
            XCTFail("No row starting \"\(title)\"")
            return false
        }
        row.press(forDuration: 1.2)
        let choice = robot.app.buttons[item]
        guard robot.wait(for: choice, "\"\(item)\" in the menu") else { return false }
        choice.tap()
        robot.pause(2)
        return true
    }

    @MainActor
    private func search(_ query: String, _ robot: QuietCastRobot) -> Bool {
        robot.openTab("Search")
        robot.settle(upTo: 3)
        let field = robot.app.searchFields.firstMatch
        guard robot.wait(for: field, "the search field", timeout: 8) else { return false }
        field.tap()
        field.typeText(query)
        robot.settle(upTo: 6)
        return true
    }

    @MainActor
    func testASongFoundBySearchGoesToItsAlbum() {
        guard QuietCastRobot.isEnglish else { return }
        let robot = launch()
        guard search("First Ferry", robot) else { return }
        guard choose("Go to album", onRowStartingWith: "First Ferry", robot) else { return }
        robot.shot("go-to-1-album")
        XCTAssertTrue(robot.isPushed, "Nothing was pushed")
        XCTAssertTrue(robot.app.staticTexts["Salt on the Windows"].appears(within: 8), "Not the album's track list")
    }

    @MainActor
    func testASongFoundBySearchGoesToItsArtist() {
        guard QuietCastRobot.isEnglish else { return }
        let robot = launch()
        guard search("First Ferry", robot) else { return }
        guard choose("Go to artist", onRowStartingWith: "First Ferry", robot) else { return }
        robot.shot("go-to-2-artist")
        XCTAssertTrue(robot.isPushed, "Nothing was pushed")
        XCTAssertTrue(robot.app.staticTexts["Low Tide Radio"].appears(within: 8))
        XCTAssertFalse(robot.app.staticTexts["Salt on the Windows"].exists, "On the album, not the artist")
    }

    /// From a page already pushed: the album's own tracks offer the artist
    /// and not the album they are on.
    @MainActor
    func testAnAlbumsTrackGoesToTheArtistAndNotTheAlbum() {
        guard QuietCastRobot.isEnglish else { return }
        let robot = launch()
        robot.openTab("Library")
        robot.selectLibrary(tab: 0)
        robot.selectLibrary(filter: 0)
        robot.pause(2)
        robot.tapFirstCover()
        robot.pause(2.5)
        let row = robot.app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "First Ferry"))
            .allElementsBoundByIndex.first { $0.exists && $0.isHittable }
        guard let row else { return XCTFail("No First Ferry on the album's page") }
        row.press(forDuration: 1.2)
        guard robot.wait(for: robot.app.buttons["Go to artist"], "Go to artist in the menu") else { return }
        XCTAssertFalse(robot.app.buttons["Go to album"].exists, "Offered the album it is on")
        robot.app.buttons["Go to artist"].tap()
        robot.pause(2)
        robot.shot("go-to-3-artist-from-album")
        XCTAssertTrue(robot.app.staticTexts["Low Tide Radio"].appears(within: 8))
        XCTAssertFalse(robot.app.staticTexts["Salt on the Windows"].exists, "Still on the album")
    }
}
