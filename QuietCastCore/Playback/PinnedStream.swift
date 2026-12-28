#if canImport(AVFoundation)
import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Streaming from a server whose certificate the listener pinned.
///
/// **AVFoundation's own loader never asks the app about a certificate.** It
/// fetches a stream with a session of its own, with no delegate this app can
/// reach, so a self-signed certificate the listener pinned in the setup flow
/// is refused there exactly as if it had never been pinned: the server
/// browsed, its covers drew (they go through `PinnedURLSession`), and every
/// track failed to play. A resource loader is the supported way in: the
/// player is given a URL on a scheme only this app understands, and
/// AVFoundation asks the loader for each range of bytes, which the loader
/// fetches through a session that honours the pin.
///
/// **Only for pinned servers.** Everything else keeps AVFoundation's own
/// loader, which is what every stream has always played through: the loader
/// can only make a pinned server better than it was, which was not playing
/// at all. A side effect worth having: the URL the player holds carries no
/// credential, only an opaque identifier; the signed URL stays in the loader.
enum PinnedStream {
    /// The scheme the player sees in place of `https`.
    static let scheme = "quietcast-pinned"

    /// The item to play `url` with.
    ///
    /// - Parameters:
    ///   - pins: whose pins to consult. `PinnedHosts.shared` but for a test.
    ///   - purged: returns once the shared cookie jar and URL cache earlier
    ///     builds wrote to are empty. `LegacyHTTPState.ensurePurged` but for
    ///     a test.
    static func playerItem(
        for url: URL,
        pins: PinnedHosts = .shared,
        purged: () -> Void = LegacyHTTPState.ensurePurged
    ) -> AVPlayerItem {
        guard needsLoader(url, pins: pins) else {
            // **Precise, for a file on the device** (§3.100). An MP3 of
            // varying bit rate with no index is seeked by estimate: on a real
            // 41-minute part the audio landed up to 7 seconds from where the
            // clock said, and stayed that far out to the end. Not for a
            // stream, where being precise can mean reading the whole file.
            guard !url.isFileURL else {
                return AVPlayerItem(asset: AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]))
            }
            // **Not before the launch purge has finished** (1.4, FI4). This
            // is the one request in the app made by AVFoundation's own
            // networking, which reads the default cookie jar for the
            // address: a refresh-token cookie an old build left there would
            // go with it. The purge runs off the main thread now, so it is
            // waited for here; once it has run this is a lock and a flag,
            // and a file on the device, above, never comes this way.
            purged()
            // Named in the server's logs as QuietCast rather than as
            // "AppleCoreMedia", like every other request the app makes (C5).
            return AVPlayerItem(asset: AVURLAsset(url: url, options: [AVURLAssetHTTPUserAgentKey: ServerHTTPClient.userAgent]))
        }
        return AVPlayerItem(asset: PinnedStreamAsset(source: url))
    }

    /// Whether `url` is on a server whose certificate the listener pinned.
    /// A file, or anything not over TLS, never is.
    /// A pinned certificate, or a header the listener asked for (1.4, F12):
    /// `AVURLAsset` has no supported way to send one, and the loader's own
    /// session does. Without this a book behind Cloudflare Access listed,
    /// drew its cover and would not play.
    static func needsLoader(_ url: URL, pins: PinnedHosts, headers: RequestHeaders = .shared) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if scheme == "https", pins.fingerprint(for: url) != nil { return true }
        return (scheme == "https" || scheme == "http") && headers.hasHeaders(for: url)
    }
}

/// An asset whose bytes come through a `PinnedStreamLoader`.
///
/// A subclass for one reason: `AVAssetResourceLoader` holds its delegate
/// weakly, so something has to keep the loader alive for as long as the
/// asset is, and the asset itself is the one object whose lifetime is exactly
/// that.
final class PinnedStreamAsset: AVURLAsset, @unchecked Sendable {
    let loader: PinnedStreamLoader

