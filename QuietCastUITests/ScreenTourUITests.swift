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
        // Before any stop's first tap (`QuietCastRobot.waitForSplash`).
        if robot.wait(for: robot.tab("Home"), "the tab bar", timeout: 30) { robot.waitForSplash() }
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
        robot.settle(upTo: 7)
        robot.record("01-home")
        robot.scrollDown()
        robot.record("02-home-scrolled")
    }

    @MainActor
    func test02LibraryMusic() {
        let robot = launch()
        robot.openTab("Library")
        robot.settle(upTo: 4)
        robot.record("03-library-as-left")
        robot.selectLibrary(tab: 0)
        robot.settle(upTo: 4)
        for index in 0..<5 {
            robot.selectLibrary(filter: index)
            robot.settle(upTo: 3.5)
            robot.record("04-library-music-\(index)")
        }
        // A genre's own page: Genres is the fourth chip (1.3).
        robot.selectLibrary(filter: 3)
        robot.settle(upTo: 3)
        robot.tapFirstCover()
        robot.settle(upTo: 4)
        if robot.isPushed {
            robot.record("04b-genre")
            robot.goBack()
        }
        // List layout, then back to covers.
        robot.selectLibrary(filter: 0)
        robot.settle(upTo: 2)
        let toggle = robot.app.navigationBars.buttons.element(boundBy: 0)
        if toggle.appears(within: 3) {
            toggle.tap()
            robot.settle(upTo: 2)
            robot.record("05-library-albums-list")
            robot.app.navigationBars.buttons.element(boundBy: 0).tap()
            robot.settle(upTo: 1)
        }
    }

    @MainActor
    func test03LibraryBooksAndPodcasts() {
        let robot = launch()
        robot.openTab("Library")
        robot.selectLibrary(tab: 1)
        robot.settle(upTo: 4)
        for index in 0..<4 {
            robot.selectLibrary(filter: index)
            robot.settle(upTo: 3.5)
            robot.record("06-library-books-\(index)")
        }
        robot.selectLibrary(filter: 0)
        robot.selectLibrary(tab: 2)
        robot.settle(upTo: 4)
        for index in 0..<3 {
            robot.selectLibrary(filter: index)
            robot.settle(upTo: 3.5)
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
        robot.settle(upTo: 4)
        robot.tapFirstCover()
        robot.settle(upTo: 4)
        robot.record("10-album")

        guard let play = robot.pagePlayButton() else {
            XCTFail("No Play button on the album page")
            return
        }
        play.tap()
        robot.settle(upTo: 6)
        robot.record("11-album-playing")
        robot.scrollDown()
        robot.record("12-album-scrolled")
        robot.scrollUp()

        guard robot.openPlayer() else { return }
        robot.settle(upTo: 2.5)
        robot.record("13-player-music")
        robot.assertPlayerFits("music")

        if robot.tapIfPresent(robot.app.buttons.matching(identifier: "list.bullet").firstMatch) {
            robot.settle(upTo: 2)
            robot.record("14-queue")
            robot.app.swipeDown(velocity: .fast)
            robot.settle(upTo: 1.5)
        }
        if robot.tapIfPresent(robot.app.buttons.matching(identifier: "gauge.with.dots.needle.50percent").firstMatch) {
            robot.settle(upTo: 2)
            robot.record("15-speed")
            robot.dismissSheet()
        }
        if robot.tapIfPresent(robot.app.buttons.matching(identifier: "moon").firstMatch) {
            robot.settle(upTo: 2)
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
        robot.settle(upTo: 4)
        robot.tapFirstCover()
        robot.settle(upTo: 4)
        robot.record("20-artist")
        robot.goBack()
        robot.selectLibrary(filter: 2)
        robot.settle(upTo: 4)
        robot.tapFirstCover()
        robot.settle(upTo: 4)
        robot.record("21-playlist")
        robot.goBack()
        robot.selectLibrary(filter: 0)
    }

    /// The whole of a playlist's life, against the real demo server: made
    /// from the Library, which opens it; Add songs from its empty page; a
    /// result added; Done; then deleted from its More menu, so the demo
    /// server is left as it was found (the developer's report, 2026-10-25:
    /// "there wasn't an option to add music directly into the playlist").
    @MainActor
    func test05bNewPlaylistAddsSongs() throws {
        let robot = launch()
        robot.openTab("Library")
        robot.selectLibrary(tab: 0)
        robot.selectLibrary(filter: 2)
        robot.settle(upTo: 4)
        // A journey through English words, not a localisation check: the
        // tours in other languages photograph the same screens by position,
        // and this one has nothing to add there.
        try XCTSkipUnless(robot.button(robot.word("New Playlist")).waitForExistence(timeout: 4), "English only: the words are the test's")
        robot.button(robot.word("New Playlist")).tap()
        let name = robot.app.textFields.firstMatch
        robot.wait(for: name, "the new playlist's name field")
        name.tap()
        name.typeText("QC tour")
        robot.button(robot.word("Create")).tap()
        robot.settle(upTo: 6)
        robot.record("22-playlist-new")
        robot.button(robot.word("Add songs")).tap()
        robot.settle(upTo: 3)
        let search = robot.app.textFields.firstMatch
        robot.wait(for: search, "the Add songs search field")
        search.tap()
        search.typeText("Ghost")
        robot.settle(upTo: 8)
        robot.record("23-playlist-add-songs")
        if robot.tapIfPresent(robot.button(robot.word("Add"))) {
            robot.settle(upTo: 5)
            robot.record("24-playlist-added")
            // A second one, so there is an order to change.
            _ = robot.tapIfPresent(robot.button(robot.word("Add")))
            robot.settle(upTo: 5)
        } else {
            XCTFail("No result to add for 'Ghost' on the demo server")
        }
        robot.button(robot.word("Done")).tap()
        robot.settle(upTo: 6)
        robot.record("25-playlist-filled")
        // Move down from the first row's menu: the reorder VoiceOver can
        // do, which sends the whole order (Subsonic has no move call).
        let first = robot.app.buttons.matching(NSPredicate(format: "label CONTAINS 'Ghost' AND NOT label CONTAINS 'Instrumental'")).firstMatch
        if first.waitForExistence(timeout: 4) {
            first.press(forDuration: 1.2)
            robot.settle(upTo: 2)
            if robot.tapIfPresent(robot.button(robot.word("Move down"))) {
                robot.settle(upTo: 6)
                robot.record("25b-playlist-reordered")
            } else {
                robot.dismissAnythingPresented()
            }
        }
        robot.button(startingWith: robot.word("More actions")).tap()
        robot.button(robot.word("Delete playlist")).tap()
        robot.settle(upTo: 2)
        robot.button(robot.word("Delete")).tap()
        robot.settle(upTo: 6)
        robot.record("26-playlist-deleted")
    }

    @MainActor
    func test06BookAndSpokenPlayer() {
        let robot = launch()
        robot.openTab("Library")
        robot.selectLibrary(tab: 1)
        robot.selectLibrary(filter: 0)
        robot.settle(upTo: 4)
        robot.tapFirstCover()
        robot.settle(upTo: 5)
        robot.record("30-book")
        robot.scrollDown()
        robot.record("31-book-chapters")
        robot.scrollUp()

        guard let play = robot.pagePlayButton() else {
            XCTFail("No Play button on the book page")
            return
        }
        play.tap()
        robot.settle(upTo: 9)
        robot.record("32-book-playing")
        guard robot.openPlayer() else { return }
        robot.settle(upTo: 3)
        robot.record("33-player-spoken")
        robot.assertPlayerFits("spoken")

        if robot.tapIfPresent(robot.app.buttons.matching(identifier: "list.bullet").element(boundBy: 1)) {
            robot.settle(upTo: 2)
            robot.record("34-chapters")
            robot.dismissSheet()
        }
        // Either state: the demo server keeps bookmarks between runs, so the
        // book may already have one ("bookmark.fill"), and the picture was
        // then quietly skipped (2026-10-18).
        let bookmark = robot.app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'bookmark'")).firstMatch
        if robot.tapIfPresent(bookmark) {
            robot.settle(upTo: 3)
            robot.record("35-bookmark-added")
        }
        robot.pausePlayback()

        // Series and authors, back in the Library.
        robot.closePlayer()
        robot.goBack()
        robot.selectLibrary(filter: 2)
        robot.settle(upTo: 4)
        robot.tapFirstCover()
        robot.settle(upTo: 4)
        robot.record("36-series")
        robot.goBack()
        robot.selectLibrary(filter: 1)
        robot.settle(upTo: 4)
        robot.tapFirstCover()
        robot.settle(upTo: 4)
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
        robot.settle(upTo: 4)
        // The demo account is no admin, so there is no Add a podcast tile
        // before the first show.
        robot.tapFirstCover()
        robot.settle(upTo: 5)
        robot.record("40-show")
        XCTAssertFalse(robot.app.segmentedControls.firstMatch.exists, "the show stop photographed the Library")
        robot.goBack()
        robot.selectLibrary(tab: 0)
    }

    @MainActor
    func test08Search() {
        let robot = launch()
        robot.openTab("Search")
        robot.settle(upTo: 3)
        robot.record("50-search")
        let field = robot.app.searchFields.firstMatch
        guard robot.wait(for: field, "the search field", timeout: 8) else { return }
        field.tap()
        field.typeText("fables")
        robot.settle(upTo: 6)
        robot.record("51-search-results")
        XCTAssertFalse(
            // Not "fables": that is in "No Results for “fables”" as well.
            robot.app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'aesop'")).allElementsBoundByIndex.isEmpty,
            "the search photographed no result"
        )
    }

    @MainActor
    func test09Downloads() {
        let robot = launch()
        robot.openTab("Downloads")
        robot.settle(upTo: 3)
        robot.record("60-downloads-before")

        // Download the first album, then look again.
        robot.openTab("Library")
        robot.selectLibrary(tab: 0)
        robot.selectLibrary(filter: 0)
        robot.settle(upTo: 4)
        robot.tapFirstCover()
        // Absent, and rightly, when an earlier run already downloaded this
        // album: the button is then its "Downloaded" state. Not a failure.
        let download = robot.app.buttons.matching(identifier: "arrow.down.circle").firstMatch
        if download.appears(within: 8) {
            download.tap()
            robot.settle(upTo: 4)
            robot.record("61-album-downloading")
        }
        robot.openTab("Downloads")
        robot.settle(upTo: 3)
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
        robot.settle(upTo: 3)
        robot.record("80-downloads-free")

        robot.openTab("Home")
        let settings = robot.app.navigationBars.buttons.firstMatch
        guard robot.wait(for: settings, "the Settings button on Home", timeout: 10) else { return }
        settings.tap()
        robot.settle(upTo: 2)
        robot.record("81-settings-free")

        // The Pro row is the first below the two server rows.
        let proRow = robot.app.cells.element(boundBy: 2)
        guard robot.wait(for: proRow, "the QuietCast Pro row", timeout: 5) else { return }
        proRow.tap()
        robot.settle(upTo: 2.5)
        robot.record("82-pro-page-free")
        robot.scrollDown()
        robot.record("83-pro-page-free-scrolled")

        // Buying, with the stand-in App Store: the page should turn into its
        // thank-you state without being reopened.
        let buy = robot.app.buttons.matching(NSPredicate(format: "label CONTAINS '9.99'")).firstMatch
        if robot.tapIfPresent(buy) {
            robot.settle(upTo: 2.5)
            robot.record("84-pro-page-just-bought")
        }
    }

    @MainActor
    func test12ProAsAnOwner() {
        let robot = launch(pro: "owned")
        robot.openTab("Downloads")
        robot.settle(upTo: 3)
        robot.record("85-downloads-owner")
        robot.openTab("Home")
        let settings = robot.app.navigationBars.buttons.firstMatch
        guard robot.wait(for: settings, "the Settings button on Home", timeout: 10) else { return }
        settings.tap()
        robot.settle(upTo: 2)
        robot.record("86-settings-owner")
        let proRow = robot.app.cells.element(boundBy: 2)
        guard robot.wait(for: proRow, "the QuietCast Pro row", timeout: 5) else { return }
        proRow.tap()
        robot.settle(upTo: 2.5)
        robot.record("87-pro-page-owner")
    }

    /// Music Assistant (§3.101), over an invented one: neither demo server has
    /// one, and the developer's names the rooms of their house.
    @MainActor
    func test14Speakers() {
        continueAfterFailure = true
        let robot = QuietCastRobot(test: self, extraArguments: [
            "-quietcastShowcase", "-quietcastSpeakers", "-quietcastPro", "owned", "-quietcast.onboardingComplete", "YES"
        ])
        robot.app.launch()
        guard robot.wait(for: robot.tab("Home"), "the tab bar", timeout: 30) else { return }
        robot.waitForSplash()
        robot.openTab("Library")
        robot.selectLibrary(tab: 1)
        robot.selectLibrary(filter: 0)
        robot.settle(upTo: 4)
        robot.tapFirstCover()
        robot.settle(upTo: 4)
        guard let play = robot.pagePlayButton() else { return XCTFail("No Play button on the book page") }
        play.tap()
        robot.settle(upTo: 4)
        guard robot.openPlayer() else { return }
        robot.settle(upTo: 3)
        robot.record("100-player-with-speakers")
        robot.assertPlayerFits("spoken")
        let speaker = robot.app.buttons.matching(identifier: "hifispeaker").firstMatch
        // At the largest text sizes the player scrolls.
        for _ in 0..<3 where !(speaker.exists && speaker.isHittable) {
            // From the line under the progress bar, which keeps a drag begun on
            // it for itself.
            robot.app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.71))
                .press(forDuration: 0.05, thenDragTo: robot.app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)))
            robot.settle(upTo: 2)
            robot.record("100b-scrolled")
        }
        guard robot.tapIfPresent(speaker) else {
            return XCTFail("No speaker button in the player")
        }
        robot.settle(upTo: 3)
        robot.record("101-speakers")
        let bedroom = robot.app.buttons.matching(NSPredicate(format: "label CONTAINS 'Bedroom'")).firstMatch
        guard robot.wait(for: bedroom, "the Bedroom speaker", timeout: 5) else { return }
        bedroom.tap()
        let bar = robot.app.buttons.matching(identifier: "playHere").firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 8), "no bar to bring it back with")
        robot.settle(upTo: 6)
        robot.record("102-handed-over")
        // The speaker's own controls (§3.110), from the bar.
        let controls = robot.app.buttons.matching(identifier: "speakerControls").firstMatch
        if robot.tapIfPresent(controls) {
            let volume = robot.app.sliders.matching(identifier: "remoteVolume").firstMatch
            XCTAssertTrue(volume.waitForExistence(timeout: 8), "no volume slider for a speaker that has a volume")
            XCTAssertTrue(robot.app.buttons.matching(identifier: "remotePlayPause").firstMatch.exists, "no play or pause for the speaker")
            XCTAssertTrue(robot.app.buttons.matching(identifier: "remotePlayHere").firstMatch.exists, "no way back in the speaker's controls")
            robot.settle(upTo: 2)
            robot.record("102a-speaker-controls")
            // Done, by where it is: its word is the language's.
            robot.app.navigationBars.buttons.allElementsBoundByIndex.last { $0.isHittable }?.tap()
            robot.settle(upTo: 2)
        } else {
            XCTFail("The speaker bar does not open the speaker's controls")
        }
        robot.app.buttons.matching(identifier: "playHere").firstMatch.tap()
        let mini = robot.app.descendants(matching: .any).matching(identifier: "miniPlayer").firstMatch
        XCTAssertTrue(mini.waitForExistence(timeout: 8), "it did not come back to the phone")
        robot.record("102b-brought-back")

        robot.openTab("Home")
        guard robot.tapIfPresent(robot.app.navigationBars.buttons.firstMatch) else { return XCTFail("No Settings") }
        robot.settle(upTo: 2)
        // Servers is the first row; `test10Settings` walks the rest.
        robot.app.cells.firstMatch.tap()
        robot.settle(upTo: 2)
        robot.record("102c-servers")
        let books = robot.app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Audiobookshelf'")).firstMatch
        if robot.tapIfPresent(books) {
            robot.settle(upTo: 2)
            robot.record("102d-server-status")
            // Cancel, at the leading edge; the bar underneath has only Done.
            robot.app.navigationBars.buttons.allElementsBoundByIndex.first { $0.isHittable && $0.frame.minX < 60 }?.tap()
            robot.settle(upTo: 2)
        } else {
            XCTFail("No Audiobookshelf row")
        }
        let row = robot.app.buttons.matching(NSPredicate(format: "label CONTAINS 'Music Assistant'")).firstMatch
        for _ in 0..<3 where !(row.exists && row.isHittable) { robot.scrollDown() }
        guard robot.wait(for: row, "the Music Assistant row", timeout: 5) else { return }
        row.tap()
        robot.settle(upTo: 2)
        robot.record("103-music-assistant-connected")
        robot.scrollDown()
        robot.app.buttons.matching(NSPredicate(format: "identifier == 'Disconnect' OR label == 'Disconnect'")).firstMatch.tap()
        robot.settle(upTo: 2)
        robot.scrollUp()
        robot.record("104-music-assistant-setup")
    }

    @MainActor
    func test10Settings() {
        let robot = launch()
        // Home's only bar button.
        let settings = robot.app.navigationBars.buttons.firstMatch
        guard robot.wait(for: settings, "the Settings button on Home", timeout: 10) else { return }
        settings.tap()
        robot.settle(upTo: 2)
        robot.record("70-settings")

        // Every row that opens a page, in order, by position: the rows carry
        // translated titles, and the tour runs in more than one language.
        //
        // **The rows are buttons, not cells.** On iOS 27 a `List` row whose
        // content is a button is reported as that button and nothing else,
        // so `app.cells` held one element and this loop photographed the
        // Servers sheet and stopped: thirteen pages of Settings went unseen,
        // with the test passing (found 2026-11-15, when the new Listening
        // switches were looked for and were not in any picture).
        func rows() -> XCUIElementQuery {
            for list in [robot.app.collectionViews, robot.app.tables, robot.app.scrollViews]
            where list.firstMatch.exists && list.firstMatch.buttons.count > 1 {
                return list.firstMatch.buttons
            }
            return robot.app.cells
        }
        let count = min(rows().count, 14)
        XCTAssertGreaterThan(count, 5, "Settings' rows were not found, so nothing past the first was photographed")
        for index in 0..<count {
            var row = rows().element(boundBy: index)
            // Further down the page, first.
            if row.exists, !row.isHittable { robot.app.swipeUp(velocity: .slow); robot.settle(upTo: 0.8) }
            if !row.exists || !row.isHittable {
                // Whatever the last row presented is still up, or took
                // Settings away with it (QuietCast Pro replaces the sheet).
                leave(robot)
                if rows().count < count {
                    let reopen = robot.app.navigationBars.buttons.firstMatch
                    if reopen.exists, reopen.isHittable { reopen.tap(); robot.settle(upTo: 2) }
                }
                row = rows().element(boundBy: index)
                if row.exists, !row.isHittable { robot.app.swipeUp(velocity: .slow); robot.settle(upTo: 0.8) }
            }
            guard row.exists, row.isHittable else { continue }
            row.tap()
            robot.settle(upTo: 2)
            robot.record("71-settings-row-\(String(format: "%02d", index))")
            if robot.isPushed {
                robot.scrollDown()
                robot.record("71-settings-row-\(String(format: "%02d", index))-scrolled")
                robot.scrollUp()
                robot.goBack()
            } else if !rows().element(boundBy: index).isHittable {
                leave(robot)
            }
            robot.settle(upTo: 1.2)
            _ = settings
        }
    }

    /// Add a podcast (1.3), over the showcase library: only a server's admin
    /// is offered it, and the public demo account is not one, so the demo
    /// tour can show nothing of it. The showcase's Audiobookshelf stands in
    /// for an admin's, with a directory of invented shows.
    ///
    /// Found by position, so it runs in every language: the first tile of
    /// Shows is Add a podcast, and Return searches. The invented shows keep
    /// their English names in every language.
    @MainActor
    func test13AddPodcast() {
        continueAfterFailure = true
        let robot = QuietCastRobot(
            test: self,
            extraArguments: ["-quietcastShowcase", "-quietcastPro", "owned", "-quietcast.onboardingComplete", "YES"]
        )
        robot.app.launch()
        // Left running, the showcase answers for a library nobody signed in
        // to: put away before the next thing uses this simulator.
        addTeardownBlock { @MainActor in robot.app.terminate() }
        guard robot.wait(for: robot.tab("Home"), "the tab bar", timeout: 30) else { return }
        robot.openTab("Library")
        robot.selectLibrary(tab: 2)
        robot.selectLibrary(filter: 0)
        robot.settle(upTo: 3)
        robot.record("90-podcasts-as-admin")

        robot.tapFirstCover()
        robot.settle(upTo: 2)
        robot.record("91-add-podcast")

        let field = robot.app.textFields.firstMatch
        guard robot.wait(for: field, "the podcast search field", timeout: 5) else { return }
        field.tap()
        field.typeText("history\n")
        robot.settle(upTo: 3)
        robot.record("92-add-podcast-results")

        // One not in the library, so its page has Subscribe on it, then the
        // one that is.
        let fresh = robot.button(containing: "History of Tea")
        guard robot.wait(for: fresh, "a result that is not subscribed", timeout: 5) else { return }
        fresh.tap()
        robot.settle(upTo: 3)
        robot.record("93-add-podcast-show")
        robot.scrollDown()
        robot.record("94-add-podcast-show-scrolled")
        robot.scrollUp()
        robot.goBack()
        let known = robot.button(containing: "Small Hours History")
        if known.exists {
            known.tap()
            robot.settle(upTo: 3)
            robot.record("95-add-podcast-subscribed")
        }
    }

    /// Puts away whatever is over Settings: a sheet's own Done (the last
    /// button of the last bar), or, for something the system presented, a
    /// swipe down.
    @MainActor
    private func leave(_ robot: QuietCastRobot) {
        let bars = robot.app.navigationBars
        if bars.count > 0 {
            let bar = bars.element(boundBy: bars.count - 1)
            let done = bar.buttons.element(boundBy: max(0, bar.buttons.count - 1))
            if done.exists, done.isHittable {
                done.tap()
                robot.settle(upTo: 1.2)
                return
            }
        }
        robot.app.swipeDown(velocity: .fast)
        robot.settle(upTo: 1.2)
    }
}
