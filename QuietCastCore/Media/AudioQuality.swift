import Foundation

/// What a file actually is, in the terms someone deciding "is this the good rip
/// or the 128k one" cares about.
///
/// Every field is optional and every field is **what the server said**, never
/// what this app inferred about the stream it received. Navidrome can be
/// configured to transcode per player, in which case what reaches the device is
/// not this — but the question being answered is "what is in my library", which
/// is the source file. `MediaServer.streamRequest` asks for `.original` for
/// playback, so in practice the two agree unless the server owner has set up a
/// transcoding profile.
///
/// ## What is knowable, and what is not
///
/// Navidrome speaks **OpenSubsonic**, which adds `samplingRate`, `bitDepth` and
/// `channelCount` to the `Child` object alongside base Subsonic's `suffix`,
/// `contentType` and `bitRate`. Measured against the public demo server on
/// 2026-08-23 (`serverVersion 0.63.2`, `openSubsonic: true`): all six are
/// present on every song.
///
/// **There is no Atmos field, in Subsonic, OpenSubsonic or Audiobookshelf.**
/// Nothing in any of the three protocols describes spatial audio, a JOC
/// substream or an object bed. The only spatial-adjacent fact a server will
/// state is `channelCount`, so this type reports *surround* — which is true and
/// checkable — and never claims Atmos, which would be a guess dressed as a
/// badge.
public struct AudioQuality: Hashable, Codable, Sendable {
    /// Lowercased file extension as the server reported it — `"flac"`, `"mp3"`.
    public let format: String?
    /// MIME type, when given. Carries the only hint that separates ALAC from
    /// AAC on some servers, so it is kept rather than folded into `format`.
    public let contentType: String?
    public let bitRateKbps: Int?
    public let sampleRateHz: Int?
    public let bitDepth: Int?
    public let channelCount: Int?

    public init(
        format: String? = nil,
        contentType: String? = nil,
        bitRateKbps: Int? = nil,
        sampleRateHz: Int? = nil,
        bitDepth: Int? = nil,
        channelCount: Int? = nil
    ) {
        // Navidrome sends 0 for "not applicable" rather than omitting the key —
        // every MP3 on the demo server reports `bitDepth: 0`. Zero is not a
        // depth, a rate or a bitrate, so it is normalised to "unknown" here
        // instead of at each of the half-dozen places that read these.
        self.format = format?.lowercased().trimmingCharacters(in: .whitespaces).nilIfEmpty
        self.contentType = contentType?.lowercased().nilIfEmpty
        self.bitRateKbps = bitRateKbps.flatMap { $0 > 0 ? $0 : nil }
        self.sampleRateHz = sampleRateHz.flatMap { $0 > 0 ? $0 : nil }
        self.bitDepth = bitDepth.flatMap { $0 > 0 ? $0 : nil }
        self.channelCount = channelCount.flatMap { $0 > 0 ? $0 : nil }
    }

    /// Whether this device cannot play the file as it is, so a server that
    /// can convert it should be asked to.
    ///
    /// **An allowlist, measured** (pre-submission hardening C1): real files
    /// through a real `AVPlayer` on the iOS 26.0 and iOS 27 simulators,
    /// 2026-10-05. MP3, AAC and ALAC in MP4, FLAC, WAV, AIFF, CAF and Opus in
    /// Ogg played; Ogg Vorbis did not (-11800 on 27, -11849 on 26.0), and
    /// AVFoundation has no decoder at all for WMA, APE, WavPack, Musepack,
    /// DSD, TTA or Matroska. A server sends the original file unless asked
    /// otherwise, so a library of any of those played nothing. `.ogg` and
    /// `.oga` are almost always Vorbis and are converted unless the server
    /// says the stream is Opus. A format nobody named is left alone: the
    /// server knows its own file better than a guess does.
    public var needsConversionToPlay: Bool {
        guard let format else { return false }
        if format == "ogg" || format == "oga" {
            return contentType?.contains("opus") != true
        }
        return !Self.playableFormats.contains(format)
    }

