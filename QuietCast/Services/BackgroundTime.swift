import UIKit

/// Runs a short piece of work with a background-task assertion, so a
/// suspension does not cut it off half way.
///
/// **Leaving the app used to start the progress flush and hope.** With nothing
/// playing, iOS suspends the process a moment after the scene goes to the
/// background, and the flush is a network round trip: a position recorded
/// seconds before was left in the outbox until the next launch, disagreeing
/// with the server, and another device resuming the same book started from the
/// older place. An assertion buys the round trip its time.
///
/// Ends on every path: when the work finishes, and when iOS says the time is up,
/// which also cancels the work so it stops at its next suspension point rather
/// than running on after the process has been told to stop.
@MainActor
final class BackgroundTime {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private var work: Task<Void, Never>?

    private init() {}

    static func run(named name: String, _ body: @escaping @MainActor () async -> Void) {
        let assertion = BackgroundTime()
        // The expiration handler is `NS_SWIFT_UI_ACTOR` in the SDK, so it is
        // main-actor by declaration, not by assumption.
        assertion.identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
            assertion.work?.cancel()
            assertion.end()
        }
        assertion.work = Task {
            await body()
            assertion.end()
        }
    }

    private func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
