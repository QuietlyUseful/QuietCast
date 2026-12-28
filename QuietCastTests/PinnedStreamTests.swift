import AVFoundation
import Foundation
import Testing
@testable import QuietCastCore

/// Streaming from a server whose self-signed certificate the listener pinned
/// (pre-submission hardening S1).
///
/// AVFoundation's own loader never asks the app about a certificate, so a
/// pinned server browsed and drew its covers and would not play a note.
/// These play real audio from a real TLS server through the real player.
@Suite("Streaming from a pinned server", .serialized)
struct PinnedStreamTests {

    @Test("AVFoundation's own loader refuses a pinned server's stream")
    @MainActor
    func plainItemFailsOnSelfSigned() async throws {
        let audio = try Self.toneWAV()
        let server = try LocalTLSServer(identity: .first, handler: LocalTLSServer.file(audio, contentType: "audio/wav"))
        let port = try await server.start()
        defer { server.stop() }

        // What `PlaybackController` built for every stream before.
        let item = AVPlayerItem(url: URL(string: "https://127.0.0.1:\(port)/rest/stream.view?id=1")!)
        let player = AVPlayer(playerItem: item)
        player.volume = 0
        player.play()
        let status = await Self.settle(item)
        player.pause()
        #expect(status == .failed, "documents why the loader exists: the pin is never consulted")
    }

    @Test("A pinned server's stream plays through the pinned loader, seeking included")
    @MainActor
    func pinnedStreamPlays() async throws {
        let audio = try Self.toneWAV()
        let server = try LocalTLSServer(identity: .first, handler: LocalTLSServer.file(audio, contentType: "audio/wav"))
        let port = try await server.start()
        defer { server.stop() }
        let fingerprint = try LocalTLSServer.Identity.first.fingerprint()
        let transport = PinnedStreamTransport(pin: { $0.port == Int(port) ? fingerprint : nil })
        defer { transport.invalidate() }

        let source = URL(string: "https://127.0.0.1:\(port)/rest/stream.view?id=1&u=jacob&t=secret&s=salt")!
        let asset = PinnedStreamAsset(source: source, transport: transport)
        #expect(asset.url.scheme == PinnedStream.scheme)
        #expect(!CredentialRedaction.carriesCredentials(asset.url), "the player is never handed the signed URL")

        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.volume = 0
        player.play()
        #expect(await Self.settle(item) == .readyToPlay)
        #expect(abs(item.duration.seconds - 3) < 0.1)

        // Time moves: bytes are arriving, not just headers.
        try await Self.waitFor { player.currentTime().seconds > 0.3 }
        #expect(player.currentTime().seconds > 0.3)

        // A seek asks for a range from the middle of the file.
        await player.seek(to: CMTime(seconds: 2, preferredTimescale: 600))
        try await Self.waitFor { player.currentTime().seconds >= 2 }
        player.pause()
        #expect(player.currentTime().seconds >= 2)
        #expect(server.requests.contains { $0.header("Range")?.hasPrefix("bytes=") == true })
    }

    /// 1.4, F12 (§3.115). The server here is the gateway: it gives the file
    /// only to a request carrying the token, as Cloudflare Access does.
    @Test("A stream behind a gateway plays, every range carrying the listener's headers")
    @MainActor
    func gatedStreamPlays() async throws {
        let audio = try Self.toneWAV()
        let file = LocalTLSServer.file(audio, contentType: "audio/wav")
        let server = try LocalTLSServer(identity: .first, handler: { request in
            request.header("CF-Access-Client-Secret") == "s3cret" ? file(request) : .json("{}", status: 403)
        })
        let port = try await server.start()
        defer { server.stop() }
        let fingerprint = try LocalTLSServer.Identity.first.fingerprint()
        let transport = PinnedStreamTransport(pin: { $0.port == Int(port) ? fingerprint : nil })
        defer { transport.invalidate() }
        let base = URL(string: "https://127.0.0.1:\(port)")!
        let source = base.appending(path: "api/items/1/file/0.wav")

        // Without them: refused, so the test below is not passing on a
        // server that gives the file to anyone.
        let refused = AVPlayerItem(asset: PinnedStreamAsset(source: source, transport: transport))
        let stranger = AVPlayer(playerItem: refused)
        stranger.volume = 0
        stranger.play()
        #expect(await Self.settle(refused) == .failed)
        stranger.pause()

        RequestHeaders.shared.set([RequestHeader(name: "CF-Access-Client-Secret", value: "s3cret")], for: base)
        defer { RequestHeaders.shared.set([], for: base) }
        let before = server.requests.count
        let item = AVPlayerItem(asset: PinnedStreamAsset(source: source, transport: transport))
        let player = AVPlayer(playerItem: item)
        player.volume = 0
        player.play()
        #expect(await Self.settle(item) == .readyToPlay)
        try await Self.waitFor { player.currentTime().seconds > 0.3 }
        player.pause()
        #expect(player.currentTime().seconds > 0.3)

        let asked = server.requests.dropFirst(before)
        #expect(!asked.isEmpty)
        #expect(asked.allSatisfy { $0.header("CF-Access-Client-Secret") == "s3cret" })
    }