    /// File extensions AVFoundation plays as they are. See
    /// `needsConversionToPlay`.
    static let playableFormats: Set<String> = [
        "mp3", "mp2", "aac", "adts", "m4a", "m4b", "mp4", "alac", "flac",
        "wav", "wave", "aif", "aiff", "aifc", "caf", "opus", "ac3", "eac3", "ec3", "amr", "3gp"
    ]

    /// Nothing worth showing. A quality with no format and no numbers is the
    /// same as no quality at all, and building one from an Audiobookshelf item
    /// that says nothing should not put an empty badge on screen.
    public var isEmpty: Bool {
        format == nil && contentType == nil && bitRateKbps == nil
            && sampleRateHz == nil && bitDepth == nil && channelCount == nil
    }

    // MARK: - Tier

    /// How good the file is, coarsely, and only as coarsely as the metadata can
    /// actually support.
    public enum Tier: String, Codable, Sendable, CaseIterable, Comparable {
        /// Re-encoded and information was thrown away: MP3, AAC, Opus, Vorbis.
        case lossy
        /// Bit-for-bit the CD, or its equivalent: FLAC, ALAC, WAV, AIFF.
        case lossless
        /// Lossless *and* beyond CD — 24-bit or better, or above 48 kHz. DSD
        /// counts by construction.
        case hiRes

        private var rank: Int {
            switch self {
            case .lossy: 0
            case .lossless: 1
            case .hiRes: 2
            }
        }

        public static func < (lhs: Tier, rhs: Tier) -> Bool { lhs.rank < rhs.rank }
    }

    /// Codecs that cannot be anything but lossless.
    private static let losslessFormats: Set<String> = [
        "flac", "wav", "wave", "aiff", "aif", "aifc", "alac",
        "ape", "wv", "wvpack", "tta", "shn", "dsf", "dff", "dsd"
    ]

    /// Codecs that cannot be anything but lossy.
    private static let lossyFormats: Set<String> = [
        "mp3", "mp2", "aac", "m4r", "ogg", "opus", "vorbis", "spx",
        "wma", "mpc", "ac3", "eac3", "amr", "ra", "aa", "aax"
    ]

    /// Containers that hold either kind. `.m4a` is the one that bites: ALAC and
    /// AAC share it, share `audio/mp4`, and — measured on the demo server — a
    /// **lossy** AAC `.m4a` reports `bitDepth: 16, samplingRate: 44100`, the
    /// same numbers a CD-quality ALAC would. Depth is a property of the
    /// container's declared sample size, not of whether the codec discarded
    /// anything, so it cannot be used to tell them apart.
    private static let ambiguousFormats: Set<String> = [
        "m4a", "m4b", "mp4", "mka", "oga", "webm"
    ]

    /// Formats that are lossless *and* above CD by definition.
    private static let dsdFormats: Set<String> = ["dsf", "dff", "dsd"]

    /// `nil` when the metadata does not support an answer — an `.m4a` with no
    /// bitrate could be either, and guessing is how a 256k AAC gets a
    /// "Lossless" badge.
    ///
    /// Not a stored property so that a `MediaEntry` decoded from a cache written
    /// by an older build classifies by today's rules rather than by whatever
    /// was written down then.
    public var tier: Tier? {
        guard let codec = normalisedFormat else { return nil }

        if Self.dsdFormats.contains(codec) { return .hiRes }
        if Self.losslessFormats.contains(codec) { return refinedLossless }
        if Self.lossyFormats.contains(codec) { return .lossy }
        guard Self.ambiguousFormats.contains(codec) else { return nil }

        // An explicit ALAC in the MIME type settles it without arithmetic.
        if contentType?.contains("alac") == true { return refinedLossless }
        guard let ratio = compressionRatio else { return nil }
        // A CD-rate stereo PCM stream is 1411 kbps. ALAC and FLAC land between
        // roughly 50% and 70% of that on real music; the highest-bitrate lossy
        // encodes anyone ships are ~320 kbps, or 23%. 40% sits in the empty
        // space between the two with room on both sides — the demo server's
        // 257 kbps AAC scores 0.18, well clear of it.
        return ratio >= 0.4 ? refinedLossless : .lossy
    }

