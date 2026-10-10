import AppIntents
import QuietCastCore

/// Siri/Shortcuts entry points for transport control.
///
/// Anything that starts playback starts with
/// `AppServices.prepareForBackgroundWork()`, which is safe to call
/// repeatedly, because Siri can invoke one of these before the app has
/// launched this session. Pause and the skips do not wait for servers at
/// all, and Next and Previous only in a process that has never attached them
/// (`AppServices.readyForTransport()`, CC4). `bootstrap()` alone connected the
/// servers without attaching them, so a position recorded from a cold Siri
/// start was never pushed.
@MainActor
private func readyServices() async -> AppServices {
    let services = AppServices.shared
    await services.prepareForBackgroundWork()
    return services
}

/// **`AudioPlaybackIntent`, not a plain `AppIntent`, for everything that starts
/// sound.** It is the system intent that tells iOS this one will start audio,
/// so it can do so from a cold start in the background, from the lock screen or
/// in the car without bringing the app forward. As plain intents these three
/// could run, and then find the audio session refused to a process iOS had not
/// been told was about to play. Pause and the skips never start anything and
/// stay as they were.
struct PlayIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play"
    static let description = IntentDescription("Resumes playback, or picks up the last thing you were listening to.")

    @MainActor
    func perform() async throws -> some IntentResult {
        let services = await readyServices()
        // `.listenerAsked` is the one trigger that overrules everything:
        // staleness, whether the item is finished, and what another app is
        // doing. Somebody said "play".
        //
        // Routed through `resume(for:)` rather than reaching for the snapshot
        // store directly, which is what this used to do — a third opinion about
        // what "carry on" means, which is exactly the disagreement that put an
        // album on in a car over a paused audiobook. It also picks up the two
        // things the hand-rolled version had to remember and did not always:
        // resuming what is already loaded rather than reloading it, and not
        // racing a CarPlay connection arriving in the same second.
        await services.resume(for: .listenerAsked)
        return .result()
    }
}

struct PauseIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause"
    static let description = IntentDescription("Pauses whatever QuietCast is playing.")

    @MainActor
    func perform() async throws -> some IntentResult {
        // Nothing to wait for (CC4): see `AppServices.readyForTransport()`.
        AppServices.shared.player.pause()
        return .result()
    }
}

struct SkipForwardIntent: AppIntent {
    static let title: LocalizedStringResource = "Skip Forward"
    static let description = IntentDescription("Skips forward by your configured skip interval.")

    @MainActor
    func perform() async throws -> some IntentResult {
        let services = AppServices.shared
        services.player.skip(by: services.listening.skipForwardSeconds)
        return .result()
    }
}

struct SkipBackIntent: AppIntent {
    static let title: LocalizedStringResource = "Skip Back"
    static let description = IntentDescription("Skips back by your configured skip interval.")

    @MainActor
    func perform() async throws -> some IntentResult {
        let services = AppServices.shared
        services.player.skip(by: -services.listening.skipBackSeconds)
        return .result()
    }
}

struct NextTrackIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Next"
    static let description = IntentDescription("Moves to the next item in the queue.")

    @MainActor
    func perform() async throws -> some IntentResult {
        let services = AppServices.shared
        await services.readyForTransport()
        await services.player.next()
        return .result()
    }
}

struct PreviousTrackIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Previous"
    static let description = IntentDescription("Moves to the previous item in the queue, or restarts the current one.")

    @MainActor
    func perform() async throws -> some IntentResult {
        let services = AppServices.shared
        await services.readyForTransport()
        await services.player.previous()
        return .result()
    }
}

/// "Play <album, book, show…> in QuietCast" (Phase 4).
///
/// An `AudioPlaybackIntent` for the reason `PlayIntent` is one: iOS may start
/// audio for it from a cold start, the lock screen or the car. What the named
/// thing expands to (an album's tracks, a show's newest episode) is decided in
/// Core, `MediaLookup.queue(for:server:)`; with no server it plays what is
/// downloaded of it, `MediaLookup.offlineQueue`.
struct PlayMediaIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play in QuietCast"
    static let description = IntentDescription("Plays an album, playlist, artist, song, book or podcast from your library.")

    @Parameter(title: "Item")
    var item: MediaItemEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$item)")
    }

    init() {}

    init(item: MediaItemEntity) {
        self.item = item
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let services = await readyServices()
        guard let entry = MediaLookup.entry(fromIdentifier: item.id) else {
            throw MediaIntentError.notFound
        }
        // Disk first, then the server, the rule every screen follows.
        services.prepareForOfflinePlayback()

        var queue: [MediaEntry] = []
        if let server = services.servers.server(providing: entry.id.kind) {
            queue = (try? await MediaLookup.queue(for: entry, server: server)) ?? []
        }
        if queue.isEmpty {
            queue = MediaLookup.offlineQueue(for: entry, downloads: services.downloads.manifests)
        }
        guard !queue.isEmpty else { throw MediaIntentError.nothingToPlay }

        switch entry.role {
        case .album, .playlist, .artist:
            await services.player.play(entries: queue, startingAt: 0, from: entry)
        default:
            await services.player.play(entries: queue, startingAt: 0)
        }
        return .result()
    }
}

enum MediaIntentError: Error, CustomLocalizedStringResourceConvertible {
    case notFound
    case nothingToPlay

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notFound: "That couldn't be found in your library."
        case .nothingToPlay: "There's nothing to play there right now."
        }
    }
}
