import Foundation

/// Whether to notify the listener that a server wants its password again.
///
/// Only with the app off the screen, where the "Sign in" strip cannot be seen,
/// and at most once a day for each server: a phone in a car connects again and
/// again, and each attempt is refused the same way. state-of-the-app.md §3.99.
@MainActor
public final class SignInReminder {
    private let defaults: any KeyValueStore
    private static let key = "quietcast.signin.reminded"
    static let interval: TimeInterval = 24 * 60 * 60

    public init(defaults: any KeyValueStore = PlatformDefaults.standard) {
        self.defaults = defaults
    }

    /// Answers whether to say it now, and remembers having said so.
    public func shouldRemind(server: UUID, isOnScreen: Bool, now: Date = Date()) -> Bool {
        guard !isOnScreen else { return false }
        let key = "\(Self.key).\(server.uuidString)"
        let last = defaults.object(forKey: key) as? Double ?? 0
        // A date in the future is a clock that moved, not a reminder to come.
        if last > 0, (0..<Self.interval).contains(now.timeIntervalSince1970 - last) { return false }
        defaults.set(now.timeIntervalSince1970, forKey: key)
        return true
    }
}
