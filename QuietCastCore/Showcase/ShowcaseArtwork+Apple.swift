#if DEBUG && canImport(CoreGraphics)
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension ShowcaseArtwork {
    /// Draws into a bitmap with CoreGraphics and writes it as a PNG.
    static func render(to url: URL, draw: (any ShowcaseCanvas) -> Void) {
        guard let context = CGContext(
            data: nil,
            width: Int(side),
            height: Int(side),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        draw(CoreGraphicsCanvas(context: context))
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }
}

extension ShowcaseColour {
    var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }
}

/// `ShowcaseCanvas` over a `CGContext`, whose origin is already the bottom
/// left the covers are designed in.
private struct CoreGraphicsCanvas: ShowcaseCanvas {
    let context: CGContext

    func fill(_ rect: CGRect, _ colour: ShowcaseColour) {
        context.setFillColor(colour.cgColor)
        context.fill(rect)
    }

    func strokeRect(_ rect: CGRect, _ colour: ShowcaseColour, width: CGFloat) {
        context.setStrokeColor(colour.cgColor)
        context.setLineWidth(width)
        context.stroke(rect)
    }

    func fillEllipse(_ rect: CGRect, _ colour: ShowcaseColour) {
        context.setFillColor(colour.cgColor)
        context.fillEllipse(in: rect)
    }

    func strokeEllipse(_ rect: CGRect, _ colour: ShowcaseColour, width: CGFloat) {
        context.setStrokeColor(colour.cgColor)
        context.setLineWidth(width)
        context.strokeEllipse(in: rect)
    }

    func fillRoundedRect(_ rect: CGRect, radius: CGFloat, _ colour: ShowcaseColour) {
        context.setFillColor(colour.cgColor)
        context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.fillPath()
    }

    func fillPolygon(_ points: [CGPoint], _ colour: ShowcaseColour) {
        guard let first = points.first else { return }
        context.setFillColor(colour.cgColor)
        context.move(to: first)
        points.dropFirst().forEach { context.addLine(to: $0) }
        context.closePath()
        context.fillPath()
    }

    func strokeLine(from start: CGPoint, to end: CGPoint, _ colour: ShowcaseColour, width: CGFloat) {
        context.setStrokeColor(colour.cgColor)
        context.setLineWidth(width)
        context.move(to: start)
        context.addLine(to: end)
        context.strokePath()
    }

    func strokeCurves(from start: CGPoint, _ curves: [ShowcaseCurve], _ colour: ShowcaseColour, width: CGFloat) {
        let path = CGMutablePath()
        path.move(to: start)
        curves.forEach { path.addQuadCurve(to: $0.to, control: $0.control) }
        context.addPath(path)
        context.setStrokeColor(colour.cgColor)
        context.setLineWidth(width)
        context.strokePath()
    }

    func linearGradient(in rect: CGRect, top: ShowcaseColour, bottom: ShowcaseColour) {
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
            colors: [top.cgColor, bottom.cgColor] as CFArray,
            locations: [0, 1]
        ) else { return }
        context.saveGState()
        context.clip(to: rect)
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: rect.midX, y: rect.maxY),
            end: CGPoint(x: rect.midX, y: rect.minY),
            options: []
        )
        context.restoreGState()
    }

    func clipped(to rect: CGRect, _ body: () -> Void) {
        context.saveGState()
        context.clip(to: rect)
        body()
        context.restoreGState()
    }

    /// Core Text, because Core has no UIKit.
    func text(_ string: String, _ style: ShowcaseTextStyle, in rect: CGRect) {
        var size = style.size
        while size > 18 {
            let attributed = attributedString(string, style, size: size)
            let framesetter = CTFramesetterCreateWithAttributedString(attributed)
            let fitted = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter,
                CFRange(location: 0, length: 0),
                nil,
                CGSize(width: rect.width, height: .greatestFiniteMagnitude),
                nil
            )
            // A single word wider than the rectangle would be broken mid-word
            // rather than reported as too tall, so the widest word is checked
            // on its own as well.
            let widest = string.split(separator: " ").map { word -> CGFloat in
                let line = CTLineCreateWithAttributedString(attributedString(String(word), style, size: size))
                return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            }.max() ?? 0

            if fitted.height <= rect.height, widest <= rect.width {
                // Core Text fills a frame from its top. To sit the block on
                // the bottom of the rectangle instead, the frame is made
                // exactly as tall as the text.
                let frameRect = style.anchoredToBottom
                    ? CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: ceil(fitted.height))
                    : rect
                let frame = CTFramesetterCreateFrame(
                    framesetter,
                    CFRange(location: 0, length: 0),
                    CGPath(rect: frameRect, transform: nil),
                    nil
                )
                CTFrameDraw(frame, context)
                return
            }
            size -= 6
        }
    }

    private static func fontName(_ font: ShowcaseFont) -> String {
        switch font {
        case .heavy: "AvenirNext-Heavy"
        case .heavyCondensed: "AvenirNextCondensed-Heavy"
        case .demiBold: "AvenirNext-DemiBold"
        case .serif: "Baskerville"
        case .serifSemiBold: "Baskerville-SemiBold"
        }
    }

    private func attributedString(_ string: String, _ style: ShowcaseTextStyle, size: CGFloat) -> CFAttributedString {
        let font = CTFontCreateWithName(Self.fontName(style.font) as CFString, size, nil)
        var textAlignment: CTTextAlignment = style.alignment == .center ? .center : .left
        var spacing = style.lineSpacing
        // The settings hold pointers, which have to stay valid until the
        // style has been created from them.
        let paragraph = withUnsafePointer(to: &textAlignment) { alignmentPointer in
            withUnsafePointer(to: &spacing) { spacingPointer in
                let settings = [
                    CTParagraphStyleSetting(
                        spec: .alignment,
                        valueSize: MemoryLayout<CTTextAlignment>.size,
                        value: alignmentPointer
                    ),
                    CTParagraphStyleSetting(
                        spec: .lineSpacingAdjustment,
                        valueSize: MemoryLayout<CGFloat>.size,
                        value: spacingPointer
                    )
                ]
                return CTParagraphStyleCreate(settings, settings.count)
            }
        }
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: style.colour.cgColor,
            kCTParagraphStyleAttributeName: paragraph,
            kCTKernAttributeName: style.tracking
        ]
        return CFAttributedStringCreate(nil, string as CFString, attributes as CFDictionary)
    }
}
#endif
