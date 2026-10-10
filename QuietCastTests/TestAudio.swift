import AVFoundation
import Foundation

/// Real, playable audio files for tests that put a real `AVPlayer` behind the
/// controller.
///
/// Shared because using unreachable `https://example.test/…` URLs is not a
/// neutral stand-in: `AVQueuePlayer` **discards an item it cannot load and
/// advances to the next one by itself**, which looks exactly like a track
/// boundary from the outside. Tests that only ever yielded for microseconds
/// never saw it; the moment one waited 30ms for real asynchronous work, the
/// whole album ran through in a burst with nothing playing. It also hid a
/// genuine fault in `PlaybackController.reconcileCurrentItem`, which used to
/// take that same signal for a clean boundary.
///
/// Anything exercising queue transitions should use these.
enum TestAudio {

    /// Writes `count` short silent WAVs and returns the directory plus the URLs.
    ///
    /// Written by hand rather than produced by `AVAssetWriter` so the fixture
    /// has no setup that can fail for reasons unrelated to what is being
    /// tested.
    static func makeFiles(count: Int, seconds: Double = 0.6) throws -> (directory: URL, urls: [URL]) {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "quietcast-audio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let urls = try (1...count).map { number -> URL in
            let url = directory.appending(path: "tr-\(number).wav")
            try writeSilentWAV(seconds: seconds, to: url)
            return url
        }
        return (directory, urls)
    }

    /// A playable 16-bit mono WAV of `seconds` of silence.
    static func writeSilentWAV(seconds: Double, to url: URL) throws {
        let sampleRate = 8_000
        let frames = Int(Double(sampleRate) * seconds)
        let dataBytes = frames * 2
        var wav = Data()

        func append32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { wav.append(contentsOf: $0) } }
        func append16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { wav.append(contentsOf: $0) } }

        wav.append(contentsOf: Array("RIFF".utf8))
        append32(36 + dataBytes)
        wav.append(contentsOf: Array("WAVEfmt ".utf8))
        append32(16)                       // PCM header size
        append16(1)                        // PCM
        append16(1)                        // mono
        append32(sampleRate)
        append32(sampleRate * 2)           // byte rate
        append16(2)                        // block align
        append16(16)                       // bits per sample
        wav.append(contentsOf: Array("data".utf8))
        append32(dataBytes)
        wav.append(Data(count: dataBytes))

        try wav.write(to: url)
    }

    /// A 16-bit mono WAV of a 440Hz tone.
    ///
    /// Silence is not interchangeable with it for `makeTruncatedM4A`: AAC
    /// compresses 20 seconds of silence to a few hundred bytes, so the header
    /// dwarfs the audio and cutting the file by a fixed fraction removes the
    /// whole payload rather than the tail of it. A tone gives the encoder
    /// something to spend bytes on.
    static func writeToneWAV(seconds: Double, to url: URL) throws {
        let sampleRate = 44_100
        let frames = Int(Double(sampleRate) * seconds)
        var samples = Data(capacity: frames * 2)
        for frame in 0..<frames {
            let value = Int16(12_000 * sin(2 * Double.pi * 440 * Double(frame) / Double(sampleRate)))
            withUnsafeBytes(of: value.littleEndian) { samples.append(contentsOf: $0) }
        }

        var wav = Data()
        func append32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { wav.append(contentsOf: $0) } }
        func append16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { wav.append(contentsOf: $0) } }

        wav.append(contentsOf: Array("RIFF".utf8))
        append32(36 + samples.count)
        wav.append(contentsOf: Array("WAVEfmt ".utf8))
        append32(16)
        append16(1)
        append16(1)
        append32(sampleRate)
        append32(sampleRate * 2)
        append16(2)
        append16(16)
        wav.append(contentsOf: Array("data".utf8))
        append32(samples.count)
        wav.append(samples)

        try wav.write(to: url)
    }

    /// An `.m4a` whose header still describes `seconds` of audio while only
    /// `keepingAudio` of that audio is present — what a download cut short
    /// leaves on disk.
    ///
    /// **The one fixture here that cannot be hand-written**, and the reason is
    /// the property being tested. WAV, AIFF and CAF all let AVFoundation derive
    /// the duration from the file's own size, so a truncated one honestly
    /// reports itself short and `AVQueuePlayer` ends it cleanly — measured,
    /// which is why the first attempt at this test passed against the unfixed
    /// code. Only a container that states its length separately from its
    /// payload reproduces the fault, so this encodes a real one and cuts into
    /// its `mdat`.
    ///
    /// `shouldOptimizeForNetworkUse` is what puts `moov` in front of `mdat`.
    /// Without it the header is at the *end* of the file and truncation
    /// destroys it, leaving a file that will not open at all — a different bug
    /// with a different fix.
    static func makeTruncatedM4A(
        seconds: Double,
        keepingAudio fraction: Double,
        in directory: URL,
        named name: String
    ) async throws -> URL {
        let source = directory.appending(path: "\(name)-source.wav")
        try writeToneWAV(seconds: seconds, to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        let whole = directory.appending(path: "\(name)-whole.m4a")
        try await encodeM4A(from: source, to: whole)
        defer { try? FileManager.default.removeItem(at: whole) }

        let truncated = directory.appending(path: "\(name).m4a")
        try truncate(try Data(contentsOf: whole), keeping: fraction).write(to: truncated)
        return truncated
    }

    /// A whole, playable `.m4a` — the healthy counterpart to the above.
    static func makeM4A(seconds: Double, in directory: URL, named name: String) async throws -> URL {
        let source = directory.appending(path: "\(name)-source.wav")
        try writeToneWAV(seconds: seconds, to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        let output = directory.appending(path: "\(name).m4a")
        try await encodeM4A(from: source, to: output)
        return output
    }

    private static func encodeM4A(from source: URL, to output: URL) async throws {
        guard let export = AVAssetExportSession(
            asset: AVURLAsset(url: source),
            presetName: AVAssetExportPresetAppleM4A
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        export.shouldOptimizeForNetworkUse = true
        try await export.export(to: output, as: .m4a)
    }

    /// Keeps every byte up to `mdat`, then `fraction` of the audio after it.
    private static func truncate(_ data: Data, keeping fraction: Double) -> Data {
        let marker = Array("mdat".utf8)
        var payload: Int?
        for index in 0..<max(0, data.count - marker.count) where Array(data[index..<index + marker.count]) == marker {
            payload = index + marker.count
            break
        }
        // No `mdat` means the layout is not what this assumed, and cutting by a
        // flat fraction would silently make a different fixture. Better to hand
        // back the whole file and let the test fail loudly.
        guard let payload else { return data }
        return data.prefix(payload + Int(Double(data.count - payload) * fraction))
    }
}
