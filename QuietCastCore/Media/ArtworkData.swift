import Foundation

/// Whether a blob of bytes is actually a picture.
///
/// **A 200 is not an image, and this app has already been bitten by that
/// twice.** Navidrome answers a `getCoverArt.view` it cannot satisfy with HTTP
/// 200 and a Subsonic error envelope — 185 bytes of JSON — and Audiobookshelf
/// will hand back an HTML error page from a reverse proxy in front of it. Both
/// look like a healthy transfer at the transport layer, and both would be
/// written to disk as an item's cover and then drawn as nothing for ever,
/// shadowing the remote URL that might one day have worked.
///
/// Sniffed from the magic numbers rather than decoded, so this lives in Core
/// and is testable without a simulator, a screen or UIKit. It answers "could
/// this be an image", not "does this decode" — a truncated JPEG passes here and
/// fails at the decoder, which is the right division: this exists to reject
/// *the wrong kind of thing*, and the decoder already rejects damage.
public enum ArtworkData {
    public static func looksLikeAnImage(_ data: Data) -> Bool {
        // Long enough for the longest prefix below plus the four-byte length
        // an ISO base media file puts in front of its brand.
        guard data.count >= 12 else { return false }
        let header = [UInt8](data.prefix(12))

        // JPEG
        if header[0] == 0xFF, header[1] == 0xD8, header[2] == 0xFF { return true }
        // PNG
        if header.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return true }
        // GIF87a / GIF89a
        if header.starts(with: Array("GIF8".utf8)) { return true }
        // BMP
        if header[0] == 0x42, header[1] == 0x4D { return true }
        // RIFF????WEBP
        if header.starts(with: Array("RIFF".utf8)),
           Array(header[8..<12]) == Array("WEBP".utf8) { return true }
        // ????ftyp — HEIC, HEIF and AVIF all arrive this way. The brand that
        // follows varies (`heic`, `heix`, `mif1`, `avif`), so the box type is
        // the discriminator worth matching.
        if Array(header[4..<8]) == Array("ftyp".utf8) { return true }
        // TIFF, either byte order.
        if header.starts(with: [0x49, 0x49, 0x2A, 0x00]) { return true }
        if header.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) { return true }

        return false
    }
}