    /// Lossless, promoted to hi-res when the numbers say so.
    ///
    /// Unknown depth and rate stay `.lossless` rather than being assumed
    /// 16/44.1 — a FLAC from a server that omits the OpenSubsonic fields is
    /// certainly lossless and merely *unproven* as hi-res.
    private var refinedLossless: Tier {
        if let bitDepth, bitDepth >= 24 { return .hiRes }
        if let sampleRateHz, sampleRateHz > 48_000 { return .hiRes }
        return .lossless
    }

    /// The codec name, preferring the extension and falling back to the MIME
    /// type's subtype for servers that omit `suffix`.
    private var normalisedFormat: String? {
        if let format { return format }
        guard let contentType, let subtype = contentType.split(separator: "/").last else { return nil }
        // `audio/x-flac` and `audio/vnd.wave` both appear in the wild.
        return String(subtype)
            .replacingOccurrences(of: "x-", with: "")
            .replacingOccurrences(of: "vnd.", with: "")
            .nilIfEmpty
    }

    /// Actual bitrate over what the same stream would cost uncompressed.
    /// `nil` unless every term is known — a ratio computed from an assumed
    /// depth would decide the ambiguous case on an assumption.
    private var compressionRatio: Double? {
        guard let bitRateKbps, let sampleRateHz, let bitDepth, let channelCount else { return nil }
        let uncompressed = Double(sampleRateHz) * Double(bitDepth) * Double(channelCount) / 1000
        guard uncompressed > 0 else { return nil }
        return Double(bitRateKbps) / uncompressed
    }

    // MARK: - Surround

    /// More than two channels. As close to "Atmos" as any of these servers can
    /// honestly get — see the type's note.
    public var isSurround: Bool { (channelCount ?? 2) > 2 }

    /// `"5.1"`, `"7.1"`, or `"6ch"` for a layout with no common name. `nil` for
    /// mono and stereo, which need no label.
    public var surroundLabel: String? {
        guard let channelCount, channelCount > 2 else { return nil }
        switch channelCount {
        case 3: return "2.1"
        case 6: return "5.1"
        case 8: return "7.1"
        default: return "\(channelCount)ch"
        }
    }

    // MARK: - Labels

    /// The short badge for a list row. `nil` for lossy and for unknown, which
    /// is deliberate: an absent badge is what makes a present one mean
    /// something.
    public var badgeLabel: String? {
        switch tier {
        case .hiRes:
            // **Spelled out, with units.** This used to read `"24/96"`, on the
            // reasoning that the bare ratio tells a collector more than the
            // word does and is narrower. Both halves are true and the
            // conclusion was still wrong: a ratio with no unit anywhere in the
            // row is unreadable to anyone who does not already know the
            // convention — "I have no idea what 24/48 means" was the report —
            // and it sat one row away from `"Lossless"`, so a single list
            // answered the same question in two vocabularies that cannot be
            // compared. Width is the price, and the row pays it: the badge is
            // fixed-size so the title truncates instead, and at accessibility
            // text sizes the badge is dropped from a row entirely.
            if let bitDepth, let sampleRateHz {
                return "\(bitDepth)-bit/\(Self.kilohertz(sampleRateHz)) kHz"
            }
            return "Hi-Res"
        case .lossless:
            return CoreStrings.text("Lossless")
        case .lossy, nil:
            return nil
        }
    }

    /// The wider badge for a header, where there is room for a word and the
    /// numbers belong to the album rather than to one file.
    public var summaryLabel: String? {
        switch tier {
        case .hiRes: "Hi-Res"
        case .lossless: "Lossless"
        case .lossy, nil: nil
        }
    }

