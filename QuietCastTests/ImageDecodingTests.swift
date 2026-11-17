import Foundation
import Testing
@testable import QuietCastCore

/// The image decoding port (docs/android/shared-code.md §3): the same images
/// through ImageIO on iOS and `AImageDecoder` on the Android emulator, held
/// to one contract. A wrong answer here is a cover drawn sideways, a palette
/// read from the wrong colours, or a pixel bomb decoded whole (HS7).
@Suite("The image decoding port")
struct ImageDecodingTests {

    /// 4 by 2, RGBA: red, green, blue, white; black, red at half alpha,
    /// transparent, grey.
    static let quad = image("""
iVBORw0KGgoAAAANSUhEUgAAAAQAAAACCAYAAAB/qH1jAAAAHUlEQVR42h3GwREAAAxEQKXrXObCZwn66YMJHNQOEicO9ENH
gDcAAAAASUVORK5CYII=
""")

    /// 64 by 32, solid teal.
    static let wide = image("""
iVBORw0KGgoAAAANSUhEUgAAAEAAAAAgCAYAAACinX6EAAAAPklEQVR42u3QMQEAAAgDoEVfc+2hHBQgaec1AQIECBAgQIAA
AQIECBAgQIAAAQIECBAgQIAAAQIECBAg4L4Fs7744uzp7V8AAAAASUVORK5CYII=
""")

    /// 16 by 16, solid (200, 40, 40), a JPEG with an sRGB profile.
    static let solid = image("""
/9j/4AAQSkZJRgABAQAASABIAAD/4QBMRXhpZgAATU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAA6ABAAMAAAABAAEAAKAC
AAQAAAABAAAAEKADAAQAAAABAAAAEAAAAAD/7QA4UGhvdG9zaG9wIDMuMAA4QklNBAQAAAAAAAA4QklNBCUAAAAAABDUHYzZ
jwCyBOmACZjs+EJ+/8AAEQgAEAAQAwEiAAIRAQMRAf/EAB8AAAEFAQEBAQEBAAAAAAAAAAABAgMEBQYHCAkKC//EALUQAAIB
AwMCBAMFBQQEAAABfQECAwAEEQUSITFBBhNRYQcicRQygZGhCCNCscEVUtHwJDNicoIJChYXGBkaJSYnKCkqNDU2Nzg5OkNE
RUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6g4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfI
ycrS09TV1tfY2drh4uPk5ebn6Onq8fLz9PX29/j5+v/EAB8BAAMBAQEBAQEBAQEAAAAAAAABAgMEBQYHCAkKC//EALURAAIB
AgQEAwQHBQQEAAECdwABAgMRBAUhMQYSQVEHYXETIjKBCBRCkaGxwQkjM1LwFWJy0QoWJDThJfEXGBkaJicoKSo1Njc4OTpD
REVGR0hJSlNUVVZXWFlaY2RlZmdoaWpzdHV2d3h5eoKDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXG
x8jJytLT1NXW19jZ2uLj5OXm5+jp6vLz9PX29/j5+v/bAEMAAQEBAQEBAgEBAgMCAgIDBAMDAwMEBQQEBAQEBQYFBQUFBQUG
BgYGBgYGBgcHBwcHBwgICAgICQkJCQkJCQkJCf/bAEMBAQEBAgICBAICBAkGBQYJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJ
CQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCf/dAAQAAf/aAAwDAQACEQMRAD8A/L+iiiv4nP8AqAP/2Q==
""")

    /// 16 by 8 as stored, red on the left and blue on the right, with EXIF
    /// orientation 6: shown 8 wide and 16 tall, red at the top.
    static let rotated = image("""
/9j/4QAiRXhpZgAASUkqAAgAAAABABIBAwABAAAABgAAAAAAAAD/wAARCAAIABADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEA
AAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAk
M2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZ
mqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEB
AQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAV
YnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaX
mJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9sAQwABAQEBAQECAQEC
AgICAgIDAgICAgMEAwMDAwMEBQQEBAQEBAUFBQUFBQUFBgYGBgYGBwcHBwcICAgICAgICAgI/9sAQwEBAQECAgIDAgIDCAUF
BQgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI/90ABAAB/9oADAMBAAIRAxEAPwD8
f6/Nev0or816/wBCP2DP/Nc/9yP/ALuH+qH7aX/mjv8Auc/91T//2Q==
""")

    private static func image(_ base64: String) -> Data {
        Data(base64Encoded: base64.filter { !$0.isWhitespace })!
    }

    /// The pixel at `x`, `y`, or nothing: a wrong size must fail the test
    /// it is in, not crash the process and take the rest of the suite with it.
    private func pixel(_ image: DecodedImage, _ x: Int, _ y: Int) -> [Int] {
        let index = (y * image.width + x) * 4
        guard x < image.width, y < image.height, index + 4 <= image.pixels.count else { return [] }
        return image.pixels[index..<(index + 4)].map(Int.init)
    }

