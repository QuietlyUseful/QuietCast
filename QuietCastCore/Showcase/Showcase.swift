#if DEBUG
import Foundation

/// The real app over a made-up library: `-quietcastShowcase`.
///
/// For photographing. Everything the listener would see is the shipping
/// code: the stores, the screens, the player and its queue. What is swapped
/// is the two servers, for `ShowcaseServer`, and everything the app would
/// write, for a scratch directory and a preferences suite of its own, so a
/// showcase launch reads and leaves nothing of a real installation's.
///
/// Debug builds only. `qc release` checks the Release binary for the launch
/// argument and for this type's name.
public enum Showcase {

    public static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains("-quietcastShowcase")
    }

    /// Fixed, so a cached page from one showcase launch is the same page in
    /// the next and nothing piles up under a new identity each time.
    static let musicServerID = UUID(uuid: (0x5C, 0x0F, 0xFE, 0xE0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 0x01))
    static let booksServerID = UUID(uuid: (0x5C, 0x0F, 0xFE, 0xE0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 0x02))

    private static let suite = "quietcast.showcase"

    private static func address(_ host: String) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        return components.url ?? URL(fileURLWithPath: "/")
    }

    /// Everything `AppServices` owns, pointed at the showcase.
    @MainActor
    static func makeServices(purchases: any PurchaseProviding) -> AppServices {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "quietcast-showcase", directoryHint: .isDirectory)
        // A fresh start each launch: a photograph should not depend on what
        // the last tour happened to leave playing.
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)

        let descriptors = [
            ServerDescriptor(
                id: musicServerID, kind: .navidrome, displayName: "Music",
                baseURL: address("music.home.arpa"), username: "listener"
            ),
            ServerDescriptor(
                id: booksServerID, kind: .audiobookshelf, displayName: "Books",
                baseURL: address("books.home.arpa"), username: "listener"
            )
        ]
        if let data = try? JSONEncoder().encode(descriptors) {
            defaults.set(data, forKey: ServerStore.descriptorsKey)
        }

        let servers = ServerStore(
            credentials: InMemoryCredentialStore(seed: [
                musicServerID: .password("showcase"),
                booksServerID: .password("showcase")
            ]),
            defaults: defaults
        )
        servers.serverFactory = { descriptor, _, _ in ShowcaseServer(descriptor: descriptor) }

        // Pages cached by an earlier showcase launch may describe an earlier
        // version of the library.
        Task {
            let cache = LibraryCache()
            await cache.removeAll(forServer: musicServerID)
            await cache.removeAll(forServer: booksServerID)
        }

        return AppServices(
            servers: servers,
            progress: ProgressCoordinator(store: ProgressStore(directory: root.appending(path: "progress"))),
            downloads: DownloadManager(
                store: DownloadStore(rootDirectory: root.appending(path: "downloads")),
                sessionIdentifier: "quietcast.showcase.downloads"
            ),
            listening: ListeningSettings(defaults: defaults),
            lastPlayed: PlaybackSnapshotStore(directory: root.appending(path: "last-played")),
            pro: ProStore(purchases: purchases, defaults: defaults)
        )
    }
}
#endif
