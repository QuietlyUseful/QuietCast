import XCTest

/// The App Store's pictures.
///
/// The real app, launched with `-quietcastShowcase`, over a library made for
/// the purpose: invented albums and podcasts, public-domain books, and covers
/// the app draws itself (`ShowcaseLibrary` in Core, debug builds only). So
/// nothing in a screenshot belongs to anyone else, which is not true of the
/// developer's own library or of either public demo server.
///
/// Run on a 6.9 inch simulator for the size App Store Connect asks for, and
/// once per language:
///
///     qc uitest showcase max        # English
///     qc uitest showcase max de     # German, and so on
///
/// Each picture is one the listing can use as it stands. The order below is
/// the order they are meant to be shown in.
final class ShowcaseUITests: XCTestCase {

    @MainActor
    private func launch(also extra: [String] = []) -> QuietCastRobot {
        continueAfterFailure = true
        let robot = QuietCastRobot(
            test: self,
            extraArguments: [
                "-quietcastShowcase",
                "-quietcastPro", "owned",
                "-quietcast.onboardingComplete", "YES"
            ] + extra
        )
        robot.app.launch()
        robot.wait(for: robot.tab("Home"), "the tab bar", timeout: 30)
        return robot
    }

    /// Everything in one launch, so what was played for one picture is what
    /// Home is carrying on with in the next.
    @MainActor
    func testPhotographTheListing() {
        let robot = launch()
        robot.pause(4)

        // The Library first: it needs nothing to have been played.
        robot.openTab("Library")
        robot.selectLibrary(tab: 0)
        robot.selectLibrary(filter: 0)
        robot.pause(4)
        robot.record("listing-2-library")

        // An album, and the music player over it.
        robot.tapFirstCover()
        robot.pause(4)
        if let play = robot.pagePlayButton() {
            play.tap()
            robot.pause(5)
        }
        robot.record("listing-3-album")
        if robot.openPlayer() {
            robot.pause(3)
            robot.record("listing-4-player-music")

            // The next track is the one with words. Twenty seconds in, the
            // lyrics are into their second line, so one is lit.
            // The player's own button, not the mini player's behind it,
            // which carries the same symbol and lower down the screen.
            let next = robot.app.buttons.matching(identifier: "forward.end.fill")
                .allElementsBoundByIndex
                .filter { $0.exists && $0.isHittable }
                .min { $0.frame.midY < $1.frame.midY }
            next?.tap()
            robot.pause(20)
            // Lyrics are behind More (1.4), offered when the song has them.
            if robot.openPlayerMore(), robot.tapIfPresent(robot.moreItem("more.lyrics")) {
                robot.pause(2.5)
                robot.record("listing-4b-lyrics")
                // Done, by where it is (its word is the language's). Not a
                // tap above the sheet: on a 6.9 inch screen that lands on the
                // sheet's own title. And not a swipe: once the lyrics have
                // scrolled, a swipe scrolls them back and the sheet stays
                // (2026-12-28), and every picture after this one was of it.
                let close = robot.app.buttons.matching(identifier: "chevron.down").firstMatch
                robot.app.navigationBars.buttons.allElementsBoundByIndex.last { $0.isHittable }?.tap()
                robot.pause(1.5)
                for _ in 0..<2 where !(close.exists && close.isHittable) {
                    robot.app.swipeDown(velocity: .fast)
                    robot.pause(1.5)
                }
            }
            robot.closePlayer()
        }
        robot.pausePlayback()
        robot.goBack()
        guard !robot.app.buttons.matching(identifier: "chevron.down").firstMatch.exists else {
            robot.shot("FAILED-player-still-open")
            return XCTFail("The player is still open; every picture from here on would be of it")
        }

        // A book: its page, then the player with its chapters.
        robot.selectLibrary(tab: 1)
        robot.selectLibrary(filter: 0)
        robot.pause(4)
        robot.tapFirstCover()
        robot.pause(4)
        robot.record("listing-5-book")
        if let play = robot.pagePlayButton() {
            play.tap()
            robot.pause(5)
        }
        if robot.openPlayer() {
            robot.pause(3)
            robot.record("listing-6-player-book")
            robot.closePlayer()
        }
        robot.pausePlayback()
        robot.goBack()

        // Podcasts. **The second tile**: the showcase's listener may add
        // podcasts, so the first tile of Shows is Add a podcast (1.3). The
        // first cover was tapped here until 2026-12-28, and this picture, Home
        // and the purchase page were all the Add a podcast sheet, or missing,
        // in a test that passed.
        robot.selectLibrary(tab: 2)
        robot.selectLibrary(filter: 0)
        robot.pause(4)
        robot.tapFirstCover(column: 1)
        robot.pause(4)
        let back = robot.app.navigationBars.buttons["BackButton"].firstMatch
        guard back.exists, !robot.app.textFields.firstMatch.exists else {
            robot.shot("FAILED-not-a-show")
            return XCTFail("The podcast stop is not on a show's page")
        }
        robot.record("listing-7-podcast")
        robot.goBack()
        robot.selectLibrary(tab: 0)

        // Home last, now that there is an album, a book and an episode to
        // carry on with.
        robot.openTab("Home")
        robot.pause(5)
        guard robot.tab("Home").isSelected, !back.exists, !robot.app.textFields.firstMatch.exists else {
            robot.shot("FAILED-not-home")
            return XCTFail("The Home stop is not on Home")
        }
        robot.record("listing-1-home")

        // And what is sold, as its own page.
        guard robot.tapIfPresent(robot.app.navigationBars.buttons.firstMatch) else {
            return XCTFail("No Settings button on Home")
        }
        robot.pause(2)
        guard robot.tapIfPresent(robot.app.cells.element(boundBy: 2)) else {
            robot.shot("FAILED-no-pro-row")
            return XCTFail("No QuietCast Pro row in Settings")
        }
        robot.pause(2.5)
        robot.record("listing-8-pro")
    }

