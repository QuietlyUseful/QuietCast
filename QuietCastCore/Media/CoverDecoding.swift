import Foundation

/// A cover decoded at the size it will be shown, never at the size it claims
/// (pre-submission hardening HS7). The image decoding port
/// (docs/android/shared-code.md §3): the rules here, the decoding itself in
/// `PlatformImages` (ImageIO on Apple platforms, the NDK's `AImageDecoder` on
/// Android).
///
/// The fetch is capped at 16 MB (TR1), but bytes are not pixels: a PNG of a
/// single colour at 12,000 by 12,000 is a few hundred kilobytes and needs
/// 576 MB to draw; at 20,000 square, about 1.6 GB. The in-app cache already
/// went through ImageIO's thumbnailer (`ArtworkCache.downsample`); the Watch
/// payload and the lock screen and car drew the whole image. This is the one
/// way Core decodes a cover: a thumbnail no larger than asked, and nothing at
/// all for an image that claims more pixels than any cover has.
public enum CoverDecoding {
    /// More pixels than this, and the image is not a cover: about 8,000 square.
    public static let maximumSourcePixels = 64 * 1024 * 1024

    /// Whether an image that claims this size may be decoded at all.
    static func admits(width: Int, height: Int, maximumSourcePixels: Int) -> Bool {
        guard width > 0, height > 0 else { return false }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && pixels <= maximumSourcePixels
    }

    /// The size to decode an image to: at most `maxPixelSize` on its longer
    /// side, its own size if that is smaller, never less than a pixel.
    static func targetSize(width: Int, height: Int, maxPixelSize: Int) -> (width: Int, height: Int) {
        let longer = max(width, height)
        guard longer > maxPixelSize, maxPixelSize > 0 else { return (width, height) }
        let scale = Double(maxPixelSize) / Double(longer)
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }

    /// The image in `data` as pixels, at most `maxPixelSize` on its longer
    /// side, or `nil` for anything that is not an image or claims more than
    /// `maximumSourcePixels`. The claim is read from the header, before
    /// anything is decoded.
    public static func pixels(
        _ data: Data,
        maxPixelSize: Int,
        maximumSourcePixels: Int = maximumSourcePixels
    ) -> DecodedImage? {
        guard let size = PlatformImages.pixelSize(of: data),
              admits(width: size.width, height: size.height, maximumSourcePixels: maximumSourcePixels)
        else { return nil }
        return PlatformImages.decode(data, maxPixelSize: maxPixelSize)
    }
}

/// Pixels as Core reads them: RGBA, 8 bits a channel, **premultiplied** by
/// alpha, rows top to bottom with nothing between them. Both platforms'
/// decoders give this natively.
public struct DecodedImage: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let pixels: [UInt8]

    public init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }
}

extension ArtworkPalette {
    /// The size a cover is read at for its palette. 32×32 is 1,024 pixels,
    /// which is plenty to find a dominant hue and cheap enough to do on every
    /// track change.
    public static let sampleSize = 32

    /// The colours in `image`, for `extract(from:)`.
    public static func samples(in image: DecodedImage) -> [Sample] {
        stride(from: 0, to: image.pixels.count - 3, by: 4).compactMap { index in
            let alpha = Double(image.pixels[index + 3]) / 255
            // A transparent pixel is not a colour. Premultiplied means its
            // channels are near zero, so counting it would vote for black.
            guard alpha > 0.5 else { return nil }
            return Sample(
                red: Double(image.pixels[index]) / 255 / alpha,
                green: Double(image.pixels[index + 1]) / 255 / alpha,
                blue: Double(image.pixels[index + 2]) / 255 / alpha
            )
        }
    }
}
