#if canImport(Darwin)
import Foundation

/// The key-value port on Apple platforms: `UserDefaults.standard`, unchanged.
public enum PlatformDefaults {
    public static var standard: any KeyValueStore { UserDefaults.standard }
}

extension UserDefaults: KeyValueStore {}
#endif
