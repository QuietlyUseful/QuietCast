#if canImport(ImageIO)
import CoreGraphics
import Foundation
import ImageIO

/// The image decoding port's Apple half: ImageIO's thumbnailer.
enum PlatformImages {
    /// The size the image's header claims, without decoding it.
    static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard let source = source(data),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (width, height)
    }

    static func decode(_ data: Data, maxPixelSize: Int) -> DecodedImage? {
        thumbnail(data, maxPixelSize: maxPixelSize).flatMap(DecodedImage.init(cgImage:))
    }

    fileprivate static func source(_ data: Data) -> CGImageSource? {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    fileprivate static func thumbnail(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = source(data) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ] as CFDictionary)
    }
}

extension CoverDecoding {
    /// The image in `data` as a `CGImage`, for what draws it on Apple
    /// platforms: the in-app cache, the lock screen and car, the Watch. The
    /// same rule as `pixels(_:maxPixelSize:maximumSourcePixels:)`.
    public static func thumbnail(
        _ data: Data,
        maxPixelSize: Int,
        maximumSourcePixels: Int = maximumSourcePixels
    ) -> CGImage? {
        guard let size = PlatformImages.pixelSize(of: data),
              admits(width: size.width, height: size.height, maximumSourcePixels: maximumSourcePixels)
        else { return nil }
        return PlatformImages.thumbnail(data, maxPixelSize: maxPixelSize)
    }
}

extension DecodedImage {
    /// `image`'s pixels, in Core's layout.
    ///
    /// Drawn into a known format rather than read directly: a JPEG, a PNG
    /// with alpha and a CMYK TIFF all arrive with different byte layouts,
    /// and reading `dataProvider` assumes one of them.
    public init?(cgImage image: CGImage) {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.init(width: width, height: height, pixels: pixels)
    }
}
#endif
