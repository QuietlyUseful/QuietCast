import Foundation
import Observation
import WatchConnectivity

/// The Watch's mirror of `PhoneWatchConnectivityCoordinator` — receives
/// `WatchNowPlayingPayload` updates and sends `WatchCommand`s back.
///
/// `WatchNowPlayingPayload`/`WatchCommand` need no import here: they are the
/// same two source files compiled directly into this target — see
/// `tools/generate_xcode_project.rb` and those files' own doc comments for
/// why there is no framework link to `QuietCastCore` to import instead.
@MainActor
@Observable
final class WatchSessionCoordinator: NSObject {
    private(set) var payload: WatchNowPlayingPayload?
    private(set) var isReachable = false

    @ObservationIgnored private var session: WCSession?

    func start() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-quietcastShowcase") {
            showShowcase()
            return
        }
        #endif
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        self.session = session
        isReachable = session.isReachable
        payload = Self.decodePayload(from: session.receivedApplicationContext)
    }

    /// Silently dropped when the phone is not reachable, rather than queued:
    /// a play/pause or skip that arrives seconds late because the phone woke
    /// up afterwards is worse than one that visibly did nothing, which is why
    /// the transport row disables itself on `isReachable` in `NowPlayingView`.
    func send(_ command: WatchCommand) {
        guard let session, session.isReachable,
              let data = try? JSONEncoder().encode(command)
        else { return }
        session.sendMessage(["command": data], replyHandler: nil, errorHandler: nil)
    }

    #if DEBUG
    /// The App Store's Apple Watch picture (pre-submission hardening AR9):
    /// a track from the phone's showcase library, with its cover drawn by
    /// the same code, so nothing on the screen belongs to anyone else. The
    /// phone is not involved; this is what the Watch shows while it plays.
    /// Debug only, like the phone's `-quietcastShowcase`.
    private func showShowcase() {
        let cover = ShowcaseArtwork.url(for: "watch-al-1") { context in
            ShowcaseArtwork.albumCover(
                title: "Harbour Lights", artist: "Low Tide Radio", style: .horizon, palette: 0, in: context
            )
        }
        payload = WatchNowPlayingPayload(
            title: "Salt on the Windows",
            subtitle: "Low Tide Radio",
            chapterTitle: nil,
            artworkJPEG: try? Data(contentsOf: cover),
            itemTime: 74,
            duration: 185,
            rate: 1,
            updatedAt: Date(),
            skipBackSeconds: WatchSkip.defaultBack,
            skipForwardSeconds: WatchSkip.defaultForward
        )
        isReachable = true
    }
    #endif

    private nonisolated static func decodePayload(from context: [String: Any]) -> WatchNowPlayingPayload? {
        guard let data = context["payload"] as? Data else { return nil }
        return try? JSONDecoder().decode(WatchNowPlayingPayload.self, from: data)
    }
}

extension WatchSessionCoordinator: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?
    ) {
        let reachable = session.isReachable
        let decoded = Self.decodePayload(from: session.receivedApplicationContext)
        Task { @MainActor [weak self] in
            self?.isReachable = reachable
            if let decoded { self?.payload = decoded }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor [weak self] in
            self?.isReachable = reachable
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        // An empty context is how the phone says "nothing playing" — see
        // `PhoneWatchConnectivityCoordinator.clearWatch()` — and decodes to
        // `nil` here, which is exactly what should replace a stale payload.
        let decoded = Self.decodePayload(from: applicationContext)
        Task { @MainActor [weak self] in
            self?.payload = decoded
        }
    }
}
