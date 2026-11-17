#if canImport(Darwin)
import Foundation

public enum PlatformTransfers {
    public static func engine(identifier: String, pins: PinnedHosts, delegate: any TransferEngineDelegate) -> any TransferEngine {
        BackgroundTransferEngine(identifier: identifier, pins: pins, delegate: delegate)
    }
}

/// The transfer engine port's Apple half: one background `URLSession`.
///
/// Its identifier is a **cache key** (state-of-the-app §3.39): asking for a
/// session with an identifier Foundation already knows returns the *same
/// object* and silently discards the configuration handed to it, and
/// `invalidateAndCancel()` does not free the identifier. So it is made once,
/// permissive, and never rebuilt; the listener's mobile-data choice travels on
/// each request (`DownloadManager.start`).
final class BackgroundTransferEngine: NSObject, TransferEngine, @unchecked Sendable {
    private var session: URLSession!
    /// Set once, before the session exists, so a background relaunch's first
    /// event has somewhere to go.
    private weak var delegate: (any TransferEngineDelegate)?
    /// The certificate pins a download's TLS challenge is answered from.
    private let pins: PinnedHosts

    init(identifier: String, pins: PinnedHosts, delegate: any TransferEngineDelegate) {
        self.pins = pins
        self.delegate = delegate
        super.init()
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.allowsCellularAccess = true
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        // A download authenticates in its URL and needs nothing kept for it.
        // Left to the defaults, a background session uses the shared cookie
        // jar and the shared URL cache, which are on disk (§3.73).
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        // Named like every other request, for the server's logs (C5).
        configuration.httpAdditionalHeaders = ["User-Agent": ServerHTTPClient.userAgent]
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    var allowsCellularAccess: Bool { session.configuration.allowsCellularAccess }

    func prepare(_ request: URLRequest, label: String) -> any TransferTask {
        let task = session.downloadTask(with: request)
        task.taskDescription = label
        return task
    }

    func prepare(resumingFrom resumeData: Data, label: String) -> any TransferTask {
        let task = session.downloadTask(withResumeData: resumeData)
        task.taskDescription = label
        return task
    }

    func transfers() async -> [any TransferTask] {
        await session.allTasks
    }
}

extension URLSessionTask: TransferTask {
    public var transferID: Int { taskIdentifier }
    public var label: String? { taskDescription }
    public func begin() { resume() }
    public var isLive: Bool {
        switch state {
        case .running, .suspended: true
        case .canceling, .completed: false
        @unknown default: false
        }
    }

    /// The system hands back everything already fetched when a transfer can
    /// be picked up again. Dropping it means starting a part-finished
    /// audiobook part from zero.
    public func cancelKeepingResumeData() async -> Data? {
        guard let download = self as? URLSessionDownloadTask else {
            cancel()
            return nil
        }
        return await withCheckedContinuation { continuation in
            download.cancel { continuation.resume(returning: $0) }
        }
    }
}

extension BackgroundTransferEngine: URLSessionDownloadDelegate {

    /// The background session's redirects, under the same `RedirectPolicy`
    /// every other request obeys (forensic audit H5). This session followed
    /// every redirect by Foundation's defaults, down to plain HTTP included.
    ///
    /// Another host is allowed: a download carries its credentials in its
    /// URL's query string and sends no authorisation header. A step down from
    /// HTTPS is refused. **"A redirect does not copy the query" is true of
    /// Foundation, not of a server**: a proxy answering
    /// `301 https://elsewhere$request_uri` copies it itself, so a redirect
    /// that leaves the server has the original's credentials taken back out
    /// (`RedirectPolicy.stripped`).
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(RedirectPolicy.follow(request, from: task.originalRequest, crossHost: true))
    }

    /// A download's TLS challenge, answered by the rule every other session
    /// follows: the system's evaluation first, then the listener's pin for
    /// that host and port, compared in constant time, and nothing else.
    ///
    /// **Nothing answered it once**, so a server whose self-signed certificate
    /// the listener had pinned browsed, played covers and failed every
    /// download. The pins come from `PinnedHosts`, seeded from the saved
    /// server list itself, because iOS relaunches the app in the background
    /// to answer exactly this challenge, possibly before anything else ran.
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disposition, credential) = ServerTrustEvaluator.disposition(for: challenge) { [pins] in
            pins.fingerprint(for: $0)
        }
        completionHandler(disposition, credential)
    }

    /// The same, for a challenge the session hands to the task instead:
    /// which method a session calls is its own business, so both answer
    /// alike.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let http = downloadTask.response as? HTTPURLResponse
        delegate?.transferFinished(
            downloadTask.taskIdentifier,
            label: downloadTask.taskDescription,
            file: location,
            response: TransferResponse(
                status: http?.statusCode ?? 0,
                suggestedFilename: downloadTask.response?.suggestedFilename,
                mimeType: downloadTask.response?.mimeType,
                url: downloadTask.originalRequest?.url,
                expectedContentLength: downloadTask.response?.expectedContentLength ?? NSURLSessionTransferSizeUnknown,
                contentRange: http?.value(forHTTPHeaderField: "Content-Range")
            )
        )
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        delegate?.transferWrote(
            downloadTask.taskIdentifier,
            total: totalBytesWritten,
            expected: totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        )
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
        delegate?.transferEngineInvalidated(detail: error.map(LogSafe.describe) ?? "no error")
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let nsError = error as NSError
        let cancelled = nsError.code == NSURLErrorCancelled
        if !cancelled {
            DownloadLog.session.error(
                "Task \(task.taskIdentifier, privacy: .public) ended with \(LogSafe.describe(error), privacy: .public)"
            )
        }
        delegate?.transferFailed(
            task.taskIdentifier,
            label: task.taskDescription,
            reason: cancelled ? nil : error.localizedDescription,
            resumeData: nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        )
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        delegate?.transferEngineFinishedBackgroundEvents()
    }
}
extension DownloadManager {
    /// The background session's engine, for the tests that ask it directly
    /// how it answers a redirect or a TLS challenge.
    var backgroundEngine: BackgroundTransferEngine { engine as! BackgroundTransferEngine }
}
#endif
