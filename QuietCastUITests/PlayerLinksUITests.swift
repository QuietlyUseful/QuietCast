import XCTest

/// The player's title and the line under it open their pages (tracker P3.3b).
///
/// Over the showcase library, whose tracks, books and episodes all carry the
/// ids the links need, so each flow is the same every run. English only: the
/// lines are found by the showcase's own names, which no language translates,
/// but the pages they lead to are checked by words that are.
final class PlayerLinksUITests: XCTestCase {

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

    /// Plays the first thing in a Library tab and opens the player.
    @MainActor
    private func playFirst(inTab tab: Int, _ robot: QuietCastRobot) -> Bool {
        robot.openTab("Library")
        robot.selectLibrary(tab: tab)
        robot.selectLibrary(filter: 0)
        robot.pause(2)
        robot.tapFirstCover()
        robot.pause(2.5)
        // Someone who may add podcasts has Add a podcast as the first tile of
        // Shows (1.3, state-of-the-app 3.97), and the first cover is then the
        // second. This tapped the tile and found no Play on its sheet.
        let adding = robot.app.navigationBars["Add a podcast"]
        if adding.exists {
            adding.buttons["Done"].firstMatch.tap()
            robot.pause(1.5)
            robot.tapFirstCover(column: 1)
            robot.pause(2.5)
        }
        guard let play = robot.pagePlayButton() else {
            robot.shot("FAILED-no-play-tab-\(tab)")
            XCTFail("No Play button on the first page of tab \(tab)")
            return false
        }
        play.tap()
        robot.pause(3)
        guard robot.openPlayer() else { return false }
        robot.pause(1.5)
        return true
    }

    /// The player's titles, as the one target they are: found by the words
    /// at the start of their label (the title, then the line under it). The
    /// page under the player can carry the same words; it is the hittable one.
    @MainActor
    private func playerTitles(startingWith words: String, _ robot: QuietCastRobot) -> XCUIElement? {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if let titles = robot.app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", words))
                .allElementsBoundByIndex.first(where: { $0.exists && $0.isHittable }) {
                return titles
            }
            robot.pause(0.5)
        }
        robot.shot("FAILED-no-titles")
        XCTFail("The player's titles starting \"\(words)\" are not a button")
        return nil
    }

    /// Opens the titles' menu and chooses from it.
    @MainActor
    private func choose(_ item: String, from titles: XCUIElement, _ robot: QuietCastRobot) {
        titles.tap()
        let choice = robot.app.buttons[item]
        guard robot.wait(for: choice, "\"\(item)\" in the titles' menu") else { return }
        choice.tap()
    }

    @MainActor
    private func assertPlayerClosed(_ robot: QuietCastRobot) {
        robot.pause(2)
        XCTAssertFalse(
            robot.app.buttons.matching(identifier: "chevron.down").firstMatch.exists,
            "The player is still open over the page it was asked to show"
        )
    }

    @MainActor
    func testATracksArtistOpensTheArtist() {
        guard QuietCastRobot.isEnglish else { return }
        let robot = launch()
        guard playFirst(inTab: 0, robot) else { return }
        // Harbour Lights, by Low Tide Radio, is the first album; its first
        // track is First Ferry.
        guard let titles = playerTitles(startingWith: "First Ferry", robot) else { return }
        choose("Go to artist", from: titles, robot)
        assertPlayerClosed(robot)
        robot.shot("links-1-artist")
        // The artist's page lists albums, not the album's tracks.
        XCTAssertTrue(robot.app.staticTexts["Low Tide Radio"].appears(within: 8))
        XCTAssertFalse(robot.app.staticTexts["Salt on the Windows"].exists, "Still on the album's track list")
    }

    @MainActor
    func testATracksTitleOpensItsAlbum() {
        guard QuietCastRobot.isEnglish else { return }
        let robot = launch()
        guard playFirst(inTab: 0, robot) else { return }
        // Moved on from the album's page first, so arriving back is the link's
        // doing and not the page simply still being there.
        robot.closePlayer()
        robot.goBack()
        guard robot.openPlayer() else { return }
        robot.pause(1.5)
        guard let titles = playerTitles(startingWith: "First Ferry", robot) else { return }
        choose("Go to album", from: titles, robot)
        assertPlayerClosed(robot)
        robot.shot("links-2-album")
        XCTAssertTrue(robot.app.staticTexts["Salt on the Windows"].appears(within: 8), "Not the album's track list")
    }

    @MainActor
    func testABooksAuthorOpensTheAuthor() {
        guard QuietCastRobot.isEnglish else { return }
        let robot = launch()
        guard playFirst(inTab: 1, robot) else { return }
        guard let titles = playerTitles(startingWith: "Treasure Island", robot) else { return }
        choose("Go to author", from: titles, robot)
        assertPlayerClosed(robot)
        robot.shot("links-3-author")
        XCTAssertTrue(robot.app.staticTexts["Robert Louis Stevenson"].appears(within: 8))
        // The author's page lists books; the book's own page lists chapters.
        XCTAssertFalse(robot.app.staticTexts["The Old Sea-dog at the Admiral Benbow"].exists, "Still on the book's chapters")
    }

    @MainActor
    func testAnEpisodesShowOpensTheShow() {
        guard QuietCastRobot.isEnglish else { return }
        let robot = launch()
        guard playFirst(inTab: 2, robot) else { return }
        robot.closePlayer()
        robot.goBack()
        guard robot.openPlayer() else { return }
        robot.pause(1.5)
        // An episode leads only to its show, so a tap goes straight there.
        let titles = robot.app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "The Long Way Round"))
            .allElementsBoundByIndex.first { $0.exists && $0.isHittable }
        guard let titles else {
            XCTFail("The episode's titles are not a button")
            return
        }
        titles.tap()
        assertPlayerClosed(robot)
        robot.shot("links-4-show")
        XCTAssertTrue(robot.app.staticTexts["The Sleeper to Inverness"].appears(within: 8), "Not the show's episodes")
    }
}

