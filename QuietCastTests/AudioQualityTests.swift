import Foundation
import Testing
@testable import QuietCastCore

/// The numbers in these tests are **measured**, not invented.
///
/// Every "real server" case below was read off the public Navidrome demo
/// (`demo.navidrome.org`, 0.63.2, `openSubsonic: true`) on 2026-08-23 by asking
/// `getRandomSongs.view` for 300 songs and tabulating
/// `(suffix, bitDepth, samplingRate, channelCount, bitRate)`. That sample is
/// where the AAC-reports-16-bit trap came from — it was not predicted from the
/// spec, it was found in the data, and an implementation keying on `bitDepth`
/// would have badged 8 of those 300 songs "Lossless" while they were 257 kbps
/// AAC.
@Suite("Audio quality classification")
struct AudioQualityTests {

    // MARK: - The trap

    @Test("A lossy AAC .m4a reporting 16-bit/44.1 is not lossless")
    func aacInMP4IsNotLossless() {
        // Verbatim from the demo server: 8 songs matched this exact row.
        let aac = AudioQuality(
            format: "m4a",
            contentType: "audio/mp4",
            bitRateKbps: 257,
            sampleRateHz: 44100,
            bitDepth: 16,
            channelCount: 2
        )
        #expect(aac.tier == .lossy)
        #expect(aac.badgeLabel == nil)
        #expect(aac.displayFormat == "AAC")
    }

    @Test("ALAC in the same container, with the same depth and rate, is lossless")
    func alacInMP4IsLossless() {
        // Same container, same 16/44.1/2 — only the bitrate separates them, and
        // that is the whole point. 940 kbps is a typical ALAC rate for CD audio.
        let alac = AudioQuality(
            format: "m4a",
            contentType: "audio/mp4",
            bitRateKbps: 940,
            sampleRateHz: 44100,
            bitDepth: 16,
            channelCount: 2
        )
        #expect(alac.tier == .lossless)
        #expect(alac.badgeLabel == "Lossless")
        #expect(alac.displayFormat == "ALAC")
    }

    @Test("An ambiguous container with no bitrate gets no badge rather than a guess")
    func ambiguousWithoutBitrateIsUnknown() {
        let unknown = AudioQuality(format: "m4a", contentType: "audio/mp4", bitDepth: 16)
        #expect(unknown.tier == nil)
        #expect(unknown.badgeLabel == nil)
    }

    @Test("An explicit ALAC MIME type settles it without arithmetic")
    func alacMIMETypeIsEnough() {
        let alac = AudioQuality(format: "m4a", contentType: "audio/alac")
        #expect(alac.tier == .lossless)
    }

    // MARK: - Codec

    @Test("Lossless codecs are lossless whatever the numbers say")
    func losslessCodecs() {
        for format in ["flac", "wav", "aiff", "alac", "ape", "wv"] {
            let quality = AudioQuality(format: format, bitRateKbps: 900, sampleRateHz: 44100, bitDepth: 16, channelCount: 2)
            #expect(quality.tier == .lossless, "\(format) should be lossless")
        }
    }

    @Test("Lossy codecs are lossy whatever the numbers say")
    func lossyCodecs() {
        // Every MP3 on the demo server reports `bitDepth: 0`; the 320s here are
        // the most common row in that sample, 93 of 300.
        for format in ["mp3", "aac", "ogg", "opus", "wma"] {
            let quality = AudioQuality(format: format, bitRateKbps: 320, sampleRateHz: 44100, bitDepth: 0, channelCount: 2)
            #expect(quality.tier == .lossy, "\(format) should be lossy")
            #expect(quality.badgeLabel == nil)
        }
    }

    @Test("An unrecognised format gets no badge")
    func unknownCodec() {
        #expect(AudioQuality(format: "xyz", bitRateKbps: 1000).tier == nil)
        #expect(AudioQuality().tier == nil)
        #expect(AudioQuality().isEmpty)
    }

    @Test("The MIME type stands in when the server omits the suffix")
    func contentTypeFallback() {
        #expect(AudioQuality(contentType: "audio/flac").tier == .lossless)
        #expect(AudioQuality(contentType: "audio/x-flac").tier == .lossless)
        #expect(AudioQuality(contentType: "audio/mpeg").tier == nil, "audio/mpeg's subtype is not a codec name")
    }

    // MARK: - Hi-res

    @Test("24-bit or above 48 kHz promotes lossless to hi-res")
    func hiResPromotion() {
        #expect(AudioQuality(format: "flac", sampleRateHz: 96000, bitDepth: 24).tier == .hiRes)
        #expect(AudioQuality(format: "flac", sampleRateHz: 44100, bitDepth: 24).tier == .hiRes)
        #expect(AudioQuality(format: "flac", sampleRateHz: 88200, bitDepth: 16).tier == .hiRes)
        #expect(AudioQuality(format: "flac", sampleRateHz: 48000, bitDepth: 16).tier == .lossless)
        #expect(AudioQuality(format: "dsf").tier == .hiRes)
    }

