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
        // The page's tracks come from the server, and its Play with them:
        // a slow answer was photographed as a page of placeholders and
        // failed as "no Play button" (the German lane, 2026-12-28).
        for _ in 0..<12 where robot.pagePlayButton() == nil { robot.pause(1) }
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
        // The album has to have started. Until the server answers, the
        // player is still on what the last test left cued, a book, and
        // this test photographed that as "the music player" and failed on
        // its menu (2026-12-28). A book's row begins with Chapters.
        for _ in 0..<20 where robot.playerAction("list.bullet").exists { robot.pause(1) }
        XCTAssertFalse(
            robot.playerAction("list.bullet").exists,
            "The album's Play had not started music after 20 seconds: the player is still on a book"
        )
        robot.record("13-player-music")
        robot.assertPlayerIsUsable("music")

        if robot.tapIfPresent(robot.app.buttons.matching(identifier: "list.bullet").firstMatch) {
            robot.settle(upTo: 2)
            robot.record("14-queue")
            robot.app.swipeDown(velocity: .fast)
            robot.settle(upTo: 1.5)
        } else {
            XCTFail("The music player's bar has no queue")
        }
        // Speed is behind More for music (1.4): few change the speed of a
        // song, and the row has four places.
        if robot.openPlayerMore() {
            robot.record("13b-player-music-more"); robot.noteMenu("13b-player-music-more")
            let speed = robot.moreItem("more.speed")
            if QuietCastRobot.canFindMoreItems {
                XCTAssertTrue(speed.appears(within: 3), "More has no Speed for music")
            }
            if robot.tapIfPresent(speed) {
                robot.settle(upTo: 2)
                robot.record("15-speed")
                robot.dismissSheet()
            } else {
                robot.closeMenu()
            }
        }
        if robot.tapIfPresent(robot.playerAction("moon")) {
            robot.settle(upTo: 2)
            robot.record("16-sleep-timer")
            robot.dismissSheet()
        } else {
            XCTFail("The music player has no sleep timer")
        }
        // Where it plays, and how loud: in the bar, on one sheet.
        if robot.openOutput() {
            robot.record("101b-output-volume")
            robot.app.navigationBars.buttons.allElementsBoundByIndex.last { $0.isHittable }?.tap()
            robot.settle(upTo: 1.5)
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
        // The new playlist's page opens once the list has been fetched
        // again, which is a request to the server: a screen that has merely
        // stopped changing is the list, still waiting (2026-12-27, when the
        // demo server took a few seconds and "Add songs" was not there).
        robot.wait(for: robot.button(robot.word("Add songs")), "the new playlist's page, with Add songs", timeout: 20)
        robot.settle(upTo: 2)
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
            // Until the server has taken it. A row is "Add" while its song
            // is being sent, so a screen that has stopped changing is not a
            // song added: on a slow evening the second tap below landed on
            // the first row again and the playlist held one song twice.
            robot.wait(for: robot.button(robot.word("Added")), "the first song marked as added", timeout: 20)
            robot.settle(upTo: 2)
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
        XCTAssertTrue(robot.isShowingLibrary(tab: 1), "the book stop is not on Audiobooks")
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
        robot.assertPlayerIsUsable("spoken")

        // Chapters is the first of a book's actions, dimmed where there are
        // none: the demo's first book may be either.
        let chapters = robot.playerAction("list.bullet")
        XCTAssertTrue(chapters.exists, "A book's player has no Chapters")
        if chapters.isEnabled, robot.tapIfPresent(chapters) {
            robot.settle(upTo: 2)
            robot.record("34-chapters")
            robot.dismissSheet()
        }
        // A bookmark is made from More (1.4). It was a round button whose
        // list, and Mark played, were behind a long press nothing showed.
        if robot.openPlayerMore() {
            robot.record("33b-player-spoken-more"); robot.noteMenu("33b-player-spoken-more")
            let add = robot.moreItem("more.addBookmark")
            if QuietCastRobot.canFindMoreItems {
                XCTAssertTrue(robot.moreItem("more.markPlayed").appears(within: 3), "More has no Mark played for a book")
                XCTAssertTrue(robot.moreItem("more.download").exists, "More has no Download for a book")
                XCTAssertTrue(add.exists, "More has no Add bookmark on a server that keeps bookmarks")
                XCTAssertTrue(robot.moreItem("more.bookmarks").exists, "More has no way to the list of bookmarks")
            }
            if robot.tapIfPresent(add) {
                robot.settle(upTo: 3)
                robot.record("35-bookmark-added")
            } else {
                robot.closeMenu()
            }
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

    /// A book with chapters, from the showcase library: the demo server's
    /// first book has none, and the chapter's name on the status line, the
    /// book's own place between the scrubber's two times and a list behind
    /// Chapters are what a chaptered book adds (1.4). "Player" in its name,
    /// so `qc uitest tour:player` photographs it.
    @MainActor
    func test06bChapteredBookPlayer() {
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
        robot.waitForSplash()
        robot.openTab("Library")
        robot.selectLibrary(tab: 1)
        XCTAssertTrue(robot.isShowingLibrary(tab: 1), "the chaptered book stop is not on Audiobooks")
        robot.selectLibrary(filter: 0)
        robot.settle(upTo: 4)
        robot.tapFirstCover()
        robot.settle(upTo: 4)
        guard let play = robot.pagePlayButton() else { return XCTFail("No Play button on the book page") }
        play.tap()
        robot.settle(upTo: 4)
        guard robot.openPlayer() else { return }
        robot.settle(upTo: 3)
        robot.record("33c-player-book-chapters")
        robot.assertPlayerIsUsable("book")

        // What a chaptered book adds, each found and not assumed.
        XCTAssertTrue(
            robot.app.descendants(matching: .any).matching(identifier: "player.chapter").firstMatch.exists,
            "the chapter's name is not on the status line"
        )
        XCTAssertTrue(
            robot.app.descendants(matching: .any).matching(identifier: "scrubber.detail").firstMatch.exists,
            "the book's own place is not shown with the chapter's scrubber"
        )
        let chapters = robot.playerAction("list.bullet")
        XCTAssertTrue(chapters.exists && chapters.isEnabled, "Chapters is not offered for a book that has them")
        if robot.tapIfPresent(chapters) {
            robot.settle(upTo: 2)
            robot.record("34b-chapters-book")
            robot.dismissSheet()
        }
        if robot.tapIfPresent(robot.playerAction("moon")) {
            robot.settle(upTo: 2)
            robot.record("34c-sleep-book")
            robot.dismissSheet()
        }
        if robot.openPlayerMore() {
            robot.record("33d-player-book-more"); robot.noteMenu("33d-player-book-more")
            robot.closeMenu()
        }
        robot.pausePlayback()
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
        robot.assertPlayerIsUsable("spoken")
        // Output is in the bar (1.4), where it does not scroll away at the
        // largest text sizes: the volume, this iPhone's outputs and the
        // speakers, on one sheet.
        guard robot.openOutput() else { return }
        robot.settle(upTo: 2)
        robot.record("101-speakers")
        let bedroom = robot.app.buttons.matching(NSPredicate(format: "label CONTAINS 'Bedroom'")).firstMatch
        // At the largest text sizes the speakers are under the volume and the
        // phone's own row: a list makes only the rows near the screen.
        for _ in 0..<3 where !(bedroom.exists && bedroom.isHittable) { robot.scrollDown() }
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
            // A second opening, which starts at the height the first came
            // to. The simulator's log is read for what each opening says.
            if robot.tapIfPresent(controls) {
                XCTAssertTrue(volume.waitForExistence(timeout: 8), "the speaker's controls did not open a second time")
                robot.settle(upTo: 2)
                robot.record("102a2-speaker-controls-again")
                robot.app.navigationBars.buttons.allElementsBoundByIndex.last { $0.isHittable }?.tap()
                robot.settle(upTo: 2)
            }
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
            // A saved server's page with nothing changed has Done and no
            // Cancel (1.4). The test looked for Cancel at the leading edge,
            // found nothing, and photographed this page as Music Assistant's.
            let done = robot.app.buttons["server-done"]
            XCTAssertTrue(done.waitForExistence(timeout: 3), "A saved server's page has no Done")
            done.tap()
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

    /// A saved server's page, and its address at home (1.4): the page
    /// titled with the server's name, At home behind a row under Advanced,
    /// an address refused with the reason said, one kept though nothing
    /// answers there, with which address is in use on the status above, and
    /// the same machine offered to the other server. Then taken away again,
    /// so the scratch simulator is left as it was found: a home address that
    /// never answers costs every later launch the two seconds it is waited
    /// for.
    ///
    /// Everything is found by identifier and the result by what the field
    /// then holds, so this runs in every language.
    @MainActor
    func test10ServerAddress() {
        let robot = launch()
        guard robot.tapIfPresent(robot.app.navigationBars.buttons.firstMatch) else { return XCTFail("No Settings") }
        robot.settle(upTo: 2)
        // Servers is the first row.
        robot.app.cells.firstMatch.tap()
        robot.settle(upTo: 2)
        let music = robot.app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Navidrome'")).firstMatch
        guard robot.tapIfPresent(music) else { return XCTFail("No Navidrome row") }
        robot.settle(upTo: 2)

        // A saved server's page manages a connection (1.4): its name for a
        // title, Done and no Connect while nothing has changed, and its
        // options behind two rows under Advanced.
        XCTAssertTrue(robot.app.navigationBars["Navidrome"].exists, "a saved server's page is not titled with its name")
        let done = robot.app.buttons["server-done"]
        XCTAssertTrue(done.exists, "a saved server's page has no Done")
        XCTAssertFalse(robot.app.buttons["save-server"].exists, "Save is offered with nothing changed")
        let any = robot.app.descendants(matching: .any)
        let atHome = any.matching(identifier: "at-home").firstMatch
        for _ in 0..<4 where !(atHome.exists && atHome.isHittable) { robot.scrollDown() }
        XCTAssertTrue(any.matching(identifier: "request-headers").firstMatch.exists, "no Request headers row under Advanced")
        guard robot.wait(for: atHome, "the At home row", timeout: 5) else { return }
        robot.record("105a-server-advanced")

        /// Opens At home from the server's page, where its field now lives.
        func openAtHome() -> XCUIElement? {
            for _ in 0..<4 where !(atHome.exists && atHome.isHittable) { robot.scrollDown() }
            guard robot.tapIfPresent(atHome) else {
                XCTFail("The At home row does not open")
                return nil
            }
            robot.settle(upTo: 2)
            let field = robot.app.textFields["home-address"]
            guard robot.wait(for: field, "the address at home", timeout: 5) else { return nil }
            return field
        }
        /// Back to the server's page: the one button at the leading edge.
        func leaveAtHome() {
            robot.app.navigationBars.buttons.allElementsBoundByIndex.first { $0.isHittable && $0.frame.minX < 60 }?.tap()
            robot.settle(upTo: 2)
        }
        func enter(_ text: String, in field: XCUIElement) {
            // At its trailing edge: a tap in the middle of a field puts the
            // cursor in the middle of what it holds, and the deletes then
            // left the end of the last address on the end of this one.
            //
            // More than once, because at an accessibility text size an
            // address is wider than its field and the trailing edge is the
            // middle of it all the same: the large tour typed the second
            // address in front of "org:443" and was told, rightly, that it
            // was not one. What is left after the first pass fits.
            for _ in 0..<3 {
                field.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
                let held = (field.value as? String) ?? ""
                guard !held.isEmpty, held != field.placeholderValue else { break }
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: held.count + 2))
            }
            field.typeText(text + "\n")
        }

        guard let field = openAtHome() else { return }
        robot.record("105-server-at-home")

        // The server's own address, spelt another way: refused, and why.
        enter("demo.navidrome.org:443", in: field)
        robot.settle(upTo: 4)
        robot.record("105b-at-home-refused")
        XCTAssertTrue(any.matching(identifier: "home-failed").firstMatch.exists, "a refused address is not said to be")

        // An address on a private network where nothing answers: kept, for
        // when the listener is at home, and said to be so.
        enter("http://192.168.254.253:4533", in: field)
        let kept = NSPredicate(format: "value == 'http://192.168.254.253:4533'")
        let saved = XCTNSPredicateExpectation(predicate: kept, object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 12), .completed, "the address at home was not kept")
        robot.settle(upTo: 2)
        robot.record("105c-at-home-kept")
        leaveAtHome()
        robot.scrollUp()
        robot.record("105d-reached-by")
        // The page it came back to still has nothing to save: opening At
        // home is not an edit to the sign-in (C2, and the form filled once).
        XCTAssertTrue(done.exists, "coming back from At home left the server's page asking to be saved")

        // The other server is offered the same machine on its own port
        // (1.4), and nothing is saved when nothing answers there.
        done.tap()
        robot.settle(upTo: 2)
        let books = robot.app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Audiobookshelf'")).firstMatch
        if robot.tapIfPresent(books) {
            robot.settle(upTo: 2)
            if let other = openAtHome() {
                let use = robot.app.buttons["home-use-suggestion"]
                XCTAssertTrue(use.appears(within: 4), "the other server's address at home is not offered here")
                robot.record("105g-at-home-suggested")
                if robot.tapIfPresent(use) {
                    let said = any.matching(identifier: "home-failed").firstMatch
                    XCTAssertTrue(said.waitForExistence(timeout: 15), "an offer nothing answered at was not said to be")
                    robot.record("105h-at-home-nothing-answered")
                    let held = (other.value as? String) ?? ""
                    XCTAssertFalse(held.contains("192.168.254.253"), "an address nothing answered at was kept")
                }
                leaveAtHome()
            }
            robot.app.buttons["server-done"].tap()
            robot.settle(upTo: 2)
        } else {
            XCTFail("No Audiobookshelf row")
        }

        // And away again.
        guard robot.tapIfPresent(music) else { return XCTFail("No Navidrome row to tidy up through") }
        robot.settle(upTo: 2)
        guard let again = openAtHome() else { return }
        enter("", in: again)
        robot.settle(upTo: 4)
        robot.record("105e-at-home-removed")
        let held = (again.value as? String) ?? ""
        XCTAssertFalse(held.contains("192.168.254.253"), "the address at home was left on the scratch simulator")
    }

    /// A server already reached on the home network is told an address at
    /// home is not needed, with a way to add one all the same (1.4). Over
    /// the showcase library, whose servers are at `home.arpa` names.
    @MainActor
    func test10bServerAtHomeNotNeeded() {
        continueAfterFailure = true
        let robot = QuietCastRobot(
            test: self,
            extraArguments: ["-quietcastShowcase", "-quietcastPro", "owned", "-quietcast.onboardingComplete", "YES"]
        )
        robot.app.launch()
        addTeardownBlock { @MainActor in robot.app.terminate() }
        guard robot.wait(for: robot.tab("Home"), "the tab bar", timeout: 30) else { return }
        robot.waitForSplash()
        guard robot.tapIfPresent(robot.app.navigationBars.buttons.firstMatch) else { return XCTFail("No Settings") }
        robot.settle(upTo: 2)
        robot.app.cells.firstMatch.tap()
        robot.settle(upTo: 2)
        let music = robot.app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Navidrome'")).firstMatch
        guard robot.tapIfPresent(music) else { return XCTFail("No Navidrome row") }
        robot.settle(upTo: 3)
        let any = robot.app.descendants(matching: .any)
        let atHome = any.matching(identifier: "at-home").firstMatch
        for _ in 0..<4 where !(atHome.exists && atHome.isHittable) { robot.scrollDown() }
        guard robot.tapIfPresent(atHome) else { return XCTFail("No At home row") }
        robot.settle(upTo: 2)
        XCTAssertTrue(
            any.matching(identifier: "home-not-needed").firstMatch.waitForExistence(timeout: 5),
            "a server on the home network is still asked for an address at home"
        )
        XCTAssertFalse(robot.app.textFields["home-address"].exists, "the field is shown before it is asked for")
        robot.record("105f-at-home-not-needed")
        if robot.tapIfPresent(robot.app.buttons["home-add"]) {
            XCTAssertTrue(robot.app.textFields["home-address"].waitForExistence(timeout: 4), "Add an address shows no field")
            robot.record("105f2-at-home-added-anyway")
        } else {
            XCTFail("No way to add an address all the same")
        }
    }

    /// 1.4 (§3.114, §3.115): a server's page offers an API key for
    /// Audiobookshelf, with no username asked, and a page of request headers
    /// for a server behind an access gateway. The headers are saved to the
    /// demo server with no sign-in asked again, said to answer, and taken
    /// away again so the scratch simulator is left as it was found.
    ///
    /// Everything is found by identifier or position, so this runs in every
    /// language. The values typed are made up: nothing of anyone's is sent.
    @MainActor
    func test10ServerKeyAndHeaders() {
        let robot = launch()
        guard robot.tapIfPresent(robot.app.navigationBars.buttons.firstMatch) else { return XCTFail("No Settings") }
        robot.settle(upTo: 2)
        robot.app.cells.firstMatch.tap()
        robot.settle(upTo: 2)
        let books = robot.app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Audiobookshelf'")).firstMatch
        guard robot.tapIfPresent(books) else { return XCTFail("No Audiobookshelf row") }
        robot.settle(upTo: 2)

        // The second way to sign in: the username goes, the secret is a key.
        let ways = robot.app.segmentedControls.firstMatch
        guard robot.wait(for: ways, "password or API key", timeout: 5) else { return }
        let fieldsBefore = robot.app.textFields.count
        ways.buttons.element(boundBy: 1).tap()
        robot.settle(upTo: 1)
        robot.record("106-api-key")
        XCTAssertLessThan(robot.app.textFields.count, fieldsBefore, "an Audiobookshelf key was still asked for a username")
        ways.buttons.element(boundBy: 0).tap()

        let row = robot.app.buttons["request-headers"]
        for _ in 0..<4 where !(row.exists && row.isHittable) { robot.scrollDown() }
        guard robot.wait(for: row, "the request headers row", timeout: 5) else { return }
        robot.record("106b-headers-row")
        row.tap()
        robot.settle(upTo: 2)
        robot.record("106c-headers-none")

        let preset = robot.app.buttons["add-cloudflare-headers"]
        guard robot.wait(for: preset, "the Cloudflare Access button", timeout: 5) else { return }
        preset.tap()
        robot.settle(upTo: 1)
        let values = robot.app.secureTextFields
        XCTAssertFalse(robot.app.buttons["Passwords"].exists, "a header's value was taken for a password")
        XCTAssertEqual(values.count, 2, "the two Cloudflare Access headers were not added")
        guard values.count == 2 else { return }
        robot.record("106d-headers-names")
        XCTAssertFalse(robot.app.buttons["save-headers"].exists, "Save was offered for names with no values")

        for (index, text) in ["tour.access", "tour-made-up"].enumerated() {
            let value = values.element(boundBy: index)
            value.tap()
            value.typeText(text)
        }
        let save = robot.app.buttons["save-headers"]
        for _ in 0..<3 where !(save.exists && save.isHittable) { robot.scrollDown() }
        guard robot.wait(for: save, "Save", timeout: 5) else { return }
        robot.record("106e-headers-typed")
        save.tap()
        let said = robot.app.staticTexts["headers-said"]
        guard robot.wait(for: said, "what the address made of them", timeout: 40) else { return }
        robot.record("106f-headers-saved")
        XCTAssertFalse(save.exists, "Save stayed after saving")

        // And away again.
        let remove = robot.app.buttons["remove-header"]
        // However many there are: a run that stopped part way leaves one.
        for _ in 0..<6 where robot.app.secureTextFields.count > 0 {
            robot.scrollUp()
            guard robot.wait(for: remove.firstMatch, "Remove header", timeout: 5) else { return }
            remove.firstMatch.tap()
            robot.settle(upTo: 1)
        }
        XCTAssertEqual(robot.app.secureTextFields.count, 0, "a header was left on the page")
        XCTAssertFalse(
            robot.app.staticTexts["Save Password?"].exists || robot.app.buttons["Not Now"].exists,
            "iOS offered to keep a header's value as a password"
        )
        guard robot.wait(for: save, "Save, to remove them", timeout: 5) else { return }
        save.tap()
        guard robot.wait(for: said, "that they were removed", timeout: 40) else { return }
        robot.record("106g-headers-removed")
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

        // Every row that opens a page, in order down the list. Not by its
        // words (the tour runs in more than one language) and **not by its
        // position either**: a `List` makes only the rows on screen, so at
        // an accessibility text size four rows existed, the count was four,
        // and the tour photographed four pages of Settings and stopped
        // (2026-12-27, the first whole tour at large text). So: the first
        // row on screen that has not been opened yet, and scroll when there
        // is none.
        //
        // **The rows are buttons, not cells.** On iOS 27 a `List` row whose
        // content is a button is reported as that button and nothing else,
        // so `app.cells` held one element and an earlier loop photographed
        // the Servers sheet and stopped: thirteen pages of Settings went
        // unseen, with the test passing (found 2026-11-15).
        // The bar on top: Home's own is still underneath the sheet.
        let bars = robot.app.navigationBars
        let title = bars.element(boundBy: max(0, bars.count - 1)).identifier
        func settingsIsUp() -> Bool { !title.isEmpty && robot.app.navigationBars[title].exists }
        func rows() -> [XCUIElement] {
            robot.app.collectionViews.firstMatch.buttons.allElementsBoundByIndex.filter {
                $0.exists && $0.isHittable && !$0.label.isEmpty
            }
        }
        // A row is known by its title, the label up to the first comma:
        // what follows is its subtitle, and **a subtitle changes**. Refresh
        // libraries reads "Up to date with your servers" once tapped; taken
        // for a different row it was tapped again, and taken for a row that
        // had gone it was read as a sheet over Settings, which was closed.
        func name(of row: XCUIElement) -> String {
            String(row.label.split(separator: ",").first ?? Substring(row.label))
        }
        var opened: [String] = []
        var fruitless = 0
        while opened.count < 14, fruitless < 8 {
            if !settingsIsUp() {
                // Whatever the last row presented is still up, or took
                // Settings away with it (QuietCast Pro replaces the sheet).
                leave(robot)
                if !settingsIsUp() {
                    let reopen = robot.app.navigationBars.buttons.firstMatch
                    if reopen.appears(within: 4), reopen.isHittable { reopen.tap(); robot.settle(upTo: 2) }
                }
                fruitless += 1
                continue
            }
            guard let row = rows().first(where: { !opened.contains(name(of: $0)) }) else {
                robot.app.swipeUp(velocity: .slow)
                robot.settle(upTo: 0.8)
                fruitless += 1
                continue
            }
            fruitless = 0
            let stop = "71-settings-row-\(String(format: "%02d", opened.count))"
            opened.append(name(of: row))
            row.tap()
            robot.settle(upTo: 2)
            robot.record(stop)
            if robot.isPushed {
                robot.scrollDown()
                robot.record("\(stop)-scrolled")
                robot.scrollUp()
                robot.goBack()
            } else if settingsIsUp(), rows().isEmpty {
                // A sheet over Settings: none of its rows can be touched.
                leave(robot)
            }
            robot.settle(upTo: 1.2)
        }
        XCTAssertGreaterThan(opened.count, 5, "Settings has more rows than were opened, so pages of it went unphotographed")
    }

    /// What a review of the whole app wants and no other stop shows: the
    /// menu under a long press, a download's own page, every answer in Help
    /// opened, and a search that finds nothing.
    ///
    /// After the stop that downloads an album, so there is a download to
    /// open. Nothing here is found by its words: the tour runs in more than
    /// one language.
    @MainActor
    func test16MenusHelpAndNothingFound() {
        let robot = launch()

        // A long press on the first album.
        robot.openTab("Library")
        robot.selectLibrary(tab: 0)
        robot.selectLibrary(filter: 0)
        robot.settle(upTo: 4)
        robot.pressFirstCover()
        robot.settle(upTo: 2)
        robot.record("120-album-menu")
        robot.dismissAnythingPresented()
        robot.settle(upTo: 1.5)

        // A download's own page: the first wide row of the Downloads tab.
        robot.openTab("Downloads")
        robot.settle(upTo: 3)
        let window = robot.app.windows.firstMatch.frame
        let group = robot.app.collectionViews.firstMatch.buttons.allElementsBoundByIndex.first {
            $0.exists && $0.isHittable && $0.frame.width > window.width * 0.6 && $0.frame.height >= 44
        }
        if let group {
            group.tap()
            robot.settle(upTo: 3)
            robot.record("121-download-page")
            if robot.isPushed { robot.goBack() }
        }

        // Help, each answer opened in turn. A `List` makes only the rows on
        // screen, so this works down the page by what it has not yet seen.
        robot.openTab("Home")
        let settings = robot.app.navigationBars.buttons.firstMatch
        if robot.wait(for: settings, "the Settings button on Home", timeout: 10) {
            settings.tap()
            robot.settle(upTo: 2)
            let help = robot.app.buttons["settings.help"]
            for _ in 0..<6 where !(help.exists && help.isHittable) {
                robot.app.swipeUp(velocity: .slow)
                robot.settle(upTo: 0.8)
            }
            XCTAssertTrue(help.exists && help.isHittable, "Help was not found in Settings, so none of it was photographed")
            if help.exists, help.isHittable {
                help.tap()
                robot.settle(upTo: 2)
                robot.record("130-help")
                var seen: Set<String> = []
                var quietSwipes = 0
                while quietSwipes < 2, seen.count < 60 {
                    let entries = robot.app.collectionViews.firstMatch.buttons.allElementsBoundByIndex.filter {
                        $0.exists && $0.isHittable && !$0.label.isEmpty && !seen.contains($0.label)
                            // Not an answer: it starts the introduction again.
                            && $0.identifier != "help.replay-onboarding"
                    }
                    guard let entry = entries.first else {
                        robot.app.swipeUp(velocity: .slow)
                        robot.settle(upTo: 0.8)
                        quietSwipes += 1
                        continue
                    }
                    quietSwipes = 0
                    let title = entry.label
                    seen.insert(title)
                    entry.tap()
                    robot.settle(upTo: 1.2)
                    robot.record("131-help-\(String(format: "%02d", seen.count))")
                    // Closed again, so the next answer is not pushed off the page.
                    let again = robot.app.collectionViews.firstMatch.buttons[title].firstMatch
                    if again.exists, again.isHittable { again.tap(); robot.settle(upTo: 0.8) }
                }
                XCTAssertGreaterThan(seen.count, 20, "Help has about thirty answers and fewer than that were opened")
                robot.goBack()
            }
            // Settings is closed when the tab bar can be touched again. Its
            // list is part way down, where one swipe scrolls and the next
            // closes; a tab tapped through the sheet opened a row instead.
            for _ in 0..<4 where !robot.tab("Home").isHittable {
                leave(robot)
            }
        }

        // Last, because the keyboard stays up: a search with no answer.
        robot.openTab("Search")
        robot.settle(upTo: 3)
        let field = robot.app.searchFields.firstMatch
        if robot.wait(for: field, "the search field", timeout: 8) {
            field.tap()
            field.typeText("qzxjvk")
            // Until the page says so. It names what was looked for in every
            // language, and six seconds was "Searching" on a slow server.
            let answer = robot.app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'qzxjvk'")).firstMatch
            XCTAssertTrue(answer.appears(within: 30), "the search never said it had found nothing")
            robot.settle(upTo: 2)
            robot.record("122-search-nothing-found")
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