    /// The launch purge runs off the main thread since 1.4 (FI4). A stream
    /// played by AVFoundation's own networking reads the system's cookie
    /// jar, so its asset is not made until the purge has finished; a file on
    /// the device reads nothing and does not wait.
    @Test("A stream's asset is not made before the launch purge has finished; a file's is")
    @MainActor
    func aStreamWaitsForThePurge() async throws {
        let gate = LegacyHTTPState.OnceGate()
        let purging = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        // The purge, held open on a thread of its own.
        Thread.detachNewThread {
            gate.run {
                purging.signal()
                release.wait()
            }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                purging.wait()
                continuation.resume()
            }
        }

        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() { lock.withLock { value = true } }
            var isSet: Bool { lock.withLock { value } }
        }
        let made = Flag()
        let pins = PinnedHosts()
        let stream = URL(string: "https://music.example.test/rest/stream.view?id=1")!
        Thread.detachNewThread {
            _ = PinnedStream.playerItem(for: stream, pins: pins, purged: { gate.run {} })
            made.set()
        }

        // A file never comes this way, purge or no purge.
        let file = URL(fileURLWithPath: "/tmp/track.flac")
        let fileItem = PinnedStream.playerItem(for: file, pins: pins, purged: {
            Issue.record("a file on the device waited for the purge")
        })
        #expect(fileItem.asset is AVURLAsset)

        try await Task.sleep(for: .milliseconds(300))
        #expect(!made.isSet, "a remote asset was made while the purge was still running")

        release.signal()
        for _ in 0..<100 where !made.isSet { try await Task.sleep(for: .milliseconds(20)) }
        #expect(made.isSet, "and it is made once the purge has finished")

        // After that it is a lock and a flag: the work is not run again.
        var ranAgain = false
        gate.run { ranAgain = true }
        #expect(!ranAgain)
    }

    @Test("Only a pinned server's streams go through the loader")
    @MainActor
    func onlyPinnedStreamsUseTheLoader() {
        let pins = PinnedHosts()
        pins.update([PinScope(host: "music.example.test", port: 443): "AA:BB"])

        #expect(PinnedStream.needsLoader(URL(string: "https://music.example.test/rest/stream.view")!, pins: pins))
        #expect(!PinnedStream.needsLoader(URL(string: "https://music.example.test:4533/rest/stream.view")!, pins: pins))
        #expect(!PinnedStream.needsLoader(URL(string: "https://other.example.test/rest/stream.view")!, pins: pins))
        #expect(!PinnedStream.needsLoader(URL(string: "http://music.example.test/rest/stream.view")!, pins: pins))
        #expect(!PinnedStream.needsLoader(URL(fileURLWithPath: "/tmp/track.flac"), pins: pins))
        #expect(!(PinnedStream.playerItem(for: URL(string: "https://other.example.test/a.mp3")!, pins: pins).asset is PinnedStreamAsset))
        #expect(PinnedStream.playerItem(for: URL(string: "https://music.example.test/a.mp3")!, pins: pins).asset is PinnedStreamAsset)
    }

    // MARK: - Helpers

    private static func toneWAV() throws -> Data {
        let url = URL.temporaryDirectory.appending(path: "qc-tone-\(UUID().uuidString).wav")
        try TestAudio.writeToneWAV(seconds: 3, to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try Data(contentsOf: url)
    }

    /// The item's status once it stops being `.unknown`, or `.unknown` after ten seconds.
    @MainActor
    private static func settle(_ item: AVPlayerItem) async -> AVPlayerItem.Status {
        for _ in 0..<200 where item.status == .unknown {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return item.status
    }

    @MainActor
    private static func waitFor(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
