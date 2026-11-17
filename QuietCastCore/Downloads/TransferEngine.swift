import Foundation

/// The transfer engine port (docs/android/shared-code.md §3): how
/// `DownloadManager` fetches a part to a file and finds it again after a
/// relaunch. A background `URLSession` on Apple platforms
/// (`TransferEngine+URLSession.swift`); on Android a user-initiated data
/// transfer job, or a `dataSync` foreground service before API 34 (phase 3).
///
/// **Shaped like a background session on purpose**, because the manager's
/// rules are about one:
/// - a transfer carries a **label** (`DownloadManager.taskDescription`) that
///   survives the app being killed, which is the only way a relaunched
///   process can say which part a finished file belongs to;
/// - a finished file exists only until `transferFinished` returns, so it is
///   moved inside the call, never from a `Task`;
/// - "finished" means a response ended, not that it was a success: the status
///   and lengths come with it, and a 401 body or a short transcode are the
///   manager's to refuse (state-of-the-app §3.50);
/// - a cancelled transfer can hand back what it fetched, to resume from;
/// - the engine cannot be rebuilt or reconfigured once made (§3.39), so
///   anything that varies per transfer travels on the `URLRequest`.
public protocol TransferEngine: AnyObject, Sendable {
    /// A transfer of `request` to a file, made but **not begun**: the
    /// manager records it before calling `begin()`, so no event can arrive
    /// for a transfer it does not know (`DownloadManager.track`).
    func prepare(_ request: URLRequest, label: String) -> any TransferTask
    /// The same, carrying on from what a cancelled transfer handed back.
    func prepare(resumingFrom resumeData: Data, label: String) -> any TransferTask
    /// Every transfer the engine holds, this launch's and earlier ones'.
    func transfers() async -> [any TransferTask]
    /// For the test that says the engine itself never refuses mobile data:
    /// the listener's choice is on each request.
    var allowsCellularAccess: Bool { get }
}

/// One transfer, as `transfers()` lists it.
public protocol TransferTask: AnyObject, Sendable {
    var transferID: Int { get }
    var label: String? { get }
    /// Running or suspended: neither finished nor being cancelled.
    var isLive: Bool { get }
    func begin()
    func cancel()
    /// Cancels, handing back what was fetched when it can be resumed.
    func cancelKeepingResumeData() async -> Data?
}

/// What the server said about a finished transfer.
public struct TransferResponse: Sendable, Equatable {
    public var status: Int
    public var suggestedFilename: String?
    public var mimeType: String?
    /// Where the transfer was first sent.
    public var url: URL?
    /// `-1` when the server declared nothing.
    public var expectedContentLength: Int64
    public var contentRange: String?

    public init(status: Int, suggestedFilename: String?, mimeType: String?, url: URL?, expectedContentLength: Int64, contentRange: String?) {
        self.status = status
        self.suggestedFilename = suggestedFilename
        self.mimeType = mimeType
        self.url = url
        self.expectedContentLength = expectedContentLength
        self.contentRange = contentRange
    }
}

/// What an engine reports. **Called on the engine's own queue, never the
/// main actor**: `transferFinished` must move its file before it returns,
/// and `transferWrote` arrives hundreds of times a second.
public protocol TransferEngineDelegate: AnyObject, Sendable {
    func transferFinished(_ id: Int, label: String?, file: URL, response: TransferResponse)
    func transferWrote(_ id: Int, total: Int64, expected: Int64?)
    /// Ended without a file. `reason` is nil for a cancellation.
    func transferFailed(_ id: Int, label: String?, reason: String?, resumeData: Data?)
    /// The engine will never run another transfer. Nothing should cause it.
    func transferEngineInvalidated(detail: String)
    /// Everything held for a background wake has been handed over.
    func transferEngineFinishedBackgroundEvents()
}
