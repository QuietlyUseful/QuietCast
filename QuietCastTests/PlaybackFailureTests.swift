import Foundation
import Network
import Testing
@testable import QuietCastCore

/// What happens when something will not play: it is renewed as often as its
/// token runs out, it says why, and play tries again. state-of-the-app.md
/// §3.99, from the developer's report of 2026-12-25.
@Suite("Playback that fails", .serialized)
@MainActor
struct PlaybackFailureTests {
    private typealias Port = AudioEnginePortTests

    private let books = UUID()

    private func make() -> (PlaybackController, Port.FakeEngine) {
        let engine = Port.FakeEngine()
        return (PlaybackController(
            engine: engine, session: Port.FakeSession(), nowPlaying: SilentPresenter(),
            remoteCommands: { _ in Port.FakeRemoteCommands() }
        ), engine)
    }

    private final class SilentPresenter: NowPlayingPresenting, @unchecked Sendable {
        @MainActor func update(item: PlaybackItem, itemTime: TimeInterval, duration: TimeInterval, rate: Double) {}
        @MainActor func clear() {}
    }

    private func url(_ token: Int, part: Int = 0) -> URL {
        URL(string: "https://books.example.test/file/\(part)?token=\(token)")!
    }

    private func entry(_ kind: MediaKind = .audiobook, _ id: String = "bk") -> MediaEntry {
        MediaEntry(id: MediaID(serverID: books, kind: kind, remoteID: id), role: kind == .music ? .track : .book, title: "The Long Corridor")
    }

    private func book() -> PlaybackItem {
        PlaybackItem(id: entry().id, title: "The Long Corridor", duration: 36000,
                     timeline: .single(duration: 36000, source: .remote(url(0))))
    }