    /// The full line for the player: `"FLAC · 24-bit/96 kHz"`, `"MP3 · 320 kbps"`.
    ///
    /// Shown for lossy files too. A badge is a recommendation and stays silent
    /// on ordinary files; this is the detail screen answering a direct question,
    /// where "MP3 · 128 kbps" is exactly what someone wants to find out.
    public var detailLine: String? {
        var parts: [String] = []
        if let name = displayFormat { parts.append(name) }

        var numbers: [String] = []
        if tier == .lossless || tier == .hiRes {
            if let bitDepth, let sampleRateHz {
                numbers.append("\(bitDepth)-bit/\(Self.kilohertz(sampleRateHz)) kHz")
            } else if let sampleRateHz {
                numbers.append("\(Self.kilohertz(sampleRateHz)) kHz")
            }
        } else if let bitRateKbps {
            numbers.append("\(bitRateKbps) kbps")
        }
        if let surroundLabel { numbers.append(surroundLabel) }
        parts.append(contentsOf: numbers)

        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// `"FLAC"`, `"MP3"`, `"AAC"` — the name a person would use, not the
    /// extension. `.m4a` is shown as what it turned out to be, because "M4A"
    /// answers nothing.
    public var displayFormat: String? {
        guard let codec = normalisedFormat else { return nil }
        if Self.ambiguousFormats.contains(codec) {
            switch tier {
            case .lossless, .hiRes: return "ALAC"
            case .lossy: return "AAC"
            case nil: return codec.uppercased()
            }
        }
        return codec.uppercased()
    }

    /// `44100` → `"44.1"`, `96000` → `"96"`.
    private static func kilohertz(_ hertz: Int) -> String {
        let value = Double(hertz) / 1000
        return value == value.rounded()
            ? String(Int(value))
            : String(format: "%.1f", value)
    }

    /// What VoiceOver says instead of reading `"24/96"` as a date.
    public var accessibilityLabel: String? {
        switch tier {
        case .hiRes:
            if let bitDepth, let sampleRateHz {
                return CoreStrings.text("High resolution, \(bitDepth) bit, \(Self.kilohertz(sampleRateHz)) kilohertz")
            }
            return CoreStrings.text("High resolution audio")
        case .lossless: return CoreStrings.text("Lossless audio")
        case .lossy, nil: return nil
        }
    }
}

extension AudioQuality {
    /// The tier to show for a collection: the **worst** of its parts.
    ///
    /// An album is only lossless if all of it is. Taking the best instead would
    /// badge a record "Hi-Res" on the strength of one bonus track, which is the
    /// opposite of useful to someone auditing what needs re-ripping.
    ///
    /// `nil` if any member's quality is unknown — a partially-paged album must
    /// not describe itself from the tracks that happen to have loaded.
    public static func collectionTier(of qualities: [AudioQuality?]) -> Tier? {
        guard !qualities.isEmpty else { return nil }
        var lowest: Tier = .hiRes
        for quality in qualities {
            guard let tier = quality?.tier else { return nil }
            lowest = min(lowest, tier)
        }
        return lowest
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

extension AudioQuality.Tier {
    /// A whole album's or playlist's badge: always the word, never numbers,
    /// since a bit depth belongs to a file rather than a record. Nothing for
    /// lossy: silence is the design, so a badge means something.
    ///
    /// "Hi-Res" is the industry's mark and is left as it is, in every
    /// language. "Lossless" is translated: iOS once handed both to `Text` as
    /// plain strings, so its album badge read English everywhere.
    public var collectionLabel: String? {
        switch self {
        case .hiRes: "Hi-Res"
        case .lossless: CoreStrings.text("Lossless")
        case .lossy: nil
        }
    }

    /// What a screen reader says for `collectionLabel`.
    public var collectionAccessibilityLabel: String? {
        switch self {
        case .hiRes: CoreStrings.text("High resolution audio")
        case .lossless: CoreStrings.text("Lossless audio")
        case .lossy: nil
        }
    }
}
