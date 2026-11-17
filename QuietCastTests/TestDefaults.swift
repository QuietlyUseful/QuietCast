import Foundation
@testable import QuietCastCore

/// Settings storage for one test, by name: opening a name again is the next
/// launch. On iOS a `UserDefaults` suite, as the app uses; on Android a
/// `FileKeyValueStore`, as that app uses (the key-value port). Name it fresh
/// (a UUID) for a store that starts empty.
enum TestDefaults {
    static func named(_ name: String) -> any KeyValueStore {
        #if canImport(Darwin)
        UserDefaults(suiteName: name)!
        #else
        FileKeyValueStore(at: URL.temporaryDirectory.appending(path: "quietcast-tests").appending(path: "\(name).plist"))
        #endif
    }
}