    init(source: URL, transport: PinnedStreamTransport = .shared) {
        let loader = PinnedStreamLoader(source: source, transport: transport)
        self.loader = loader
        super.init(url: loader.placeholder, options: nil)
        resourceLoader.setDelegate(loader, queue: transport.queue)
    }
}

/// Answers AVFoundation's requests for one stream's bytes.
///
/// Every request it is handed and every byte the session delivers arrive on
/// `PinnedStreamTransport.queue`, which is what makes `loads` safe without a
/// lock, and lets `AVAssetResourceLoadingRequest`, which is not `Sendable`,
/// stay on the one queue it was handed over on.
final class PinnedStreamLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    /// The real, signed URL. Never handed to the player.
    let source: URL
    /// What the player is given instead: no host, no credential.
    let placeholder: URL
    private let transport: PinnedStreamTransport

    /// One loading request being answered, and how far it has got.
    private final class Load {
        let request: AVAssetResourceLoadingRequest
        let task: URLSessionDataTask
        /// The first byte asked for.
        let start: Int64
        /// The last byte asked for, inclusive, or `nil` for "to the end".
        let end: Int64?
        /// Bytes still to drop before answering: a server that ignored the
        /// `Range` header sends the file from its first byte.
        var skip: Int64 = 0

        init(request: AVAssetResourceLoadingRequest, task: URLSessionDataTask, start: Int64, end: Int64?) {
            self.request = request
            self.task = task
            self.start = start
            self.end = end
        }
    }

    private var loads: [Int: Load] = [:]

    init(source: URL, transport: PinnedStreamTransport) {
        self.source = source
        self.transport = transport
        // The file's extension is kept: it is the last clue to the format
        // when a server sends `application/octet-stream`.
        var placeholder = URLComponents()
        placeholder.scheme = PinnedStream.scheme
        placeholder.host = "stream"
        placeholder.path = "/\(UUID().uuidString)" + (source.pathExtension.isEmpty ? "" : ".\(source.pathExtension)")
        self.placeholder = placeholder.url ?? URL(string: "\(PinnedStream.scheme)://stream/\(UUID().uuidString)")!
        super.init()
    }

    // MARK: AVAssetResourceLoaderDelegate

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard loadingRequest.request.url?.scheme == PinnedStream.scheme else { return false }
        let range = Self.byteRange(for: loadingRequest.dataRequest)
        var request = RequestHeaders.shared.applied(to: URLRequest(url: source))
        request.setValue(range.header, forHTTPHeaderField: "Range")
        let task = transport.dataTask(with: request, owner: self)
        loads[task.taskIdentifier] = Load(request: loadingRequest, task: task, start: range.start, end: range.end)
        task.resume()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        for (id, load) in loads where load.request === loadingRequest {
            loads[id] = nil
            load.task.cancel()
        }
    }

    /// The `Range` header for what AVFoundation asked for.
    ///
    /// A request for content information alone (no data request) still has
    /// to fetch something to read the headers from, so it asks for two bytes,
    /// which is what AVFoundation's own first request does.
    static func byteRange(for dataRequest: AVAssetResourceLoadingDataRequest?) -> (header: String, start: Int64, end: Int64?) {
        guard let dataRequest else { return ("bytes=0-1", 0, 1) }
        let start = dataRequest.requestedOffset
        if dataRequest.requestsAllDataToEndOfResource || dataRequest.requestedLength <= 0 {
            return ("bytes=\(start)-", start, nil)
        }
        let end = start + Int64(dataRequest.requestedLength) - 1
        return ("bytes=\(start)-\(end)", start, end)
    }

    // MARK: From the transport, on its queue

    func received(_ response: URLResponse, for taskID: Int) -> URLSession.ResponseDisposition {
        guard let load = loads[taskID] else { return .cancel }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 || http.statusCode == 206 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            finish(taskID, error: URLError(
                status == 401 || status == 403 ? .userAuthenticationRequired : .badServerResponse
            ))
            return .cancel
        }
        if let information = load.request.contentInformationRequest {
            information.contentType = Self.contentType(of: http, source: source)
            if let total = Self.totalLength(of: http) {
                information.contentLength = total
            }
            information.isByteRangeAccessSupported = http.statusCode == 206
                || http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes"
        }
        load.skip = http.statusCode == 200 ? load.start : 0
        // Content information only: the headers were all that was wanted.
        if load.request.dataRequest == nil {
            finish(taskID, error: nil)
            return .cancel
        }
        return .allow
    }

    func received(_ data: Data, for taskID: Int) {
        guard let load = loads[taskID], let dataRequest = load.request.dataRequest else { return }
        var chunk = data
        if load.skip > 0 {
            let dropped = min(Int64(chunk.count), load.skip)
            chunk = chunk.subdata(in: chunk.startIndex.advanced(by: Int(dropped))..<chunk.endIndex)
            load.skip -= dropped
        }
        guard !chunk.isEmpty else { return }
        if let end = load.end {
            let remaining = end + 1 - dataRequest.currentOffset
            guard remaining > 0 else {
                finish(taskID, error: nil)
                return
            }
            if Int64(chunk.count) > remaining {
                chunk = chunk.subdata(in: chunk.startIndex..<chunk.startIndex.advanced(by: Int(remaining)))
            }
        }
        dataRequest.respond(with: chunk)
        if let end = load.end, dataRequest.currentOffset > end {
            finish(taskID, error: nil)
        }
    }

    func completed(_ taskID: Int, error: (any Error)?) {
        // Already answered (or cancelled by AVFoundation): the task's own
        // ending, often a cancellation this loader asked for, says nothing new.
        guard loads[taskID] != nil else { return }
        finish(taskID, error: error)
    }

    /// Ends one loading request, and the task behind it if it is still going.
    private func finish(_ taskID: Int, error: (any Error)?) {
        guard let load = loads.removeValue(forKey: taskID) else { return }
        if !load.request.isFinished, !load.request.isCancelled {
            if let error {
                // Redacted: AVFoundation keeps the error on the item, and a
                // `URLError`'s description is its whole URL, which here is
                // the signed one.
                load.request.finishLoading(with: CredentialRedaction.redacting(error))
            } else {
                load.request.finishLoading()
            }
        }
        if load.task.state == .running || load.task.state == .suspended {
            load.task.cancel()
        }
    }

    /// The whole file's length: after the slash in a 206's `Content-Range`,
    /// or a 200's `Content-Length`.
    static func totalLength(of response: HTTPURLResponse) -> Int64? {
        if response.statusCode == 206 {
            return DownloadManager.totalBytes(inContentRange: response.value(forHTTPHeaderField: "Content-Range"))
        }
        return response.expectedContentLength > 0 ? response.expectedContentLength : nil
    }

    /// The uniform type AVFoundation needs to pick a demuxer.
    ///
    /// From the MIME type when it names audio, then from the server's file
    /// name or the URL's extension, for a server that says
    /// `application/octet-stream`. A guess is better than nothing at all:
    /// with no type AVFoundation refuses the asset outright.
    static func contentType(of response: HTTPURLResponse, source: URL) -> String {
        let known: [String: UTType] = [
            "audio/mpeg": .mp3, "audio/mp3": .mp3,
            "audio/mp4": .mpeg4Audio, "audio/x-m4a": .mpeg4Audio, "audio/m4a": .mpeg4Audio,
            "audio/x-m4b": .mpeg4Audio, "audio/m4b": .mpeg4Audio, "audio/aac": .mpeg4Audio,
            "audio/flac": UTType("org.xiph.flac") ?? .audio, "audio/x-flac": UTType("org.xiph.flac") ?? .audio,
            "audio/wav": .wav, "audio/x-wav": .wav, "audio/wave": .wav,
            "audio/aiff": .aiff, "audio/x-aiff": .aiff
        ]
        if let mime = response.mimeType?.lowercased() {
            if let type = known[mime] { return type.identifier }
            if let type = UTType(mimeType: mime), type.conforms(to: .audio) { return type.identifier }
        }
        let extensions = [
            response.suggestedFilename.map { ($0 as NSString).pathExtension },
            source.pathExtension
        ]
        for case let fileExtension? in extensions where !fileExtension.isEmpty {
            if let type = UTType(filenameExtension: fileExtension), type.conforms(to: .audio) {
                return type.identifier
            }
        }
        return UTType.mpeg4Audio.identifier
    }
}

