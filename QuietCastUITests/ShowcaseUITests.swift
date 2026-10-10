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
            if robot.tapIfPresent(robot.app.buttons.matching(identifier: "quote.bubble").firstMatch) {
                robot.pause(2.5)
                robot.record("listing-4b-lyrics")
                // A swipe, not a tap above the sheet: on a 6.9 inch screen
                // the point the robot taps lands on the sheet's own title,
                // and every picture after this one was of the lyrics.
                robot.app.swipeDown(velocity: .fast)
                robot.pause(1.5)
            }
            robot.closePlayer()
        }
        robot.pausePlayback()
        robot.goBack()
        XCTAssertFalse(
            robot.app.buttons.matching(identifier: "chevron.down").firstMatch.exists,
            "The player is still open; every picture from here on would be of it"
        )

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

        // Podcasts.
        robot.selectLibrary(tab: 2)
        robot.selectLibrary(filter: 0)
        robot.pause(4)
        robot.tapFirstCover()
        robot.pause(4)
        robot.record("listing-7-podcast")
        robot.goBack()
        robot.selectLibrary(tab: 0)

        // Home last, now that there is an album, a book and an episode to
        // carry on with.
        robot.openTab("Home")
        robot.pause(5)
        robot.record("listing-1-home")

        // And what is sold, as its own page.
        let settings = robot.app.navigationBars.buttons.firstMatch
        if robot.tapIfPresent(settings) {
            robot.pause(2)
            let proRow = robot.app.cells.element(boundBy: 2)
            if robot.tapIfPresent(proRow) {
                robot.pause(2.5)
                robot.record("listing-8-pro")
            }
        }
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
