#if os(Android)
import Foundation

/// The key-value port on Android: one property list in the app's own files,
/// deleted with the app. Foundation's
/// `UserDefaults` is not used: on Android it keeps nothing past the process.
public enum PlatformDefaults {
    public static let standard: any KeyValueStore = FileKeyValueStore(
        at: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "preferences.plist")
    )
}
#endif