    private func near(_ actual: [Int], _ expected: [Int], within tolerance: Int = 12) -> Bool {
        actual.count == expected.count && zip(actual, expected).allSatisfy { abs($0 - $1) <= tolerance }
    }

    @Test("Pixels arrive as premultiplied RGBA, rows top to bottom")
    func layout() throws {
        let image = try #require(CoverDecoding.pixels(Self.quad, maxPixelSize: 32))
        #expect(image.width == 4 && image.height == 2)
        #expect(image.pixels.count == 4 * 2 * 4)
        #expect(pixel(image, 0, 0) == [255, 0, 0, 255])
        #expect(pixel(image, 1, 0) == [0, 255, 0, 255])
        #expect(pixel(image, 2, 0) == [0, 0, 255, 255])
        #expect(pixel(image, 3, 0) == [255, 255, 255, 255])
        #expect(pixel(image, 0, 1) == [0, 0, 0, 255])
        #expect(pixel(image, 1, 1).count == 4 && near(pixel(image, 1, 1), [128, 0, 0, 128], within: 1), "premultiplied: \(pixel(image, 1, 1))")
        #expect(pixel(image, 2, 1) == [0, 0, 0, 0])
        #expect(pixel(image, 3, 1) == [128, 128, 128, 255])
    }

    @Test("An image is decoded no larger than asked, in proportion, and never enlarged")
    func size() throws {
        let small = try #require(CoverDecoding.pixels(Self.wide, maxPixelSize: 16))
        #expect(small.width == 16 && small.height == 8)
        #expect(small.pixels.count == 16 * 8 * 4)
        #expect(near(pixel(small, 8, 4), [0, 128, 128, 255]))
        let whole = try #require(CoverDecoding.pixels(Self.wide, maxPixelSize: 600))
        #expect(whole.width == 64 && whole.height == 32)
    }

    @Test("A JPEG decodes to its colour")
    func jpeg() throws {
        let image = try #require(CoverDecoding.pixels(Self.solid, maxPixelSize: 32))
        #expect(image.width == 16 && image.height == 16)
        #expect(near(pixel(image, 8, 8), [200, 40, 40, 255]), "\(pixel(image, 8, 8))")
    }

    @Test("A photograph's orientation is applied")
    func orientation() throws {
        let image = try #require(CoverDecoding.pixels(Self.rotated, maxPixelSize: 32))
        try #require(image.width == 8 && image.height == 16, "\(image.width) by \(image.height)")
        #expect(near(pixel(image, 4, 3), [220, 20, 20, 255], within: 40), "top: \(pixel(image, 4, 3))")
        #expect(near(pixel(image, 4, 12), [20, 20, 220, 255], within: 40), "bottom: \(pixel(image, 4, 12))")
    }

    @Test("An image claiming more pixels than allowed is not decoded at all")
    func pixelLimit() {
        // 64 × 32 is 2,048 pixels: one fewer allowed, and nothing comes back.
        #expect(CoverDecoding.pixels(Self.wide, maxPixelSize: 16, maximumSourcePixels: 2_047) == nil)
        #expect(CoverDecoding.pixels(Self.wide, maxPixelSize: 16, maximumSourcePixels: 2_048) != nil)
        #expect(!CoverDecoding.admits(width: Int.max, height: 2, maximumSourcePixels: .max), "an overflowing claim")
        #expect(!CoverDecoding.admits(width: 0, height: 10, maximumSourcePixels: .max))
    }

    @Test("What is not an image decodes to nothing")
    func notAnImage() {
        #expect(CoverDecoding.pixels(Data(), maxPixelSize: 32) == nil)
        #expect(CoverDecoding.pixels(Data("<html><body>Sign in</body></html>".utf8), maxPixelSize: 32) == nil)
        #expect(CoverDecoding.pixels(Self.quad.prefix(20), maxPixelSize: 32) == nil, "a truncated header")
    }

    @Test("A cover's palette comes from its opaque pixels")
    func palette() throws {
        let image = try #require(CoverDecoding.pixels(Self.quad, maxPixelSize: ArtworkPalette.sampleSize))
        let samples = ArtworkPalette.samples(in: image)
        // The transparent pixel is not a colour. The half-alpha red is
        // (128 of 255 is just over half), and reads as red once its
        // premultiplied channels are divided back out, not as dark red.
        #expect(samples.count == 7)
        #expect(samples.first.map { [$0.red, $0.green, $0.blue] } == [1, 0, 0])
        let halfRed = try #require(samples.dropFirst(5).first)
        #expect(abs(halfRed.red - 1) < 0.01 && halfRed.green == 0 && halfRed.blue == 0, "\(halfRed)")

        let red = try #require(CoverDecoding.pixels(Self.solid, maxPixelSize: ArtworkPalette.sampleSize))
        let hue = try #require(ArtworkPalette.extract(from: ArtworkPalette.samples(in: red))).hue
        #expect(hue < 0.05 || hue > 0.95, "red, not \(hue)")
    }
}