    private func waitFor(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    // MARK: - Renewing

    @Test("A one-file book survives its second token as well as its first")
    func renewsAtEveryExpiry() async {
        let (controller, engine) = make()
        controller.renewalInterval = 0
        var asked = 0
        controller.refreshStreams = { _ in
            asked += 1
            return .single(duration: 36000, source: .remote(self.url(asked)))
        }
        await controller.play(book())
        for expiry in 1...3 {
            engine.watched?.engineStatus = .ready
            engine.currentTime = TimeInterval(expiry) * 3600
            controller.handleFailure(reason: "401")
            #expect(await waitFor { asked == expiry && engine.watched?.url == self.url(expiry) })
            #expect(controller.status == .playing)
        }
    }

    @Test("A refused sign-in stops a book where it is, and says so")
    func refusedSignInKeepsThePlace() async {
        let (controller, engine) = make()
        controller.refreshStreams = { _ in throw ServerError.credentialsRejected }
        var item = book()
        item.timeline = Timeline(parts: (0..<3).map {
            Timeline.Part(index: $0, startOffset: Double($0) * 3600, duration: 3600, source: .remote(url(0, part: $0)))
        })
        await controller.play(item, startAt: 1800)
        engine.watched?.engineStatus = .ready
        controller.handleFailure(reason: "401")

        #expect(await waitFor { controller.status.isFailed })
        #expect(controller.signInNeeded == .audiobookshelf)
        #expect(controller.status.failureReason?.contains("Audiobookshelf") == true)
        #expect(controller.itemTime < 3600, "it went on to the next part: \(controller.itemTime)")
    }

    @Test("A book whose server went away stops where it is")
    func lostServerKeepsThePlace() async {
        let (controller, engine) = make()
        controller.refreshStreams = { _ in throw ServerError.network(detail: "timed out") }
        var item = book()
        item.timeline = Timeline(parts: (0..<2).map {
            Timeline.Part(index: $0, startOffset: Double($0) * 3600, duration: 3600, source: .remote(url(0, part: $0)))
        })
        await controller.play(item, startAt: 1800)
        engine.watched?.engineStatus = .ready
        controller.handleFailure(reason: "offline")

        #expect(await waitFor { controller.status.isFailed })
        #expect(controller.signInNeeded == nil)
        #expect(controller.itemTime < 3600)
    }

    // MARK: - Saying so

    @Test("A sign-in that expired is named when a tap will not play")
    func tapSaysWhy() async {
        let (controller, _) = make()
        controller.resolveItem = { _ in throw ServerError.credentialsRejected }
        await controller.play(entry: entry())
        #expect(controller.signInNeeded == .audiobookshelf)
        #expect(controller.failureCount == 1)
        // The same failure again is a second tap that did nothing.
        await controller.play(entry: entry())
        #expect(controller.failureCount == 2)

        controller.resolveItem = { _ in throw ServerError.credentialsRejected }
        await controller.play(entry: entry(.music, "song"))
        #expect(controller.signInNeeded == .navidrome)
    }

    @Test("A cue that fails at launch is not announced")
    func cueIsQuiet() async {
        let (controller, _) = make()
        controller.resolveItem = { _ in throw ServerError.network(detail: "off") }
        await controller.play(entries: [entry()], startingAt: 0, beginPaused: true)
        #expect(controller.status.isFailed)
        #expect(controller.failureCount == 0)
    }

    @Test("What was playing stops when the next choice will not load")
    func oldAudioStops() async {
        let (controller, engine) = make()
        await controller.play(book())
        #expect(engine.rate > 0)
        controller.resolveItem = { _ in throw ServerError.credentialsRejected }
        await controller.play(entry: entry(.music, "song"))
        #expect(engine.rate == 0)
    }

    // MARK: - Trying again

    @Test("Play after a failure loads it again where it stopped")
    func playTriesAgain() async {
        let (controller, engine) = make()
        await controller.play(book(), startAt: 7200)
        let dead = engine.watched
        dead?.engineStatus = .failed
        controller.handleFailure(reason: "401")
        #expect(await waitFor { controller.status.isFailed })

        #expect(controller.remotePlay())
        #expect(await waitFor { controller.status == .playing })
        #expect(engine.watched !== dead)
        #expect(abs(controller.itemTime - 7200) < 1)
    }

    @Test("A car's play tries again what never loaded, from the album's place")
    func playTriesAgainWithNothingLoaded() async {
        let (controller, _) = make()
        let song = entry(.music, "song")
        controller.resolveItem = { _ in throw ServerError.credentialsRejected }
        await controller.play(entries: [song], startingAt: 0, startAt: 95)
        #expect(controller.item == nil)

        var asked = 0
        controller.resolveItem = { _ in
            asked += 1
            return PlaybackItem(id: song.id, title: "Song", duration: 200,
                                timeline: .single(duration: 200, source: .remote(self.url(1))))
        }
        #expect(controller.remotePlay())
        #expect(controller.remotePlay(), "an impatient second press")
        #expect(await waitFor { controller.status == .playing })
        #expect(asked == 1)
        #expect(abs(controller.itemTime - 95) < 1)
        #expect(controller.signInNeeded == nil)
    }

    @Test("A stream that is only slow is waited for, not signed again")
    func slowIsNotRefused() async throws {
        let (controller, engine) = make()
        controller.refusalChecks = [.milliseconds(10), .milliseconds(10)]
        var checked = 0, renewed = 0
        controller.isStreamRefused = { _ in checked += 1; return false }
        controller.refreshStreams = { _ in renewed += 1; return nil }
        await controller.play(book())
        engine.delegate?.engine(engine, itemStalled: engine.watched!)
        #expect(await waitFor { checked == 2 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(renewed == 0)
        #expect(controller.status == .loading)
    }

    @Test("A stream refused while paused is not touched until play is pressed")
    func pausedIsLeftAlone() async throws {
        let (controller, engine) = make()
        controller.refusalChecks = [.milliseconds(30)]
        var checked = 0
        controller.isStreamRefused = { _ in checked += 1; return true }
        await controller.play(book())
        engine.delegate?.engine(engine, itemStalled: engine.watched!)
        controller.pause()
        try await Task.sleep(for: .milliseconds(100))
        #expect(checked == 0)
        #expect(controller.status == .paused)
    }

    // MARK: - A real player

    /// `AVPlayer` decides for itself how it takes a 401 half way through a
    /// file, so it is asked. The answer is that it does not say: it buffers for
    /// ever, and without `isStreamRefused` this stops at the first expiry. A long silent file on a local server, whose token
    /// is refused from the moment the test says, and a jump past the buffer.
    @Test("A real player whose token runs out mid-file carries on with the next one")
    func realPlayerSurvivesExpiry() async throws {
        let server = try ExpiringAudioServer()
        let base = try await server.start()
        defer { server.stop() }
        let source = { (token: Int) in SourceRef.remote(base.appending(queryItems: [.init(name: "token", value: "\(token)")])) }

        let controller = PlaybackController(session: Port.FakeSession(), nowPlaying: SilentPresenter())
        defer { controller.stop() }
        controller.renewalInterval = 0
        var asked = 0
        controller.refreshStreams = { _ in
            asked += 1
            return .single(duration: ExpiringAudioServer.seconds, source: source(server.validToken))
        }
        controller.isStreamRefused = { await PinnedURLSession.refuses($0) }
        let item = PlaybackItem(id: entry().id, title: "Long", duration: ExpiringAudioServer.seconds,
                                timeline: .single(duration: ExpiringAudioServer.seconds, source: source(0)))
        await controller.play(item)
        #expect(await waitFor { controller.itemTime > 0.3 })

        for expiry in 1...2 {
            server.expire()
            let target = TimeInterval(expiry) * 3000
            controller.seek(to: target)
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline, !(asked >= expiry && controller.itemTime > target + 0.3) {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(asked >= expiry, "the player never reported the refusal")
            #expect(controller.itemTime > target + 0.3, "stopped at \(controller.itemTime), \(controller.status)")
            #expect(controller.status == .playing)
        }
    }
}

/// Two and a half hours of silence as a WAV, by byte range, to whoever holds
/// the current token.
private final class ExpiringAudioServer: @unchecked Sendable {
    static let seconds: TimeInterval = 9000
    private static let rate = 16000
    private static var dataBytes: Int { Int(seconds) * rate * 2 }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "expiring-audio")
    private let lock = NSLock()
    private var token = 0
    private var connections: [NWConnection] = []

    init() throws { listener = try NWListener(using: .tcp, on: .any) }

    var validToken: Int { lock.withLock { token } }

    /// The next token is the only one, and connections already sending stop.
    func expire() {
        let open = lock.withLock { () -> [NWConnection] in
            token += 1
            defer { connections = [] }
            return connections
        }
        open.forEach { $0.cancel() }
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.withLock { self.connections.append(connection) }
            connection.start(queue: self.queue)
            self.receive(on: connection, buffer: Data())
        }
        listener.start(queue: queue)
        for _ in 0..<100 {
            if let port = listener.port, port.rawValue != 0 { return URL(string: "http://127.0.0.1:\(port.rawValue)/long.wav")! }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw URLError(.cannotConnectToHost)
    }

    func stop() {
        listener.cancel()
        expire()
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, let data, error == nil else { return }
            let all = buffer + data
            guard let end = all.range(of: Data("\r\n\r\n".utf8)) else {
                if !done { self.receive(on: connection, buffer: all) }
                return
            }
            self.answer(String(decoding: all[..<end.lowerBound], as: UTF8.self), on: connection)
        }
    }

