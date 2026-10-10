import XCTest

/// A walk through every screen, photographing each.
///
/// This is how the app is looked at on an iOS release, a screen size or a
/// language nobody has it on a phone for: run the tour, read the pictures. It
/// asserts little on purpose. A layout fault is something a person sees in the
/// photograph, and a tour that stopped at the first surprise would hide every
/// screen after it.
///
/// Each stop is its own test, so one that cannot find its way does not cost
/// the rest, and each starts from a fresh launch of an app that is already
/// signed in (`test00` signs in to the two public demo servers if the
/// simulator is fresh, through the same form a listener uses). Every stop also
/// writes what the system says is on screen (`.txt` beside the picture): in a
/// run in another language, English left in that file is a string that never
/// reached the catalogue.
final class ScreenTourUITests: XCTestCase {

    // MARK: - Getting in

    @MainActor
    func test00SignIn() throws {
        let robot = QuietCastRobot(test: self)
        robot.app.launch()
        signInIfNeeded(robot)
        robot.wait(for: robot.tab("Home"), "the tab bar", timeout: 30)
    }

    /// - Parameter pro: which side of the paywall to photograph. The tour is
    ///   an owner's by default, so its downloads are not refused part way
    ///   round; `"free"` is a listener who has not bought QuietCast Pro. Both
    ///   use the debug build's stand-in for the App Store, which needs no
    ///   sandbox account and charges nobody.
    @MainActor
    private func launch(pro: String = "owned") -> QuietCastRobot {
        continueAfterFailure = true
        let robot = QuietCastRobot(test: self, extraArguments: ["-quietcastPro", pro])
        robot.app.launch()
        signInIfNeeded(robot)
        return robot
    }

    @MainActor
    private func signInIfNeeded(_ robot: QuietCastRobot) {
        guard robot.isShowingOnboarding else { return }
        robot.walkThroughOnboarding()
        robot.connect(server: "Navidrome", address: "demo.navidrome.org", username: "demo", password: "demo")
        robot.connect(server: "Audiobookshelf", address: "audiobooks.dev", username: "demo", password: "demo")
        robot.button(robot.word("Done")).tap()
        robot.wait(for: robot.tab("Home"), "the tab bar after signing in", timeout: 30)
    }

    // MARK: - Screens

    @MainActor
    func test01Home() {
        let robot = launch()
        robot.pause(7)
        robot.record("01-home")
        robot.scrollDown()
        robot.record("02-home-scrolled")
    }

    @MainActor
    func test02LibraryMusic() {
        let robot = launch()
        robot.openTab("Library")
        robot.pause(4)
        robot.record("03-library-as-left")
        robot.selectLibrary(tab: 0)
        robot.pause(4)
        for index in 0..<4 {
            robot.selectLibrary(filter: index)
            robot.pause(3.5)
            robot.record("04-library-music-\(index)")
        }
        // List layout, then back to covers.
        robot.selectLibrary(filter: 0)
        robot.pause(2)
        let toggle = robot.app.navigationBars.buttons.element(boundBy: 0)
        if toggle.waitForExistence(timeout: 3) {
            toggle.tap()
            robot.pause(2)
            robot.record("05-library-albums-list")
            robot.app.navigationBars.buttons.element(boundBy: 0).tap()
            robot.pause(1)
        }
    }

    @MainActor
    func test03LibraryBooksAndPodcasts() {
        let robot = launch()
        robot.openTab("Library")
        robot.selectLibrary(tab: 1)
        robot.pause(4)
        for index in 0..<4 {
            robot.selectLibrary(filter: index)
            robot.pause(3.5)
            robot.record("06-library-books-\(index)")
        }
        robot.selectLibrary(filter: 0)
        robot.selectLibrary(tab: 2)
        robot.pause(4)
        for index in 0..<3 {
            robot.selectLibrary(filter: index)
            robot.pause(3.5)
            robot.record("07-library-podcasts-\(index)")
        }
        robot.selectLibrary(filter: 0)
        robot.selectLibrary(tab: 0)
        robot.selectLibrary(filter: 0)
    }

