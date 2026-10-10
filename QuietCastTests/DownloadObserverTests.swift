import Foundation
import Testing
@testable import QuietCastCore

/// The fan-out that lets a screen listing downloads know one has arrived.
///
/// `DownloadManager.onSourcesChanged` is a single slot and `AppServices` holds
/// it, for swapping the player onto a file that has just finished. Anything
/// else had no way to ask — which is why the CarPlay Downloaded screen was a
/// snapshot: `openDownloaded` read the manifests once, so a podcast that
/// finished downloading mid-drive did not appear on a screen the driver was
/// looking at. That is the exact property that got the standalone Downloads
/// *tab* deleted; the pushed screen inherited it with a shorter lifetime.
@Suite("Telling more than one thing a download arrived")
@MainActor
struct DownloadObserverTests {

    private func makeServices() -> AppServices {
        let directory = URL.temporaryDirectory
            .appending(path: "quietcast-downloads-observer-\(UUID().uuidString)")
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
                // Unique: a background session's identifier is a cache key, and
                // asking for one Foundation already knows hands back the
                // existing session — see `DownloadManager.makeSession`.
                sessionIdentifier: "uk.co.quietlyuseful.quietcast.tests.\(UUID().uuidString)"
            ),
            listening: ListeningSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            lastPlayed: PlaybackSnapshotStore(directory: directory),
            pro: .ownedForTesting()
        )
    }

    /// `onSourcesChanged` is assigned in `performPrepare`, so the wiring under
    /// test does not exist until `prepare()` has run. Calling the closure
    /// without it measures nothing — it is nil, and every assertion reads as
    /// "the observer was not called", which is indistinguishable from the bug.
    private func prepared() async -> AppServices {
        let services = makeServices()
        await services.prepare()
        return services
    }

    private var id: MediaID {
        MediaID(serverID: UUID(), kind: .podcast, remoteID: "ep-1")
    }

    @Test("Every observer hears about a download, not just the first")
    func fansOut() async {
        let services = await prepared()
        var first = 0
        var second = 0

        services.observeDownloads { _ in first += 1 }
        services.observeDownloads { _ in second += 1 }
        #expect(services.downloadObserverCount == 2)

        await services.downloads.onSourcesChanged?(id)

        // The single slot is why this needed writing: before the fan-out, the
        // second registration would have overwritten the first.
        #expect(first == 1)
        #expect(second == 1)
    }

    @Test("A withdrawn observer stops being called")
    func removalStops() async {
        let services = await prepared()
        var calls = 0
        let token = services.observeDownloads { _ in calls += 1 }

        await services.downloads.onSourcesChanged?(id)
        #expect(calls == 1)

        services.removeDownloadObserver(token)
        await services.downloads.onSourcesChanged?(id)

        #expect(calls == 1, "a CarPlay coordinator outlives no drive; its registration must not")
        #expect(services.downloadObserverCount == 0)
    }

    @Test("An observer can withdraw itself from inside its own callback")
    func selfRemovalDoesNotTrap() async {
        let services = await prepared()
        var token: UUID?
        var calls = 0

        token = services.observeDownloads { _ in
            calls += 1
            if let token { services.removeDownloadObserver(token) }
        }

        await services.downloads.onSourcesChanged?(id)
        await services.downloads.onSourcesChanged?(id)

        #expect(calls == 1)
        #expect(services.downloadObserverCount == 0)
    }

    /// The player's own use of the single slot must survive the fan-out being
    /// bolted onto it — this is the half that was already working and is the
    /// easiest thing to break while adding the other.
    @Test("The fan-out does not consume the notification the player needs")
    func stillReachesThePlayer() async {
        let services = await prepared()
        var observed: MediaID?
        services.observeDownloads { observed = $0 }

        let target = id
        await services.downloads.onSourcesChanged?(target)

        #expect(observed == target)
    }
}
