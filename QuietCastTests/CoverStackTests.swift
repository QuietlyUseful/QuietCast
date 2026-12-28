import SwiftUI
import Testing
import UIKit
@testable import QuietCast

/// The rule that sizes a player's cover: whatever the controls leave.
///
/// The fault this replaces was found on a screen, not here: with a fixed share
/// of the height for the cover, both players ran 41pt past the bottom of a
/// 6.3 inch phone once the volume slider was added, and the last row of
/// controls sat under the home indicator. The check that the real players fit
/// a real screen is `QuietCastRobot.assertPlayerFits` in the UI tests, which
/// was watched failing against the old layout (865pt on an 874pt screen) and
/// passes against this one. These pin the arithmetic it rests on.
@Suite("The player's cover takes what the controls leave")
@MainActor
struct CoverStackTests {

    @Test("The cover is what is left once the controls and the gap are taken out")
    func coverTakesTheRemainder() {
        let edge = QuietCoverStack.coverEdge(
            width: 354, fitting: 674, controlsHeight: 400, spacing: 22,
            minimum: 120, maximum: 284
        )
        #expect(edge == 252)
    }

    @Test("A tall screen does not grow the cover past its ceiling")
    func coverStopsAtItsCeiling() {
        let edge = QuietCoverStack.coverEdge(
            width: 392, fitting: 900, controlsHeight: 400, spacing: 22,
            minimum: 120, maximum: 284
        )
        #expect(edge == 284)
    }

    @Test("The cover is never wider than the space on offer")
    func coverRespectsTheWidth() {
        let edge = QuietCoverStack.coverEdge(
            width: 200, fitting: 900, controlsHeight: 300, spacing: 22,
            minimum: 120, maximum: 284
        )
        #expect(edge == 200)
    }

    /// The floor is what stops the cover collapsing to nothing, which it once
    /// did on every multi-track album. Below it the stack scrolls instead.
    @Test("Controls too tall for the screen leave the cover at its floor, not at nothing")
    func coverKeepsItsFloor() {
        let edge = QuietCoverStack.coverEdge(
            width: 354, fitting: 500, controlsHeight: 640, spacing: 22,
            minimum: 120, maximum: 284
        )
        #expect(edge == 120)
    }

    // MARK: - Laid out for real

    private func height(fitting: CGFloat, controls: CGFloat, width: CGFloat = 354) -> CGFloat {
        let host = UIHostingController(
            rootView: QuietCoverStack(fitting: fitting, spacing: 22) {
                Color.red.aspectRatio(1, contentMode: .fit)
                Color.blue.frame(height: controls)
            }
            .frame(width: width)
        )
        return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    @Test("When everything can fit, the stack is exactly the height it was given")
    func stackFillsWhatItWasGiven() {
        // 674 - 400 - 22 = 252 for the cover.
        #expect(height(fitting: 674, controls: 400) == 674)
    }

    @Test("With room to spare the stack is shorter than the screen, not stretched to it")
    func stackDoesNotStretch() {
        // The cover stops at its ceiling, whatever that is set to: the
        // ceiling, the gap and the controls. Written as 606 while the
        // ceiling was 284, it failed the day the quiet player raised it.
        #expect(height(fitting: 900, controls: 300) == QuietMetrics.Artwork.player + 22 + 300)
    }

    @Test("When it cannot fit, the stack outgrows the screen by keeping the cover's floor")
    func stackOutgrowsRatherThanCollapsing() {
        // 120 + 22 + 640.
        #expect(height(fitting: 500, controls: 640) == 782)
    }

    // MARK: - The gaps between rows

    /// The audiobook player on an iPhone SE (667pt, the shortest screen iOS 26
    /// runs on) ended its last row of controls at 668pt: off the screen by a
    /// point and a half, with no margin at all, until the listener scrolled
    /// (UI test measurement on an iOS 26.0 simulator, 2026-10-02). The cover
    /// was already at its floor, so the only thing left to give was the gaps.
    @Test("The shortest screen gets tighter rows than a small one")
    func shortestScreenIsTighter() {
        // What the player's scroll view is given on an iPhone SE, on a 13
        // mini, and on a 17 Pro.
        let se = PlayerView.rowSpacing(in: CGSize(width: 375, height: 560), typeSize: .large)
        let mini = PlayerView.rowSpacing(in: CGSize(width: 375, height: 700), typeSize: .large)
        let pro = PlayerView.rowSpacing(in: CGSize(width: 402, height: 760), typeSize: .large)

        #expect(se < mini)
        #expect(mini < pro)
        // Eight gaps in the audiobook player: enough to bring 18pt back.
        #expect((mini - se) * 8 >= 18)
    }

    @Test("Rows never close up so far that controls touch")
    func rowsKeepAGap() {
        for height in stride(from: CGFloat(300), through: 900, by: 50) {
            for typeSize in [DynamicTypeSize.large, .accessibility3] {
                let spacing = PlayerView.rowSpacing(in: CGSize(width: 375, height: height), typeSize: typeSize)
                #expect(spacing >= 10, "\(spacing)pt at \(height)pt")
            }
        }
    }

    // MARK: The bands under the cover

    @Test("What is left for the actions is the budget less the other bands and the gaps")
    func remainderIsWhatTheOthersLeave() {
        #expect(PlayerBandStack.remainder(budget: 600, others: [100, 50, 80, 120], spacing: 16) == 186)
        #expect(PlayerBandStack.remainder(budget: 300, others: [100, 50, 80, 120], spacing: 16) == 0)
        // The player's height, less the gap under the cover and the cover at its smallest.
        #expect(PlayerBandStack.budget(fitting: 800, spacing: 22) == 800 - 22 - QuietMetrics.Artwork.playerMinimum)
    }

    /// The last band as the player's is: roomy if it fits, else compact,
    /// else roomy and scrolling. Under three bands of 100 points.
    private func bandsHeight(budget: CGFloat, stack: Bool = false) -> CGFloat {
        let last = ViewThatFits(in: .vertical) {
            Color.red.frame(height: 200)
            Color.blue.frame(height: 90)
            Color.red.frame(height: 200)
        }
        let fits = CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude)
        if stack {
            return UIHostingController(rootView: VStack(spacing: 10) {
                Color.gray.frame(height: 100); Color.gray.frame(height: 100); Color.gray.frame(height: 100)
                last
            }.frame(width: 320)).sizeThatFits(in: fits).height
        }
        return UIHostingController(rootView: PlayerBandStack(spacing: 10, budget: budget) {
            Color.gray.frame(height: 100); Color.gray.frame(height: 100); Color.gray.frame(height: 100)
            last
        }.frame(width: 320)).sizeThatFits(in: fits).height
    }

    @Test("The actions take their roomier form while the player still fits with it")
    func roomyWhileItFits() {
        // 330 for the others and the gaps, 200 left of 530.
        #expect(bandsHeight(budget: 530) == 530)
    }

    @Test("The actions take their compact form where the roomier one would push the player off the screen")
    func compactWhereRoomyWouldNotFit() {
        // 199 left: the roomy form is a point too tall, the compact one is not.
        #expect(bandsHeight(budget: 529) == 420)
        // A plain stack cannot do this: it offers no height, so the first form is always taken.
        #expect(bandsHeight(budget: 529, stack: true) == 530)
    }

    @Test("Where neither form fits the roomier one is kept, and the player scrolls")
    func roomyWhenNothingFits() {
        #expect(bandsHeight(budget: 400) == 530)
        #expect(bandsHeight(budget: 0) == 530)
    }
}
