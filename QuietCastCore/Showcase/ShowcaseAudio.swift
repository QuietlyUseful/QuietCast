#if DEBUG
import Foundation

/// Something for the showcase library to play: silence of the right length.
///
/// A real file through the real player, because the player's screens are
/// drawn from what `AVQueuePlayer` reports, and an unreachable URL is not a
/// neutral stand-in for one (CLAUDE.md, the standing warning). Written by
/// hand as PCM so there is nothing to encode and nothing that can fail for a
/// reason unrelated to taking a photograph.
///
/// One file per length, shared by every item of that length, and written on
/// first use: a tour plays a handful of things, not the library.
enum ShowcaseAudio {

    /// Low enough that an hour is a few megabytes, high enough to be an
    /// ordinary WAV as far as AVFoundation is concerned.
    #if os(Android)
    /// Android's `AudioTrack` plays nothing below 4 kHz: ExoPlayer stopped on
    /// an `IllegalStateException` for every showcase track at 2 kHz (found by
    /// `qa tour`, 2026-10-17). Four times the file, still under 10 MB.
    private static let sampleRate = 8_000
    #else
    private static let sampleRate = 2_000
    #endif

    /// No single file is longer than this, whatever the item claims. A
    /// chapter of an hour is photographed in its first minute.
    private static let longestFile: TimeInterval = 20 * 60

    private static let directory: URL = {
        let url = FileManager.default.temporaryDirectory.appending(path: "quietcast-showcase-audio", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// A silent file of about `seconds`, capped at `longestFile`.
    static func url(seconds: TimeInterval) -> URL {
        let length = Int(min(max(seconds, 1), longestFile).rounded())
        let url = directory.appending(path: "silence-\(length)-\(sampleRate).wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try? wav(seconds: length).write(to: url, options: .atomic)
        return url
    }

    /// 8-bit mono PCM. The unsigned midpoint, 128, is silence.
    static func wav(seconds: Int) -> Data {
        let dataBytes = seconds * sampleRate
        var wav = Data(capacity: 44 + dataBytes)

        func append32(_ value: Int) {
            withUnsafeBytes(of: UInt32(value).littleEndian) { wav.append(contentsOf: $0) }
        }
        func append16(_ value: Int) {
            withUnsafeBytes(of: UInt16(value).littleEndian) { wav.append(contentsOf: $0) }
        }

        wav.append(contentsOf: Array("RIFF".utf8))
        append32(36 + dataBytes)
        wav.append(contentsOf: Array("WAVEfmt ".utf8))
        append32(16)            // PCM header size
        append16(1)             // PCM
        append16(1)             // mono
        append32(sampleRate)
        append32(sampleRate)    // byte rate: one byte a frame
        append16(1)             // block align
        append16(8)             // bits per sample
        wav.append(contentsOf: Array("data".utf8))
        append32(dataBytes)
        wav.append(Data(repeating: 128, count: dataBytes))
        return wav
    }
}
#endif
