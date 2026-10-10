import Foundation

/// How far through an item the listener is: the one answer every row gives.
///
/// Rows, headers and buttons each used to decide this for themselves, and three
/// on the book and episode screens decided "started" as `position > 30` while
/// Home, CarPlay's Resume tab and the podcast sweep used
/// `HomeStore.startedThreshold`. The same episode was on Continue listening and
/// showed its full length on its own row (forensic audit V7, CP7's third copy).
/// A view asks this and formats the answer; it does not decide.
public enum ListeningState: Equatable, Sendable {
    /// Not begun, or not far enough in to count. The item's length, if known.
    case notStarted(duration: TimeInterval?)
    /// Part way through. `fraction` and `remaining` are nil when no length is
    /// known anywhere: it is still started, there is just nothing to quote.
    case inProgress(fraction: Double?, remaining: TimeInterval?)
    /// Marked finished, whatever the position says.
    case finished

    /// - Parameters:
    ///   - progress: what is recorded for the item, if anything.
    ///   - duration: the item's own length, used when the record has none.
    public init(progress: LocalProgress?, duration: TimeInterval?) {
        guard let progress else {
            self = .notStarted(duration: duration)
            return
        }
        if progress.isFinished {
            self = .finished
            return
        }
        guard progress.position > HomeStore.startedThreshold else {
            self = .notStarted(duration: progress.duration ?? duration)
            return
        }
        let length = progress.duration ?? duration
        guard let length, length > progress.position else {
            self = .inProgress(fraction: nil, remaining: nil)
            return
        }
        self = .inProgress(fraction: progress.position / length, remaining: length - progress.position)
    }

    /// Whether a play button should say Resume.
    public var hasStarted: Bool {
        if case .inProgress = self { return true }
        return false
    }
}
