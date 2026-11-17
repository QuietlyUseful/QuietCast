import Foundation

/// Where Core keeps a listener's small settings, on either platform: the
/// key-value port (docs/android/shared-code.md §3).
///
/// Was `UserDefaults` itself, which on Android writes nowhere and says nothing
/// (§13, spike part 2). The requirements are the calls Core makes, spelled as
/// `UserDefaults` spells them, so **on iOS `UserDefaults` is the adapter as it
/// stands**: the same object, the same keys, every value already saved on a
/// phone found where it was. `PlatformDefaults.standard` is the store each
/// platform keeps; on Android it is a `FileKeyValueStore`.
///
/// Values are property-list values: strings, numbers, Booleans, data, dates,
/// and arrays and dictionaries of them.
public protocol KeyValueStore: AnyObject, Sendable {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
    func string(forKey key: String) -> String?
    func bool(forKey key: String) -> Bool
    func integer(forKey key: String) -> Int
    func data(forKey key: String) -> Data?
    func array(forKey key: String) -> [Any]?
    func dictionary(forKey key: String) -> [String: Any]?
    func stringArray(forKey key: String) -> [String]?
}
