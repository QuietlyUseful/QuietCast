#if DEBUG
import Foundation

/// The real app over a made-up library: `-quietcastShowcase`.
///
/// For photographing. Everything the listener would see is the shipping
/// code: the stores, the screens, the player and its queue. What is swapped
/// is the two servers, for `ShowcaseServer`, and everything the app would
/// write, for a scratch directory and a preferences file of its own, so a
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

    /// `-quietcastShowcaseAtHome`: each server has a main address and one at
    /// home, and is reached by the one at home. For the picture of a server's
    /// page (the App Store's, and any tour that wants "Reached by"). Nothing
    /// is asked over the network: both questions are answered here.
    static var isAtHome: Bool {
        ProcessInfo.processInfo.arguments.contains("-quietcastShowcaseAtHome")
    }

    private static let suite = "quietcast.showcase"

    private static func address(_ host: String) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        return components.url ?? URL(fileURLWithPath: "/")
    }

    /// The two servers, answered by `ShowcaseServer`, over a preferences
    /// file of its own that is deleted each launch.
    ///
    /// Split from `makeServices` (in AppServices.swift) so the Android app,
    /// which has no `AppServices` yet, can run its stores over the same library.
    @MainActor
    public static func makeServers() -> (servers: ServerStore, defaults: any KeyValueStore) {
        // A file of its own, deleted first: the same on both platforms, where
        // a `UserDefaults` suite is iOS's alone (the key-value port).
        let preferences = FileManager.default.temporaryDirectory.appending(path: "\(suite).plist")
        try? FileManager.default.removeItem(at: preferences)
        let defaults = FileKeyValueStore(at: preferences)

        let descriptors = [
            ServerDescriptor(
                id: musicServerID, kind: .navidrome, displayName: "Music",
                baseURL: address(isAtHome ? "music.example.com" : "music.home.arpa"), username: "listener",
                homeURL: isAtHome ? URL(string: "http://192.168.1.20:4533") : nil
            ),
            ServerDescriptor(
                id: booksServerID, kind: .audiobookshelf, displayName: "Books",
                baseURL: address(isAtHome ? "books.example.com" : "books.home.arpa"), username: "listener",
                homeURL: isAtHome ? URL(string: "http://192.168.1.20:13378") : nil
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
        if isAtHome {
            servers.askHome = { _, _, _ in .server }
            servers.askMain = { _, _, _ in .server }
        }

        // Pages cached by an earlier showcase launch may describe an earlier
        // version of the library.
        Task {
            let cache = LibraryCache()
            await cache.removeAll(forServer: musicServerID)
            await cache.removeAll(forServer: booksServerID)
        }
        return (servers, defaults)
    }
}
#endif