    @Test("A lossy file is never promoted, however high its rate")
    func lossyIsNeverHiRes() {
        // 48 kHz MP3 is real — 15 of the 300 demo songs were 320 kbps at 48 kHz.
        #expect(AudioQuality(format: "mp3", bitRateKbps: 320, sampleRateHz: 96000, bitDepth: 24).tier == .lossy)
    }

    @Test("Unknown depth and rate leave a FLAC lossless rather than assuming either way")
    func unprovenHiRes() {
        // A plain Subsonic server sends no OpenSubsonic fields at all. The file
        // is certainly lossless and merely unproven as hi-res.
        #expect(AudioQuality(format: "flac").tier == .lossless)
    }

    @Test("Navidrome's zeroes mean unknown, not zero")
    func zeroIsNormalisedToUnknown() {
        // Every MP3 on the demo server sends `bitDepth: 0`. Treated literally
        // that is a 0-bit file, and the compression ratio it produces is
        // division by zero.
        let quality = AudioQuality(format: "flac", bitRateKbps: 0, sampleRateHz: 0, bitDepth: 0, channelCount: 0)
        #expect(quality.bitDepth == nil)
        #expect(quality.sampleRateHz == nil)
        #expect(quality.channelCount == nil)
        #expect(quality.bitRateKbps == nil)
        #expect(quality.tier == .lossless, "the codec still says lossless")
        #expect(!quality.isSurround, "a 0 channel count must not read as multichannel")
    }

    // MARK: - Labels

    @Test("Hi-res carries its numbers with their units, lossless carries the word")
    func badgeLabels() {
        // Units, not a bare ratio. "24/48" was reported as unreadable by
        // someone who did not already know the convention, and it sat one row
        // away from "Lossless" — two vocabularies for one question.
        #expect(AudioQuality(format: "flac", sampleRateHz: 96000, bitDepth: 24).badgeLabel == "24-bit/96 kHz")
        #expect(AudioQuality(format: "flac", sampleRateHz: 88200, bitDepth: 24).badgeLabel == "24-bit/88.2 kHz")
        #expect(AudioQuality(format: "flac", sampleRateHz: 44100, bitDepth: 16).badgeLabel == "Lossless")
        // The header still gets the word: a bit depth belongs to a file, not to
        // a record.
        #expect(AudioQuality(format: "flac", sampleRateHz: 96000, bitDepth: 24).summaryLabel == "Hi-Res")
    }

    @Test("Hi-res with no numbers to show falls back to the word, not to nothing")
    func badgeLabelWithoutNumbers() {
        // DSD is hi-res by codec alone, so it reaches this label with no depth
        // and no rate. A blank badge would be worse than no badge.
        #expect(AudioQuality(format: "dsf").badgeLabel == "Hi-Res")
    }

