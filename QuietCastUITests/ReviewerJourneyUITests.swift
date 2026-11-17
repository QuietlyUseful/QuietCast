import XCTest

/// The path the App Review notes describe, taken for real.
///
/// `docs/quietcast-review-notes.md` tells a reviewer to tap Continue through
/// the introduction, tap Connect a server, choose a server, type a public demo
/// server's address, username and password, and tap Connect. If any step of
/// that does not work on the day, the app is rejected untested (guideline 2.1),
/// and nothing else in this repository would notice: the demo servers belong
/// to other people and have already moved once.
///
/// So this test does exactly what the notes say, against those servers, on a
/// fresh install. Run it on the morning of a submission, on iOS 27 and on the
/// oldest iOS the app supports.
///
/// It needs the network and a signed simulator build (the sign-in is stored in
/// the keychain), and it must start from a fresh install: see `qc uitest` in
/// the runbook, which uninstalls first and only ever uses a scratch simulator.
final class ReviewerJourneyUITests: XCTestCase {

    @MainActor
    func testAReviewerCanConnectBothDemoServersAndReachContent() throws {
        continueAfterFailure = false
        let robot = QuietCastRobot(test: self)
        robot.app.launch()

        try XCTSkipUnless(
            robot.isShowingOnboarding,
            "The app is already set up on this simulator. This test is the first-launch path: uninstall the app first (qc uitest does)."
        )

        // 1 and 2. Continue through the introduction, then Connect a server.
        robot.walkThroughOnboarding(photograph: true)
        robot.wait(for: robot.button(startingWith: "Navidrome"), "the server list")
        robot.shot("servers-empty")

        // 3 to 6, for music.
        robot.connect(
            server: "Navidrome",
            address: "demo.navidrome.org",
            username: "demo",
            password: "demo",
            photograph: true
        )

        // And again for audiobooks and podcasts.
        robot.connect(
            server: "Audiobookshelf",
            address: "audiobooks.dev",
            username: "demo",
            password: "demo",
            photograph: true
        )

        // iOS's own "Save Password?" can rise over the sheet seconds after the
        // second sign-in, and a Done tapped under it goes nowhere: the sheet
        // stayed up and Pro was never offered (2026-10-17, twice).
        robot.dismissSavePasswordPromptIfShown(timeout: 6)
        robot.button("Done").tap()

        // 1.1: a new listener is shown QuietCast Pro once, with "Not now".
        // The review notes say so; a reviewer must be able to decline it.
        let notNow = robot.button("Not now")
        robot.wait(for: notNow, "QuietCast Pro, offered once after connecting", timeout: 20)
        robot.pause(1.5)  // the sheet finishes rising before it is photographed
        robot.shot("pro-introduction")
        notNow.tap()

        // "Home, Library and Search then fill with that server's content."
        let newMusic = robot.text("New music")
        robot.wait(for: newMusic, "Home's New music shelf", timeout: 45)
        robot.wait(for: robot.text("New audiobooks"), "Home's New audiobooks shelf", timeout: 45)
        robot.pause(3)
        robot.shot("home-after-connecting")

        robot.tab("Library").tap()
        robot.pause(4)
        robot.shot("library-after-connecting")
    }
}
