import Foundation
import Testing
@testable import QuietCastCore

/// Who gets told when what is playing changes.
///
/// `PlaybackController.onActiveItemChanged` is a **single slot**, and
/// `AppServices.performPrepare` claims it — so anything else needing the same
/// signal had no way to get it. That has cost twice already:
/// `PhoneWatchConnectivityCoordinator` polls once a second rather than
/// observing, and CarPlay's Now Playing template was only ever reconfigured by
/// CarPlay itself. Starting an audiobook *from the phone* therefore left the car
/// offering shuffle and repeat for it with no speed control, and left the Up
/// Next button lit over a queue that had emptied.
///
/// These tests pin the fan-out and, more importantly, the **wiring**: that
/// `performPrepare` actually connects it. The mechanism on its own is three
/// lines and cannot really break; the connection is the half that has gone
/// missing before.
@Suite("Playback observers")
@MainActor
struct PlaybackObserverTests {

    @MainActor
    private final class Recorder {
        var seen: [MediaID?] = []
    }

    private func makeServices() -> AppServices {
        let directory = URL.temporaryDirectory
            .appending(path: "quietcast-observer-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        return AppServices(
            servers: ServerStore(
                credentials: InMemoryCredentialStore(),
                defaults: UserDefaults(suiteName: UUID().uuidString)!
            ),
            player: PlaybackController(),
            progress: ProgressCoordinator(store: ProgressStore(directory: directory)),
            downloads: DownloadManager(
                store: DownloadStore(rootDirectory: directory),
                // Unique, because a background session's identifier is a cache
                // key and asking for one Foundation already knows hands back
                // the existing session — see `DownloadManager.makeSession`.
                sessionIdentifier: "uk.co.quietlyuseful.quietcast.tests.\(UUID().uuidString)"
            ),
            listening: ListeningSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            lastPlayed: PlaybackSnapshotStore(directory: directory),
            pro: .ownedForTesting()
        )
    }

    private var anID: MediaID {
        MediaID(serverID: UUID(), kind: .audiobook, remoteID: "book-1")
    }

    /// The one that matters. Against the code before this change,
    /// `onActiveItemChanged` reported to the progress coordinator and the
    /// snapshot store and to nothing else, so this observer is never called and
    /// `seen` stays empty.
    @Test("Preparing the services connects the observers to the controller")
    func prepareWiresObservers() async {
        let services = makeServices()
        await services.prepare()

        let recorder = Recorder()
        services.observePlayback { recorder.seen.append($0) }

        let id = anID
        services.player.onActiveItemChanged?(id)
        #expect(recorder.seen.count == 1)
        #expect(recorder.seen.first ?? nil == id)

        // `nil` is the other half of the contract: the controller reports it
        // when playback stops, and a car showing transport for something that
        // is no longer loaded is the same fault in the other direction.
        services.player.onActiveItemChanged?(nil)
        #expect(recorder.seen.count == 2)
        #expect(recorder.seen.last ?? MediaID(serverID: UUID(), kind: .music, remoteID: "x") == nil)
    }

    @Test("Several observers all hear it")
    func fansOutToEveryObserver() async {
        let services = makeServices()
        await services.prepare()

        let first = Recorder()
        let second = Recorder()
        services.observePlayback { first.seen.append($0) }
        services.observePlayback { second.seen.append($0) }

        services.player.onActiveItemChanged?(anID)

        #expect(first.seen.count == 1)
        #expect(second.seen.count == 1)
    }

    /// A CarPlay coordinator is created and destroyed several times a day
    /// against an `AppServices` that outlives all of them, so a registration
    /// left behind is a dead closure called for the rest of the process.
    @Test("Removing an observer stops it being called")
    func removingAnObserverStopsIt() async {
        let services = makeServices()
        await services.prepare()

        let recorder = Recorder()
        let token = services.observePlayback { recorder.seen.append($0) }
        #expect(services.playbackObserverCount == 1)

        services.removePlaybackObserver(token)
        #expect(services.playbackObserverCount == 0)

        services.player.onActiveItemChanged?(anID)
        #expect(recorder.seen.isEmpty)
    }

    /// An observer is entitled to deregister itself from inside its own
    /// callback — which is exactly what a coordinator tearing down mid-drive
    /// would do — and mutating the dictionary being iterated is how that turns
    /// into a crash rather than a no-op.
    @Test("An observer may remove itself while being called")
    func observerMayRemoveItselfWhileFiring() async {
        let services = makeServices()
        await services.prepare()

        let recorder = Recorder()
        let box = TokenBox()
        box.token = services.observePlayback { [weak services] id in
            recorder.seen.append(id)
            if let token = box.token { services?.removePlaybackObserver(token) }
        }

        services.player.onActiveItemChanged?(anID)
        services.player.onActiveItemChanged?(anID)

        #expect(recorder.seen.count == 1, "it removed itself after the first call")
        #expect(services.playbackObserverCount == 0)
    }

    @MainActor
    private final class TokenBox {
        var token: UUID?
    }
}
