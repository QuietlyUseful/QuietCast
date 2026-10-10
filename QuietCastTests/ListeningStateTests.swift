import Foundation
import Testing
@testable import QuietCastCore

/// One answer to "how far through is this", for every row that says it.
///
/// The book page's meta line, its Resume button and the episode row each
/// decided "started" as `position > 30` by hand, while
/// `HomeStore.startedThreshold` (5) is what Home, CarPlay's Resume tab and the
/// podcast sweep use. §3.60 found two such copies (CP7) and fixed one; these
/// three survived, and a Downloads row was about to need a fourth (forensic
/// audit V7). So an episode 20 seconds in sat on Continue listening while its
/// own row showed the full duration and its page offered "Play", not "Resume".
struct ListeningStateTests {

    private let id = MediaID(serverID: UUID(), kind: .podcast, remoteID: "show", subID: "ep")

    private func progress(_ position: TimeInterval, of duration: TimeInterval?, finished: Bool = false) -> LocalProgress {
        LocalProgress(id: id, position: position, duration: duration, isFinished: finished, updatedAt: Date())
    }

    @Test("Nothing recorded is not started, with the item's own length")
    func nothingRecorded() {
        #expect(ListeningState(progress: nil, duration: 3_600) == .notStarted(duration: 3_600))
    }

    @Test("Past the shared threshold is started, and says what is left")
    func startedAtTheSharedThreshold() {
        // 20 seconds in: past `HomeStore.startedThreshold`, short of the old 30.
        let state = ListeningState(progress: progress(20, of: 3_600), duration: 3_600)
        #expect(state == .inProgress(fraction: 20.0 / 3_600, remaining: 3_580))
        #expect(state.hasStarted)
    }

    @Test("Under the threshold is not started")
    func underTheThreshold() {
        let state = ListeningState(progress: progress(HomeStore.startedThreshold, of: 3_600), duration: 3_600)
        #expect(state == .notStarted(duration: 3_600))
        #expect(!state.hasStarted)
    }

    @Test("Finished wins over any position")
    func finishedWins() {
        #expect(ListeningState(progress: progress(12, of: 3_600, finished: true), duration: 3_600) == .finished)
    }

    @Test("The recorded duration is preferred, and the item's used when there is none")
    func durationSources() {
        #expect(ListeningState(progress: progress(600, of: 1_200), duration: 9_999)
            == .inProgress(fraction: 0.5, remaining: 600))
        #expect(ListeningState(progress: progress(600, of: nil), duration: 1_200)
            == .inProgress(fraction: 0.5, remaining: 600))
    }

    @Test("Started with no length anywhere is still started, with nothing to quote")
    func startedWithoutALength() {
        let state = ListeningState(progress: progress(600, of: nil), duration: nil)
        #expect(state == .inProgress(fraction: nil, remaining: nil))
        #expect(state.hasStarted)
    }
}
