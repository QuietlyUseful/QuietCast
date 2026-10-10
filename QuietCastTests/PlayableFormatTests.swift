import Foundation
import Testing
@testable import QuietCastCore

/// Formats this device cannot play are asked for as something it can
/// (pre-submission hardening C1).
///
/// Measured on the iOS 26.0 and iOS 27 simulators with real files through a
/// real `AVPlayer` (2026-10-05): MP3, AAC and ALAC in MP4, FLAC, WAV, CAF and
/// Opus in Ogg played; Ogg Vorbis did not. AVFoundation has no decoder for
/// WMA, APE, WavPack, Musepack, DSD, TTA or Matroska at all. Navidrome sends
/// the original unless asked for a format, so those libraries played nothing.
@Suite("Formats the phone cannot play")
@MainActor
struct PlayableFormatTests {

    // MARK: - The rule

    @Test("What plays as it is, and what has to be converted")
    func rule() {
        for format in ["mp3", "flac", "m4a", "m4b", "aac", "alac", "wav", "aiff", "caf", "opus"] {
            #expect(!AudioQuality(format: format).needsConversionToPlay, "\(format) plays")
        }
        for format in ["ogg", "oga", "ape", "wv", "mpc", "dsf", "dff", "wma", "tta", "mka", "webm"] {
            #expect(AudioQuality(format: format).needsConversionToPlay, "\(format) does not")
        }
        #expect(!AudioQuality(format: "ogg", contentType: "audio/ogg; codecs=opus").needsConversionToPlay, "Opus in Ogg plays")
        #expect(!AudioQuality(format: nil, contentType: "audio/x-ape").needsConversionToPlay, "a format nobody named is left to the server")
    }

    // MARK: - Streaming

    private func navidrome() -> NavidromeServer {
        NavidromeServer(
            descriptor: ServerDescriptor(kind: .navidrome, displayName: "Music", baseURL: URL(string: "https://music.example.test")!, username: "jacob"),
            credential: .password("secret")
        )
    }

    private func entry(format: String) -> MediaEntry {
        MediaEntry(
            id: MediaID(serverID: UUID(), kind: .music, remoteID: "song-1"),
            role: .track,
            title: "Track",
            duration: 240,
            quality: AudioQuality(format: format)
        )
    }

    private func query(of item: PlaybackItem) -> [String: String] {
        let url = item.timeline.part(at: 0)?.source.url
        let items = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }

    @Test("A track this device cannot play is streamed as an MP3, with a length to seek in")
    func undecodableIsConverted() async throws {
        let item = try await navidrome().playbackItem(for: entry(format: "ape"))
        let query = query(of: item)
        #expect(query["format"] == "mp3")
        #expect(query["maxBitRate"] == "320")
        #expect(query["estimateContentLength"] == "true")
    }

    @Test("A track this device plays is streamed as it is")
    func playableIsLeftAlone() async throws {
        for format in ["flac", "opus", "mp3"] {
            let query = query(of: try await navidrome().playbackItem(for: entry(format: format)))
            #expect(query["format"] == nil, "\(format)")
            #expect(query["estimateContentLength"] == nil, "\(format)")
        }
    }

    // MARK: - Downloading

    @Test("An Original download of a file this device cannot play is fetched as the playable MP3")
    func downloadQualityRule() {
        let ape = AudioQuality(format: "ape")
        #expect(DownloadManager.downloadQuality(.original, source: ape, serverConverts: true) == .playable)
        #expect(DownloadManager.downloadQuality(.original, source: AudioQuality(format: "flac"), serverConverts: true) == .original)
        #expect(DownloadManager.downloadQuality(.original, source: ape, serverConverts: false) == .original, "a server that cannot convert is not asked to")
        #expect(DownloadManager.downloadQuality(.standard, source: ape, serverConverts: true) == .standard, "a chosen quality already converts")
    }

    /// Records the quality each download asked for.
    private actor RecordingServer: MediaServer {
        nonisolated let descriptor = ServerDescriptor(
            kind: .navidrome, displayName: "Music", baseURL: URL(string: "https://music.example.test")!, username: "jacob"
        )
        private(set) var asked: [StreamQuality] = []

        var capabilities: ServerCapabilities { get async { .navidrome() } }
        var persistableCredential: ServerCredential { get async throws { .password("x") } }
        func authenticate() async throws {}
        func libraries() async throws -> [RemoteLibrary] { [] }
        func browse(_ request: BrowseRequest) async throws -> BrowsePage { .empty }
        func search(_ query: String, scope: SearchScope) async throws -> SearchResults { .empty }
        func playbackItem(for id: MediaID) async throws -> PlaybackItem {
            PlaybackItem(id: id, title: "Track", timeline: .single(duration: 60, source: .remote(descriptor.baseURL)))
        }
        func streamRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            URLRequest(url: descriptor.baseURL)
        }
        func downloadRequest(for id: MediaID, part: Int, quality: StreamQuality) async throws -> URLRequest {
            asked.append(quality)
            throw ServerError.notAuthenticated
        }
        func artworkURL(for id: MediaID, size: Int) async throws -> URL { descriptor.baseURL }
        func fetchProgress(since: Date?) async throws -> [RemoteProgress] { [] }
        func pushProgress(_ progress: [LocalProgress]) async throws {}
        func setFavourite(_ id: MediaID, favourite: Bool) async throws {}
    }

    @Test("Downloading an APE track asks the server for the MP3, and the record says so")
    func downloadAsksForThePlayableFile() async {
        let root = URL.temporaryDirectory.appending(path: "qc-formats-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = DownloadManager(
            store: DownloadStore(rootDirectory: root),
            sessionIdentifier: "quietcast.tests.formats.\(UUID().uuidString)"
        )
        let server = RecordingServer()
        manager.attach(servers: [.music: server])
        let item = PlaybackItem(
            id: MediaID(serverID: server.descriptor.id, kind: .music, remoteID: "song-ape"),
            title: "Track",
            timeline: .single(duration: 60, source: .remote(URL(string: "https://music.example.test/rest/stream.view?id=song-ape")!)),
            quality: AudioQuality(format: "ape", bitDepth: 24)
        )

        await manager.download(item)

        #expect(await server.asked == [.playable])
        #expect(manager.manifest(for: item.id)?.quality == .playable)
        #expect(manager.manifest(for: item.id)?.offlineQuality == nil, "the copy is an MP3, so it must not be badged as the APE")
    }
}
