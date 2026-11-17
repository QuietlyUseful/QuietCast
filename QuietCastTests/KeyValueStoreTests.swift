import Foundation
import Testing
@testable import QuietCastCore

/// The key-value port (docs/android/shared-code.md §3): what Core's settings
/// rely on, asked of every adapter. `UserDefaults` is iOS's adapter as it
/// stands, so its answers are the contract the file store must give on
/// Android.
@Suite("The key-value port")
struct KeyValueStoreTests {

    enum Adapter: String, CaseIterable, CustomTestStringConvertible {
        #if canImport(Darwin)
        case userDefaults
        #endif
        case file

        var testDescription: String { rawValue }
    }

    /// A store, and a way to open the same storage again as a later launch would.
    private func make(_ adapter: Adapter) -> (store: any KeyValueStore, reopen: () -> any KeyValueStore) {
        let name = "quietcast.tests.kv.\(UUID().uuidString)"
        switch adapter {
        #if canImport(Darwin)
        case .userDefaults:
            return (UserDefaults(suiteName: name)!, { UserDefaults(suiteName: name)! })
        #endif
        case .file:
            let url = URL.temporaryDirectory.appending(path: name).appending(path: "preferences.plist")
            return (FileKeyValueStore(at: url), { FileKeyValueStore(at: url) })
        }
    }

    @Test("Every kind of value Core keeps comes back as itself", arguments: Adapter.allCases)
    func roundTrip(_ adapter: Adapter) {
        let store = make(adapter).store
        store.set("rows", forKey: "s")
        store.set(true, forKey: "b")
        store.set(3, forKey: "i")
        store.set(Data([1, 2, 3]), forKey: "d")
        store.set(["one", "two"], forKey: "a")
        store.set(["music": "albums"], forKey: "m")

        #expect(store.string(forKey: "s") == "rows")
        #expect(store.bool(forKey: "b"))
        #expect(store.integer(forKey: "i") == 3)
        #expect(store.data(forKey: "d") == Data([1, 2, 3]))
        #expect(store.stringArray(forKey: "a") == ["one", "two"])
        #expect(store.array(forKey: "a") as? [String] == ["one", "two"])
        #expect(store.dictionary(forKey: "m") as? [String: String] == ["music": "albums"])
        #expect(store.object(forKey: "i") as? Int == 3)
    }

    @Test("Nothing saved reads as nothing: no string, false, zero", arguments: Adapter.allCases)
    func missing(_ adapter: Adapter) {
        let store = make(adapter).store
        #expect(store.object(forKey: "x") == nil)
        #expect(store.string(forKey: "x") == nil)
        #expect(!store.bool(forKey: "x"))
        #expect(store.integer(forKey: "x") == 0)
        #expect(store.data(forKey: "x") == nil)
        #expect(store.array(forKey: "x") == nil)
        #expect(store.dictionary(forKey: "x") == nil)
        #expect(store.stringArray(forKey: "x") == nil)
    }

    @Test("Removing, or setting nothing, forgets", arguments: Adapter.allCases)
    func removal(_ adapter: Adapter) {
        let store = make(adapter).store
        store.set("a", forKey: "one")
        store.set("b", forKey: "two")
        store.removeObject(forKey: "one")
        store.set(nil, forKey: "two")
        #expect(store.object(forKey: "one") == nil)
        #expect(store.object(forKey: "two") == nil)
    }

    @Test("A number answers for a Boolean and a Boolean for a number", arguments: Adapter.allCases)
    func coercion(_ adapter: Adapter) {
        let store = make(adapter).store
        store.set(1, forKey: "n")
        store.set(true, forKey: "b")
        store.set(0, forKey: "z")
        #expect(store.bool(forKey: "n"))
        #expect(store.integer(forKey: "b") == 1)
        #expect(!store.bool(forKey: "z"))
    }

    @Test("What was saved is there at the next launch", arguments: Adapter.allCases)
    func persists(_ adapter: Adapter) {
        let (store, reopen) = make(adapter)
        store.set("grid", forKey: "layout")
        store.set(["a": "b"], forKey: "anchors")
        store.set(2, forKey: "used")
        store.set("gone", forKey: "removed")
        store.removeObject(forKey: "removed")

        let later = reopen()
        #expect(later.string(forKey: "layout") == "grid")
        #expect(later.dictionary(forKey: "anchors") as? [String: String] == ["a": "b"])
        #expect(later.integer(forKey: "used") == 2)
        #expect(later.object(forKey: "removed") == nil)
    }

    #if canImport(Darwin)
    /// The whole safety of this port on iOS: nothing saved on a phone moves.
    @Test("On iOS the store is UserDefaults.standard itself")
    func iosKeepsItsDefaults() {
        #expect(PlatformDefaults.standard === UserDefaults.standard)
    }
    #endif

    // MARK: - The file store

    @Test("A file that cannot be read is kept aside, not written over")
    func unreadableKept() throws {
        let folder = URL.temporaryDirectory.appending(path: "quietcast.tests.kv.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "preferences.plist")
        let garbage = Data("not a property list".utf8)
        try garbage.write(to: url)

        let store = FileKeyValueStore(at: url)
        #expect(store.object(forKey: "anything") == nil)
        store.set("fresh", forKey: "k")

        let aside = try FileManager.default.contentsOfDirectory(atPath: folder.path())
            .filter { $0.hasPrefix("preferences.plist.unreadable-") }
        #expect(aside.count == 1)
        let kept = try Data(contentsOf: folder.appending(path: try #require(aside.first)))
        #expect(kept == garbage)
        #expect(FileKeyValueStore(at: url).string(forKey: "k") == "fresh")
    }

    @Test("A value that is not a property list is refused, and the rest kept")
    func refusesOthers() {
        struct NotStorable {}
        let url = URL.temporaryDirectory.appending(path: "quietcast.tests.kv.\(UUID().uuidString).plist")
        let store = FileKeyValueStore(at: url)
        store.set("kept", forKey: "k")
        store.set(NotStorable(), forKey: "bad")
        #expect(store.object(forKey: "bad") == nil)
        #expect(FileKeyValueStore(at: url).string(forKey: "k") == "kept")
    }
}