/// Back from a book opened from its series goes to the series, and Back again
/// to the Library (reported 2026-10-10: "when trying to go back, you actually
/// scroll through the series of books").
///
/// Over the showcase library, whose Sherlock Holmes series has three books.
final class SeriesNavigationUITests: XCTestCase {

    @MainActor
    func testBackFromABookInASeriesReturnsToTheSeries() {
        guard QuietCastRobot.isEnglish else { return }
        continueAfterFailure = false
        let robot = QuietCastRobot(
            test: self,
            extraArguments: ["-quietcastShowcase", "-quietcastPro", "owned", "-quietcast.onboardingComplete", "YES"]
        )
        robot.app.launch()
        robot.wait(for: robot.tab("Home"), "the tab bar", timeout: 30)
        robot.pause(2)

        robot.openTab("Library")
        robot.selectLibrary(tab: 1)
        robot.selectLibrary(filter: 2)
        robot.pause(2)
        robot.shot("series-0-list")
        robot.tapFirstCover()
        robot.pause(2.5)
        robot.shot("series-1-series")
        // The series page is the one that lists the other books by name.
        let sibling = robot.app.staticTexts["The Sign of the Four"]
        XCTAssertTrue(sibling.appears(within: 8), "Not on the series page")

        // The first book in the series.
        let book = robot.app.buttons.matching(NSPredicate(format: "label CONTAINS 'A Study in Scarlet'")).firstMatch
        XCTAssertTrue(book.appears(within: 8), "The series' first book is not on its page")
        book.tap()
        robot.pause(2.5)
        robot.shot("series-2-book")
        XCTAssertFalse(sibling.exists, "Still on the series page after opening a book")

        robot.goBack()
        robot.pause(1.5)
        robot.shot("series-3-after-one-back")
        // All three by name: a book's own page shows its own title, so one
        // name alone would be satisfied by landing on another book.
        for title in ["A Study in Scarlet", "The Sign of the Four"] {
            XCTAssertTrue(robot.app.staticTexts[title].appears(within: 4), "Back from the book did not return to the series: no \(title)")
        }
        XCTAssertTrue(robot.app.staticTexts["3 books · 19h 29m"].exists || robot.app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '3 books'")).firstMatch.exists, "Back from the book did not return to the series page")

        robot.goBack()
        robot.pause(1.5)
        robot.shot("series-4-after-two-backs")
        XCTAssertFalse(robot.isPushed, "Two Backs from a book in a series did not reach the Library")
    }
}