    private func answer(_ request: String, on connection: NWConnection) {
        guard request.contains("token=\(validToken) ") else {
            let refusal = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(refusal.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let total = Self.dataBytes + 44
        var from = 0, to = total - 1
        if let line = request.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("range: bytes=") }) {
            let bounds = line.dropFirst("range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
            from = Int(bounds[0]) ?? 0
            if bounds.count > 1, let last = Int(bounds[1]) { to = min(last, total - 1) }
        }
        let head = "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/wav\r\nAccept-Ranges: bytes\r\n"
            + "Content-Range: bytes \(from)-\(to)/\(total)\r\nContent-Length: \(to - from + 1)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
            if error == nil { self?.send(from: from, to: to, on: connection) }
        })
    }

    private func send(from: Int, to: Int, on connection: NWConnection) {
        guard from <= to else { return connection.cancel() }
        let count = min(65536, to - from + 1)
        var chunk = Data(count: count)
        if from < 44 {
            let header = Self.header
            for index in from..<min(44, from + count) { chunk[index - from] = header[index] }
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            if error == nil { self?.send(from: from + count, to: to, on: connection) }
        })
    }

    private static var header: Data {
        func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        var data = Data("RIFF".utf8)
        data += le(UInt32(dataBytes + 36))
        data += Data("WAVEfmt ".utf8)
        data += le(UInt32(16))
        data += le(UInt16(1))
        data += le(UInt16(1))
        data += le(UInt32(rate))
        data += le(UInt32(rate * 2))
        data += le(UInt16(2))
        data += le(UInt16(16))
        data += Data("data".utf8)
        data += le(UInt32(dataBytes))
        return data
    }
}