/// One session for every pinned stream, and the way back from its tasks to
/// the loader that started each.
///
/// One session rather than one per loader: a session holds its delegate
/// strongly until it is invalidated, so a session per loader is a cycle to be
/// broken by hand at exactly the moment AVFoundation lets go of an asset,
/// which nothing announces. The loaders are held weakly here instead.
final class PinnedStreamTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = PinnedStreamTransport()

    /// The queue everything happens on: the session's delegate callbacks and
    /// every loader's resource-loader callbacks.
    let queue = DispatchQueue(label: "uk.co.quietlyuseful.quietcast.pinned-stream")

    private let pin: @Sendable (PinScope) -> String?
    private var session: URLSession!
    /// Only touched on `queue`.
    private var owners: [Int: WeakOwner] = [:]

    private struct WeakOwner {
        weak var loader: PinnedStreamLoader?
    }

    /// - Parameters:
    ///   - pin: the pin for an address. `PinnedHosts.shared` but for a test.
    ///   - protocolClasses: stand-ins for the network, for tests.
    init(
        pin: @escaping @Sendable (PinScope) -> String? = { PinnedHosts.shared.fingerprint(for: $0) },
        protocolClasses: [AnyClass]? = nil
    ) {
        self.pin = pin
        super.init()
        // The same as every other session here: nothing kept on disk, the
        // same TLS floor, the same User-Agent.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        configuration.timeoutIntervalForRequest = 30
        configuration.httpAdditionalHeaders = ["User-Agent": ServerHTTPClient.userAgent]
        if let protocolClasses {
            configuration.protocolClasses = protocolClasses
        }
        let operations = OperationQueue()
        operations.underlyingQueue = queue
        operations.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: operations)
    }

    /// A task for `request`, reporting to `owner`. Called on `queue`.
    func dataTask(with request: URLRequest, owner: PinnedStreamLoader) -> URLSessionDataTask {
        let task = session.dataTask(with: request)
        owners[task.taskIdentifier] = WeakOwner(loader: owner)
        return task
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disposition, credential) = ServerTrustEvaluator.disposition(for: challenge, pin: pin)
        completionHandler(disposition, credential)
    }

    /// The same, for a challenge handed to the task instead. See
    /// `ServerTrustEvaluator`: which of the two a session calls is not the
    /// caller's to choose.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disposition, credential) = ServerTrustEvaluator.disposition(for: challenge, pin: pin)
        completionHandler(disposition, credential)
    }

    /// The stream's credential is in its query, which Foundation does not
    /// copy onto a redirect, and `RedirectPolicy.stripped` takes back out if
    /// the server copied it into `Location` itself. Never down to plain text.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let allowed = RedirectPolicy.allows(from: task.originalRequest?.url, to: request.url, crossHost: true)
        completionHandler(allowed ? RedirectPolicy.stripped(request, leaving: task.originalRequest) : nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let loader = owners[dataTask.taskIdentifier]?.loader else {
            completionHandler(.cancel)
            return
        }
        completionHandler(loader.received(response, for: dataTask.taskIdentifier))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let loader = owners[dataTask.taskIdentifier]?.loader else {
            dataTask.cancel()
            return
        }
        loader.received(data, for: dataTask.taskIdentifier)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let loader = owners.removeValue(forKey: task.taskIdentifier)?.loader
        loader?.completed(task.taskIdentifier, error: error)
    }

    /// Ends the session. Only a test's own transport is ever invalidated.
    func invalidate() {
        session.invalidateAndCancel()
    }
}
#endif