    @Test("The detail line spells out lossless in bits and lossy in kbps")
    func detailLines() {
        #expect(
            AudioQuality(format: "flac", bitRateKbps: 2304, sampleRateHz: 96000, bitDepth: 24, channelCount: 2)
                .detailLine == "FLAC · 24-bit/96 kHz"
        )
        #expect(
            AudioQuality(format: "mp3", bitRateKbps: 320, sampleRateHz: 44100, bitDepth: 0, channelCount: 2)
                .detailLine == "MP3 · 320 kbps"
        )
        #expect(AudioQuality(format: "flac").detailLine == "FLAC")
    }

    @Test("VoiceOver gets words, not a ratio it would read as a date")
    func spokenLabels() {
        // **The numbers and the absence of the ratio, not the exact sentence.**
        // These labels are localised, so spelling the English out asserts the
        // simulator's language rather than the behaviour — which is that "24/96"
        // is spoken as words, because VoiceOver reads a slash as a date.
        let hiRes = AudioQuality(format: "flac", sampleRateHz: 96000, bitDepth: 24).accessibilityLabel
        #expect(hiRes?.contains("24") == true)
        #expect(hiRes?.contains("96") == true)
        #expect(hiRes?.contains("/") == false, "a slash is what VoiceOver reads as a date")

        #expect(AudioQuality(format: "flac").accessibilityLabel?.isEmpty == false)
        // An ordinary compressed file gets no spoken label at all — the thing
        // this asserts is the nil, which no language changes.
        #expect(AudioQuality(format: "mp3", bitRateKbps: 320).accessibilityLabel == nil)
    }

    // MARK: - Surround

    @Test("More than two channels is surround, named by its layout")
    func surround() {
        #expect(AudioQuality(format: "flac", channelCount: 6).surroundLabel == "5.1")
        #expect(AudioQuality(format: "flac", channelCount: 8).surroundLabel == "7.1")
        #expect(AudioQuality(format: "flac", channelCount: 5).surroundLabel == "5ch")
        #expect(AudioQuality(format: "flac", channelCount: 2).surroundLabel == nil)
        #expect(AudioQuality(format: "flac", channelCount: 1).surroundLabel == nil)
        #expect(!AudioQuality(format: "flac").isSurround, "unknown channels must not read as surround")
    }

    // MARK: - Collections

    @Test("An album is only as good as its worst track")
    func collectionTakesTheMinimum() {
        let hiRes = AudioQuality(format: "flac", sampleRateHz: 96000, bitDepth: 24)
        let lossless = AudioQuality(format: "flac", sampleRateHz: 44100, bitDepth: 16)
        let lossy = AudioQuality(format: "mp3", bitRateKbps: 320)

        #expect(AudioQuality.collectionTier(of: [hiRes, hiRes]) == .hiRes)
        #expect(AudioQuality.collectionTier(of: [hiRes, lossless]) == .lossless)
        #expect(AudioQuality.collectionTier(of: [hiRes, lossy]) == .lossy)
    }

    @Test("One unknown track withholds the whole album's answer")
    func collectionWithUnknownIsUnknown() {
        let flac = AudioQuality(format: "flac")
        #expect(AudioQuality.collectionTier(of: [flac, nil]) == nil)
        #expect(AudioQuality.collectionTier(of: []) == nil)
    }

    // MARK: - Decoding

    @Test("OpenSubsonic fields reach the entry, and their absence is not a failure")
    func decodesFromSubsonic() throws {
        // Shaped exactly like the demo server's `getRandomSongs` rows, including
        // the `bitDepth: 0` it sends for MP3.
        let json = """
        {"subsonic-response":{"status":"ok","version":"1.16.1","album":{"id":"al-1","name":"Test","song":[
          {"id":"s-1","title":"Lossy","suffix":"mp3","contentType":"audio/mpeg","bitRate":320,
           "samplingRate":44100,"bitDepth":0,"channelCount":2},
          {"id":"s-2","title":"Hi-res","suffix":"flac","contentType":"audio/flac","bitRate":2304,
           "samplingRate":96000,"bitDepth":24,"channelCount":2},
          {"id":"s-3","title":"Old server"}
        ]}}}
        """
        let response = try JSONDecoder().decode(SubsonicAlbumResponse.self, from: Data(json.utf8))
        let songs = response.album.song

        #expect(songs[0].quality?.tier == .lossy)
        #expect(songs[1].quality?.tier == .hiRes)
        #expect(songs[1].quality?.badgeLabel == "24-bit/96 kHz")
        // A plain Subsonic server that sends none of these must decode, not throw.
        #expect(songs[2].quality == nil)
    }

    @Test("A manifest written before quality existed still decodes")
    func manifestBackCompatibility() throws {
        // The key is *stripped* rather than written as null, because a
        // hand-written JSON literal would only prove that whatever shape this
        // test invented decodes — and the shape that matters is the one already
        // on disk. A throw here loses the whole file and orphans its audio.
        let manifest = DownloadManifest(
            id: MediaID(serverID: UUID(), kind: .music, remoteID: "t-1"),
            title: "Old",
            parts: [DownloadPart(index: 0, startOffset: 0, duration: 180, fileName: "part-0.mp3")],
            sourceQuality: AudioQuality(format: "flac")
        )
        let encoded = try JSONEncoder().encode(manifest)
        var fields = try #require(
            try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        #expect(fields["sourceQuality"] != nil, "the field must be encoded at all")
        fields.removeValue(forKey: "sourceQuality")

        let stripped = try JSONSerialization.data(withJSONObject: fields)
        let decoded = try JSONDecoder().decode(DownloadManifest.self, from: stripped)

        #expect(decoded.sourceQuality == nil)
        #expect(decoded.offlineQuality == nil)
        #expect(decoded.title == "Old", "everything else must survive")
    }

    @Test("A re-encoded download is not described by the original's quality")
    func transcodedDownloadReportsNothing() {
        let flac = AudioQuality(format: "flac", sampleRateHz: 96000, bitDepth: 24)
        let parts = [DownloadPart(index: 0, startOffset: 0, duration: 180, fileName: "part-0.mp3")]
        let id = MediaID(serverID: UUID(), kind: .music, remoteID: "t-1")

        let original = DownloadManifest(id: id, title: "T", parts: parts, quality: .original, sourceQuality: flac)
        #expect(original.offlineQuality?.tier == .hiRes)

        // The file on this device is a 192 kbps MP3 however good the FLAC
        // upstream is. Badging it "Hi-Res" would describe a file that is not
        // the one about to play.
        let transcoded = DownloadManifest(id: id, title: "T", parts: parts, quality: .standard, sourceQuality: flac)
        #expect(transcoded.offlineQuality == nil)
    }
}
