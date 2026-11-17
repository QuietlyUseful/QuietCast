import Foundation
import Synchronization

/// A `KeyValueStore` kept in one property-list file: Android's adapter, and
/// written for any platform so the same tests run it on both.
///
/// Every change is written through, whole and atomically, before `set`
/// returns: these are a handful of small settings, and a process Android
/// kills a moment later must not lose the one just changed. A file that is
/// there and cannot be read is moved aside, never written over (`StoreFile`),
/// so a newer build's file or a bad sector costs the settings, not the
/// evidence.
///
/// Reads answer as `UserDefaults` does for the values Core stores: a missing
/// Boolean is `false`, a missing number `0`, and a number stands in for a
/// Boolean and the other way round.
public final class FileKeyValueStore: KeyValueStore {
    private let url: URL
    private let values: Mutex<[String: Any]>
    private static let log = QuietLog(category: "storage")

    public init(at url: URL) {
        self.url = url
        values = Mutex(Self.load(url))
    }

    private static func load(_ url: URL) -> [String: Any] {
        guard case .data(let data) = StoreFile.read(url) else { return [:] }
        do {
            guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                StoreFile.setAside(url, because: "is not a dictionary")
                return [:]
            }
            return values
        } catch {
            StoreFile.setAside(url, because: "could not be decoded")
            return [:]
        }
    }

    public func object(forKey key: String) -> Any? {
        values.withLock { $0[key] }
    }

    public func set(_ value: Any?, forKey key: String) {
        guard let value else { return removeObject(forKey: key) }
        guard PropertyListSerialization.propertyList(value, isValidFor: .binary) else {
            Self.log.fault("Refused a value that is not a property list for \(key, privacy: .public)")
            return
        }
        change { $0[key] = value }
    }

    public func removeObject(forKey key: String) {
        change { $0[key] = nil }
    }

    private func change(_ body: (inout [String: Any]) -> Void) {
        values.withLock { values in
            body(&values)
            do {
                let data = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch {
                Self.log.error("Settings not saved: \(LogSafe.describe(error), privacy: .public)")
            }
        }
    }

    public func string(forKey key: String) -> String? {
        object(forKey: key) as? String
    }

    public func bool(forKey key: String) -> Bool {
        switch object(forKey: key) {
        case let value as Bool: value
        case let value as Int: value != 0
        case let value as Double: value != 0
        case let value as String: ["yes", "true", "1"].contains(value.lowercased())
        default: false
        }
    }

    public func integer(forKey key: String) -> Int {
        switch object(forKey: key) {
        case let value as Int: value
        case let value as Bool: value ? 1 : 0
        case let value as Double: Int(value)
        case let value as String: Int(value) ?? 0
        default: 0
        }
    }

    public func data(forKey key: String) -> Data? {
        object(forKey: key) as? Data
    }

    public func array(forKey key: String) -> [Any]? {
        object(forKey: key) as? [Any]
    }

    public func dictionary(forKey key: String) -> [String: Any]? {
        object(forKey: key) as? [String: Any]
    }

    public func stringArray(forKey key: String) -> [String]? {
        object(forKey: key) as? [String]
    }
}