    @MainActor
    func test04AlbumAndMusicPlayer() {
        let robot = launch()
        robot.openTab("Library")
        robot.selectLibrary(tab: 0)
        robot.selectLibrary(filter: 0)
        robot.pause(4)
        robot.tapFirstCover()
        robot.pause(4)
        robot.record("10-album")

        guard let play = robot.pagePlayButton() else {
            XCTFail("No Play button on the album page")
            return
        }
        play.tap()
        robot.pause(6)
        robot.record("11-album-playing")
        robot.scrollDown()
        robot.record("12-album-scrolled")
        robot.scrollUp()

        guard robot.openPlayer() else { return }
        robot.pause(2.5)
        robot.record("13-player-music")
        robot.assertPlayerFits("music")

        if robot.tapIfPresent(robot.app.buttons.matching(identifier: "list.bullet").firstMatch) {
            robot.pause(2)
            robot.record("14-queue")
            robot.app.swipeDown(velocity: .fast)
            robot.pause(1.5)
        }
        if robot.tapIfPresent(robot.app.buttons.matching(identifier: "gauge.with.dots.needle.50percent").firstMatch) {
            robot.pause(2)
            robot.record("15-speed")
            robot.dismissSheet()
        }
        if robot.tapIfPresent(robot.app.buttons.matching(identifier: "moon").firstMatch) {
            robot.pause(2)
            robot.record("16-sleep-timer")
            robot.dismissSheet()
        }
        robot.pausePlayback()
        robot.record("17-player-music-paused")
    }

    @MainActor
    func test05ArtistAndPlaylist() {
        let robot = launch()
        robot.openTab("Library")
        robot.selectLibrary(tab: 0)
        robot.selectLibrary(filter: 1)
        robot.pause(4)
        robot.tapFirstCover()
        robot.pause(4)
        robot.record("20-artist")
        robot.goBack()
        robot.selectLibrary(filter: 2)
        robot.pause(4)
        robot.tapFirstCover()
        robot.pause(4)
        robot.record("21-playlist")
        robot.goBack()
        robot.selectLibrary(filter: 0)
    }

    @MainActor
    func test06BookAndSpokenPlayer() {
        let robot = launch()
        robot.openTab("Library")
        robot.selectLibrary(tab: 1)
        robot.selectLibrary(filter: 0)
        robot.pause(4)
        robot.tapFirstCover()
        robot.pause(5)
        robot.record("30-book")
        robot.scrollDown()
        robot.record("31-book-chapters")
        robot.scrollUp()

        guard let play = robot.pagePlayButton() else {
            XCTFail("No Play button on the book page")
            return
        }
        play.tap()
        robot.pause(9)
        robot.record("32-book-playing")
        guard robot.openPlayer() else { return }
        robot.pause(3)
        robot.record("33-player-spoken")
        robot.assertPlayerFits("spoken")

        if robot.tapIfPresent(robot.app.buttons.matching(identifier: "list.bullet").element(boundBy: 1)) {
            robot.pause(2)
            robot.record("34-chapters")
            robot.dismissSheet()
        }
        if robot.tapIfPresent(robot.app.buttons.matching(identifier: "bookmark").firstMatch) {
            robot.pause(3)
            robot.record("35-bookmark-added")
        }
        robot.pausePlayback()

        // Series and authors, back in the Library.
        robot.closePlayer()
        robot.goBack()
        robot.selectLibrary(filter: 2)
        robot.pause(4)
        robot.tapFirstCover()
        robot.pause(4)
        robot.record("36-series")
        robot.goBack()
        robot.selectLibrary(filter: 1)
        robot.pause(4)
        robot.tapFirstCover()
        robot.pause(4)
        robot.record("37-author")
        robot.goBack()
        robot.selectLibrary(filter: 0)
    }

    @MainActor
    func test07PodcastShow() {
        let robot = launch()
        robot.openTab("Library")
        robot.selectLibrary(tab: 2)
        robot.selectLibrary(filter: 0)
        robot.pause(4)
        robot.tapFirstCover(column: 1)
        robot.pause(5)
        robot.record("40-show")
        robot.goBack()
        robot.selectLibrary(tab: 0)
    }

    @MainActor
    func test08Search() {
        let robot = launch()
        robot.openTab("Search")
        robot.pause(3)
        robot.record("50-search")
        let field = robot.app.searchFields.firstMatch
        guard robot.wait(for: field, "the search field", timeout: 8) else { return }
        field.tap()
        field.typeText("fables")
        robot.pause(6)
        robot.record("51-search-results")
    }