    /// A speaker at home, over an invented Music Assistant
    /// (`-quietcastSpeakers`): a book handed to the bedroom, and the
    /// speaker's own controls over the page it was started from. A launch of
    /// its own, so every other picture is of the app most people will have.
    ///
    /// **A book, and the second one.** The invented speaker says it is 75
    /// minutes in, which no track of an album can be: handed a song, it had
    /// finished before the picture and there was no speaker left to show.
    /// The second book, so this is not the cover the book player's picture
    /// already has.
    ///
    /// **The speaker's controls and not the Output sheet**: the Simulator
    /// draws no system volume slider, so the Output sheet's first row is two
    /// glyphs with nothing between them, which a phone never shows.
    @MainActor
    func testPhotographASpeaker() {
        let robot = launch(also: ["-quietcastSpeakers"])
        robot.pause(4)
        robot.openTab("Library")
        robot.selectLibrary(tab: 1)
        robot.selectLibrary(filter: 0)
        robot.pause(4)
        robot.tapFirstCover(column: 1)
        robot.pause(4)
        guard let play = robot.pagePlayButton() else { return XCTFail("No Play button on the book page") }
        play.tap()
        robot.pause(5)
        guard robot.openPlayer(), robot.openOutput() else { return }
        let bedroom = robot.app.buttons.matching(NSPredicate(format: "label CONTAINS 'Bedroom'")).firstMatch
        for _ in 0..<3 where !(bedroom.exists && bedroom.isHittable) { robot.scrollDown() }
        guard robot.wait(for: bedroom, "the Bedroom speaker", timeout: 5) else { return }
        bedroom.tap()
        let controls = robot.app.buttons.matching(identifier: "speakerControls").firstMatch
        guard robot.wait(for: controls, "the bar of a speaker that is playing", timeout: 8) else { return }
        robot.pause(3)
        controls.tap()
        let volume = robot.app.sliders.matching(identifier: "remoteVolume").firstMatch
        // No picture without the thing it is a picture of: the first run of
        // this stop recorded an album page with nothing playing.
        guard volume.waitForExistence(timeout: 8) else { return XCTFail("The speaker's controls did not open") }
        robot.pause(2.5)
        robot.record("listing-9-speakers")
    }

    /// A saved server's page, reached by its address at home
    /// (`-quietcastShowcaseAtHome`): the picture for somebody who runs their
    /// own server and wants to know how the app gets to it.
    @MainActor
    func testPhotographAServersPage() {
        let robot = launch(also: ["-quietcastShowcaseAtHome"])
        robot.pause(4)
        guard robot.tapIfPresent(robot.app.navigationBars.buttons.firstMatch) else {
            return XCTFail("No Settings button on Home")
        }
        robot.pause(2)
        // Servers is the first row of Settings.
        robot.app.cells.firstMatch.tap()
        robot.pause(2)
        let music = robot.app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Navidrome'")).firstMatch
        guard robot.wait(for: music, "the Navidrome row", timeout: 5) else { return }
        music.tap()
        guard robot.app.buttons["server-done"].waitForExistence(timeout: 8) else {
            return XCTFail("The saved server's page did not open")
        }
        // One element to accessibility: "Reached by, Home address".
        let reached = robot.app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'Home address'")).firstMatch
        XCTAssertTrue(
            reached.exists || !QuietCastRobot.isEnglish,
            "The page does not say the server is reached by its address at home"
        )
        robot.pause(2.5)
        robot.record("listing-10-server")
    }

    /// The in-app purchase's own review screenshot, which App Store Connect
    /// asks for separately: the page a listener who has not bought QuietCast
    /// Pro sees, with the price and the button.
    @MainActor
    func testPhotographThePurchaseForReview() {
        continueAfterFailure = true
        let robot = QuietCastRobot(
            test: self,
            extraArguments: [
                "-quietcastShowcase",
                "-quietcastPro", "free",
                "-quietcast.onboardingComplete", "YES"
            ]
        )
        robot.app.launch()
        robot.wait(for: robot.tab("Home"), "the tab bar", timeout: 30)
        robot.pause(3)
        guard robot.tapIfPresent(robot.app.navigationBars.buttons.firstMatch) else {
            XCTFail("No Settings button on Home")
            return
        }
        robot.pause(2)
        guard robot.tapIfPresent(robot.app.cells.element(boundBy: 2)) else {
            XCTFail("No QuietCast Pro row in Settings")
            return
        }
        robot.pause(2.5)
        robot.record("iap-review")

        // At an accessibility text size the purchase is the end of the page
        // rather than a bar pinned under it: it has to be there, and pressable.
        if QuietCastRobot.isLargeText, QuietCastRobot.isEnglish {
            let unlock = robot.app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Unlock Pro'")).firstMatch
            for _ in 0..<8 where !(unlock.exists && unlock.isHittable) {
                robot.app.swipeUp()
                robot.pause(0.6)
            }
            XCTAssertTrue(unlock.exists && unlock.isHittable, "No Unlock Pro button reachable at large text")
            robot.shot("iap-large-text-end")
        }
    }
}
