#if os(Android)
import Foundation

/// The image decoding port's Android half: the NDK's `AImageDecoder`
/// (`libjnigraphics`, API 30), which reads a header without decoding and
/// decodes JPEG, PNG, WebP, GIF and HEIF at a target size, natively, so
/// Core needs neither Kotlin nor a JVM to read a cover. Its default output is
/// what `DecodedImage` is: RGBA_8888, premultiplied, rows packed when the
/// stride asked for is the minimum.
enum PlatformImages {
    static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        withDecoder(data) { decoder in
            let info = AImageDecoder_getHeaderInfo(decoder)
            return (Int(AImageDecoderHeaderInfo_getWidth(info)), Int(AImageDecoderHeaderInfo_getHeight(info)))
        }
    }

    static func decode(_ data: Data, maxPixelSize: Int) -> DecodedImage? {
        withDecoder(data) { decoder -> DecodedImage? in
            let info = AImageDecoder_getHeaderInfo(decoder)
            let size = CoverDecoding.targetSize(
                width: Int(AImageDecoderHeaderInfo_getWidth(info)),
                height: Int(AImageDecoderHeaderInfo_getHeight(info)),
                maxPixelSize: maxPixelSize
            )
            guard AImageDecoder_setAndroidBitmapFormat(decoder, androidBitmapFormatRGBA8888) == success,
                  AImageDecoder_setTargetSize(decoder, Int32(size.width), Int32(size.height)) == success
            else { return nil }
            let stride = size.width * 4
            guard AImageDecoder_getMinimumStride(decoder) == stride else { return nil }
            var pixels = [UInt8](repeating: 0, count: stride * size.height)
            let result = pixels.withUnsafeMutableBytes {
                AImageDecoder_decodeImage(decoder, $0.baseAddress, stride, $0.count)
            }
            guard result == success else { return nil }
            return DecodedImage(width: size.width, height: size.height, pixels: pixels)
        }
    }

    /// A decoder over `data`, which must outlive it: the decoder reads the
    /// buffer in place.
    private static func withDecoder<T>(_ data: Data, _ body: (OpaquePointer) -> T?) -> T? {
        data.withUnsafeBytes { buffer -> T? in
            guard let base = buffer.baseAddress, !buffer.isEmpty else { return nil }
            var decoder: OpaquePointer?
            guard AImageDecoder_createFromBuffer(base, buffer.count, &decoder) == success, let decoder else { return nil }
            defer { AImageDecoder_delete(decoder) }
            return body(decoder)
        }
    }

    private static let success: Int32 = 0                      // ANDROID_IMAGE_DECODER_SUCCESS
    private static let androidBitmapFormatRGBA8888: Int32 = 1  // ANDROID_BITMAP_FORMAT_RGBA_8888
}

// <android/imagedecoder.h>, declared here: the Swift SDK's `Android` module
// does not include it. Linked from libjnigraphics (android/core/Package.swift).
@_silgen_name("AImageDecoder_createFromBuffer")
private func AImageDecoder_createFromBuffer(_ buffer: UnsafeRawPointer, _ length: Int, _ decoder: UnsafeMutablePointer<OpaquePointer?>) -> Int32
@_silgen_name("AImageDecoder_delete")
private func AImageDecoder_delete(_ decoder: OpaquePointer)
@_silgen_name("AImageDecoder_getHeaderInfo")
private func AImageDecoder_getHeaderInfo(_ decoder: OpaquePointer) -> OpaquePointer
@_silgen_name("AImageDecoderHeaderInfo_getWidth")
private func AImageDecoderHeaderInfo_getWidth(_ info: OpaquePointer) -> Int32
@_silgen_name("AImageDecoderHeaderInfo_getHeight")
private func AImageDecoderHeaderInfo_getHeight(_ info: OpaquePointer) -> Int32
@_silgen_name("AImageDecoder_setAndroidBitmapFormat")
private func AImageDecoder_setAndroidBitmapFormat(_ decoder: OpaquePointer, _ format: Int32) -> Int32
@_silgen_name("AImageDecoder_setTargetSize")
private func AImageDecoder_setTargetSize(_ decoder: OpaquePointer, _ width: Int32, _ height: Int32) -> Int32
@_silgen_name("AImageDecoder_getMinimumStride")
private func AImageDecoder_getMinimumStride(_ decoder: OpaquePointer) -> Int
@_silgen_name("AImageDecoder_decodeImage")
private func AImageDecoder_decodeImage(_ decoder: OpaquePointer, _ pixels: UnsafeMutableRawPointer?, _ stride: Int, _ size: Int) -> Int32
#endif