    @MainActor
    func test09Downloads() {
        let robot = launch()
        robot.openTab("Downloads")
        robot.pause(3)
        robot.record("60-downloads-before")

        // Download the first album, then look again.
        robot.openTab("Library")
        robot.selectLibrary(tab: 0)
        robot.selectLibrary(filter: 0)
        robot.pause(4)
        robot.tapFirstCover()
        // Absent, and rightly, when an earlier run already downloaded this
        // album: the button is then its "Downloaded" state. Not a failure.
        let download = robot.app.buttons.matching(identifier: "arrow.down.circle").firstMatch
        if download.waitForExistence(timeout: 8) {
            download.tap()
            robot.pause(4)
            robot.record("61-album-downloading")
        }
        robot.openTab("Downloads")
        robot.pause(3)
        robot.record("62-downloads-in-progress")
        robot.pause(25)
        robot.record("63-downloads-later")
        robot.scrollDown()
        robot.record("64-downloads-scrolled")
    }

    /// QuietCast Pro as a listener who has not bought it meets it: the row in
    /// Settings, the page behind it, the line on the Downloads tab, and the
    /// switch that asks for it.
    @MainActor
    func test11ProAsAFreeListener() {
        let robot = launch(pro: "free")
        robot.openTab("Downloads")
        robot.pause(3)
        robot.record("80-downloads-free")

        robot.openTab("Home")
        let settings = robot.app.navigationBars.buttons.firstMatch
        guard robot.wait(for: settings, "the Settings button on Home", timeout: 10) else { return }
        settings.tap()
        robot.pause(2)
        robot.record("81-settings-free")

        // The Pro row is the first below the two server rows.
        let proRow = robot.app.cells.element(boundBy: 2)
        guard robot.wait(for: proRow, "the QuietCast Pro row", timeout: 5) else { return }
        proRow.tap()
        robot.pause(2.5)
        robot.record("82-pro-page-free")
        robot.scrollDown()
        robot.record("83-pro-page-free-scrolled")

        // Buying, with the stand-in App Store: the page should turn into its
        // thank-you state without being reopened.
        let buy = robot.app.buttons.matching(NSPredicate(format: "label CONTAINS '9.99'")).firstMatch
        if robot.tapIfPresent(buy) {
            robot.pause(2.5)
            robot.record("84-pro-page-just-bought")
        }
    }

    @MainActor
    func test12ProAsAnOwner() {
        let robot = launch(pro: "owned")
        robot.openTab("Downloads")
        robot.pause(3)
        robot.record("85-downloads-owner")
        robot.openTab("Home")
        let settings = robot.app.navigationBars.buttons.firstMatch
        guard robot.wait(for: settings, "the Settings button on Home", timeout: 10) else { return }
        settings.tap()
        robot.pause(2)
        robot.record("86-settings-owner")
        let proRow = robot.app.cells.element(boundBy: 2)
        guard robot.wait(for: proRow, "the QuietCast Pro row", timeout: 5) else { return }
        proRow.tap()
        robot.pause(2.5)
        robot.record("87-pro-page-owner")
    }

    @MainActor
    func test10Settings() {
        let robot = launch()
        // Home's only bar button.
        let settings = robot.app.navigationBars.buttons.firstMatch
        guard robot.wait(for: settings, "the Settings button on Home", timeout: 10) else { return }
        settings.tap()
        robot.pause(2)
        robot.record("70-settings")

        // Every row that opens a page, in order, by position: the rows carry
        // translated titles, and the tour runs in more than one language.
        let rows = robot.app.cells
        let count = min(rows.count, 12)
        for index in 0..<count {
            let row = robot.app.cells.element(boundBy: index)
            guard row.exists else { continue }
            if !row.isHittable { robot.app.swipeUp(velocity: .slow); robot.pause(0.8) }
            guard row.isHittable else { continue }
            row.tap()
            robot.pause(2)
            // A row that pushed something leaves a back button behind.
            let back = robot.app.navigationBars.buttons.element(boundBy: 0)
            robot.record("71-settings-row-\(String(format: "%02d", index))")
            if robot.app.navigationBars.count > 0, back.exists, robot.isPushed {
                robot.scrollDown()
                robot.record("71-settings-row-\(String(format: "%02d", index))-scrolled")
                robot.scrollUp()
                robot.goBack()
            } else if robot.app.navigationBars.count > 1 {
                // A sheet over Settings (Servers): its own Done is the last
                // button of the last bar.
                let bar = robot.app.navigationBars.element(boundBy: robot.app.navigationBars.count - 1)
                let done = bar.buttons.element(boundBy: bar.buttons.count - 1)
                if done.exists, done.isHittable { done.tap() }
            } else {
                // Something the system presented (a share sheet, the App
                // Store): put it away without leaving Settings.
                robot.app.swipeDown(velocity: .fast)
            }
            robot.pause(1.2)
            _ = settings
        }
    }
}
