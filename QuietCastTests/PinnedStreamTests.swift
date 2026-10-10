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
