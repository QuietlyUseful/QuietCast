import CoreGraphics
import Foundation
import ImageIO

/// A cover decoded at the size it will be shown, never at the size it claims
/// (pre-submission hardening HS7).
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

    /// The image in `data`, at most `maxPixelSize` on its longer side.
    public static func thumbnail(
        _ data: Data,
        maxPixelSize: Int,
        maximumSourcePixels: Int = maximumSourcePixels
    ) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0,
              width.multipliedReportingOverflow(by: height).overflow == false,
              width * height <= maximumSourcePixels
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ] as CFDictionary)
    }
}
