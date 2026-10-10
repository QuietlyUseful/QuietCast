#if DEBUG
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Draws every cover in the showcase library, from a title and a palette.
///
/// Nothing here is a photograph or anybody's artwork: shapes, gradients and
/// type, so the pictures in an App Store screenshot are the project's own.
/// Each cover is drawn once, written as a PNG into the temporary directory,
/// and handed out as a file URL, which the artwork pipeline already loads.
enum ShowcaseArtwork {

    enum Style: Sendable {
        /// A sun over a line of water.
        case horizon
        /// Concentric rings, off centre.
        case rings
        /// Nothing but the title, very large.
        case type
        /// Horizontal bands.
        case bands
        /// Overlapping triangles.
        case facets
        /// A field of dots that thins out.
        case dots
        /// Stacked waves.
        case waves
        /// A grid with a few cells lit.
        case grid
    }

    struct RGB: Sendable {
        let red: CGFloat, green: CGFloat, blue: CGFloat

        init(_ hex: UInt32) {
            red = CGFloat((hex >> 16) & 0xFF) / 255
            green = CGFloat((hex >> 8) & 0xFF) / 255
            blue = CGFloat(hex & 0xFF) / 255
        }

        func colour(alpha: CGFloat = 1) -> CGColor {
            CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
        }
    }

    struct Palette: Sendable {
        let top: RGB
        let bottom: RGB
        let accent: RGB
        let ink: RGB
    }

    static let palettes: [Palette] = [
        Palette(top: RGB(0x10243F), bottom: RGB(0x1F6F78), accent: RGB(0xF6C667), ink: RGB(0xFDF6E3)),
        Palette(top: RGB(0x3A1244), bottom: RGB(0xB5367F), accent: RGB(0xFFC9A3), ink: RGB(0xFFF1F5)),
        Palette(top: RGB(0xE9E4D0), bottom: RGB(0xB7C4A1), accent: RGB(0x2F4A3A), ink: RGB(0x22332A)),
        Palette(top: RGB(0xF28C38), bottom: RGB(0xA32A2A), accent: RGB(0xFFE8C2), ink: RGB(0xFFF6E8)),
        Palette(top: RGB(0xBFE8D4), bottom: RGB(0x1F8A62), accent: RGB(0xFFFFFF), ink: RGB(0x0E3B2A)),
        Palette(top: RGB(0xC9B8F0), bottom: RGB(0x3D2C8D), accent: RGB(0xFF9EC7), ink: RGB(0xFBF7FF)),
        Palette(top: RGB(0xFF8A65), bottom: RGB(0xFFC857), accent: RGB(0x0B6E6E), ink: RGB(0x3A1D0F)),
        Palette(top: RGB(0x46566B), bottom: RGB(0xBCD3E6), accent: RGB(0xFFFFFF), ink: RGB(0x14202E)),
        Palette(top: RGB(0x0B1437), bottom: RGB(0x2456D6), accent: RGB(0x7FE7F5), ink: RGB(0xEEF4FF)),
        Palette(top: RGB(0xE8D8B5), bottom: RGB(0x3E8E7E), accent: RGB(0x15324A), ink: RGB(0x12283A)),
        Palette(top: RGB(0x1D1F23), bottom: RGB(0x3B3F46), accent: RGB(0xFF7A2F), ink: RGB(0xF4F1EC)),
        Palette(top: RGB(0xE7B8B8), bottom: RGB(0x8A5A83), accent: RGB(0xF4D58D), ink: RGB(0x2E1A2B))
    ]

    static func palette(_ index: Int) -> Palette {
        palettes[((index % palettes.count) + palettes.count) % palettes.count]
    }

    private static let side: CGFloat = 1_000

    // MARK: - Where the pictures live

    private static let directory: URL = {
        let url = FileManager.default.temporaryDirectory.appending(path: "quietcast-showcase-art", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// Bump whenever a drawing changes: the files outlive a build, and a
    /// stale cover would be photographed as if it were the new one.
    private static let version = 2

    /// The file for `key`, drawing it on first use.
    static func url(for key: String, draw: (CGContext) -> Void) -> URL {
        let url = directory.appending(path: "\(key)-v\(version).png")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        guard let context = CGContext(
            data: nil,
            width: Int(side),
            height: Int(side),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return url }
        draw(context)
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return url }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return url
    }

    // MARK: - Covers

    static func albumCover(title: String, artist: String, style: Style, palette index: Int, in context: CGContext) {
        let palette = palette(index)
        gradient(palette, in: context)

        switch style {
        case .horizon: horizon(palette, in: context)
        case .rings: rings(palette, in: context)
        case .type: break
        case .bands: bands(palette, in: context)
        case .facets: facets(palette, in: context)
        case .dots: dots(palette, in: context)
        case .waves: waves(palette, in: context)
        case .grid: grid(palette, in: context)
        }

        if style == .type {
            // The title is the picture.
            text(
                title.uppercased(), font: "AvenirNextCondensed-Heavy", size: 250,
                colour: palette.accent.colour(), in: CGRect(x: 70, y: 150, width: 860, height: 640),
                context: context, lineSpacing: -24
            )
            text(
                artist, font: "AvenirNext-DemiBold", size: 44,
                colour: palette.ink.colour(alpha: 0.9), in: CGRect(x: 76, y: 70, width: 850, height: 64),
                context: context
            )
        } else {
            text(
                title, font: "AvenirNext-Heavy", size: 92,
                colour: palette.ink.colour(), in: CGRect(x: 70, y: 86, width: 860, height: 230),
                context: context, lineSpacing: -8
            )
            text(
                artist.uppercased(), font: "AvenirNext-DemiBold", size: 34,
                colour: palette.ink.colour(alpha: 0.82), in: CGRect(x: 74, y: 884, width: 852, height: 50),
                context: context, tracking: 5
            )
        }
    }

    /// A cloth-bound book: a frame, the title in a serif, the author beneath.
    static func bookCover(title: String, author: String, palette index: Int, in context: CGContext) {
        let palette = palette(index)
        context.setFillColor(palette.bottom.colour())
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        // A darker spine down the leading edge.
        context.setFillColor(palette.top.colour(alpha: 0.55))
        context.fill(CGRect(x: 0, y: 0, width: 86, height: side))

        context.setStrokeColor(palette.accent.colour(alpha: 0.9))
        context.setLineWidth(6)
        context.stroke(CGRect(x: 150, y: 70, width: 780, height: 860))
        context.setLineWidth(2)
        context.stroke(CGRect(x: 168, y: 88, width: 744, height: 824))

        // A small ornament between the title and the author.
        context.setFillColor(palette.accent.colour())
        let diamond = CGMutablePath()
        diamond.move(to: CGPoint(x: 540, y: 372))
        diamond.addLine(to: CGPoint(x: 566, y: 346))
        diamond.addLine(to: CGPoint(x: 540, y: 320))
        diamond.addLine(to: CGPoint(x: 514, y: 346))
        diamond.closeSubpath()
        context.addPath(diamond)
        context.fillPath()
        context.setLineWidth(3)
        context.move(to: CGPoint(x: 330, y: 346)); context.addLine(to: CGPoint(x: 490, y: 346))
        context.move(to: CGPoint(x: 590, y: 346)); context.addLine(to: CGPoint(x: 750, y: 346))
        context.strokePath()

        text(
            title, font: "Baskerville-SemiBold", size: 104,
            colour: palette.ink.colour(), in: CGRect(x: 205, y: 410, width: 670, height: 440),
            context: context, alignment: .center, lineSpacing: -6, anchoredToBottom: true
        )
        text(
            author.uppercased(), font: "Baskerville", size: 40,
            colour: palette.ink.colour(alpha: 0.86), in: CGRect(x: 205, y: 190, width: 670, height: 110),
            context: context, alignment: .center, tracking: 6
        )
    }

    /// A podcast's square: a bar of sound and the name set large.
    static func showCover(title: String, palette index: Int, in context: CGContext) {
        let palette = palette(index)
        context.setFillColor(palette.top.colour())
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))

        // A waveform across the middle.
        let heights: [CGFloat] = [70, 150, 240, 120, 310, 200, 90, 260, 340, 180, 110, 230, 150, 280, 100, 60]
        context.setFillColor(palette.accent.colour())
        for (index, height) in heights.enumerated() {
            let x = 78 + CGFloat(index) * 54
            let bar = CGRect(x: x, y: 600 - height / 2, width: 30, height: height)
            context.addPath(CGPath(roundedRect: bar, cornerWidth: 15, cornerHeight: 15, transform: nil))
        }
        context.fillPath()

        text(
            title.uppercased(), font: "AvenirNextCondensed-Heavy", size: 150,
            colour: palette.ink.colour(), in: CGRect(x: 70, y: 70, width: 860, height: 320),
            context: context, lineSpacing: -18
        )
    }

    /// A playlist: four tiles of the palette and its name.
    static func playlistCover(title: String, palette index: Int, in context: CGContext) {
        let base = palette(index)
        let neighbours = [base, palette(index + 3), palette(index + 6), palette(index + 9)]
        for (slot, tile) in neighbours.enumerated() {
            let rect = CGRect(
                x: CGFloat(slot % 2) * side / 2,
                y: CGFloat(slot / 2) * side / 2,
                width: side / 2,
                height: side / 2
            )
            context.saveGState()
            context.clip(to: rect)
            linearGradient(from: tile.top, to: tile.bottom, in: context, rect: rect)
            // Discs in the upper tiles only: the lower ones sit under the
            // name, and a disc showing through the plate muddies it.
            if slot >= 2 {
                context.setFillColor(tile.accent.colour(alpha: 0.9))
                context.fillEllipse(in: rect.insetBy(dx: 140, dy: 140).offsetBy(dx: 40, dy: -20))
            }
            context.restoreGState()
        }
        // A plate for the name, so it reads over any four tiles.
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.5))
        context.fill(CGRect(x: 0, y: 0, width: side, height: 300))
        text(
            title, font: "AvenirNext-Heavy", size: 96,
            colour: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
            in: CGRect(x: 64, y: 60, width: 872, height: 200), context: context, lineSpacing: -8
        )
    }

    /// An artist or an author: a disc of colour and their initials. The grid
    /// clips it to a circle.
    static func portrait(name: String, palette index: Int, in context: CGContext) {
        let palette = palette(index)
        linearGradient(from: palette.bottom, to: palette.top, in: context, rect: CGRect(x: 0, y: 0, width: side, height: side))
        context.setFillColor(palette.accent.colour(alpha: 0.22))
        context.fillEllipse(in: CGRect(x: 520, y: 480, width: 760, height: 760))
        context.setFillColor(palette.accent.colour(alpha: 0.16))
        context.fillEllipse(in: CGRect(x: -260, y: -300, width: 820, height: 820))

        let initials = name
            .split(separator: " ")
            .filter { $0.first?.isLetter == true && !["the", "&", "and"].contains($0.lowercased()) }
            .prefix(2)
            .compactMap(\.first)
            .map(String.init)
            .joined()
        text(
            initials.uppercased(), font: "AvenirNext-Heavy", size: 330,
            colour: palette.ink.colour(alpha: 0.95), in: CGRect(x: 0, y: 290, width: side, height: 420),
            context: context, alignment: .center
        )
    }

    // MARK: - Motifs

    private static func gradient(_ palette: Palette, in context: CGContext) {
        linearGradient(from: palette.top, to: palette.bottom, in: context, rect: CGRect(x: 0, y: 0, width: side, height: side))
    }

    /// Top of the picture to the bottom of it. The context's origin is the
    /// bottom left, so "top" is the larger y.
    private static func linearGradient(from top: RGB, to bottom: RGB, in context: CGContext, rect: CGRect) {
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
            colors: [top.colour(), bottom.colour()] as CFArray,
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

    private static func horizon(_ palette: Palette, in context: CGContext) {
        context.setFillColor(palette.accent.colour())
        context.fillEllipse(in: CGRect(x: 310, y: 400, width: 380, height: 380))
        // Water, covering the lower half of the sun.
        context.setFillColor(palette.bottom.colour())
        context.fill(CGRect(x: 0, y: 0, width: side, height: 560))
        context.setStrokeColor(palette.accent.colour(alpha: 0.75))
        for (index, inset) in [CGFloat(250), 320, 390, 450].enumerated() {
            context.setLineWidth(CGFloat(12 - index * 2))
            let y = 530 - CGFloat(index) * 42
            context.move(to: CGPoint(x: inset, y: y))
            context.addLine(to: CGPoint(x: side - inset, y: y))
            context.strokePath()
        }
    }

    private static func rings(_ palette: Palette, in context: CGContext) {
        let centre = CGPoint(x: 640, y: 600)
        for index in 0..<7 {
            let radius = 90 + CGFloat(index) * 78
            context.setStrokeColor(palette.accent.colour(alpha: 0.95 - CGFloat(index) * 0.11))
            context.setLineWidth(26)
            context.strokeEllipse(in: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2))
        }
        context.setFillColor(palette.accent.colour())
        context.fillEllipse(in: CGRect(x: centre.x - 46, y: centre.y - 46, width: 92, height: 92))
    }

    /// Between the title and the artist's name, never under either.
    private static func bands(_ palette: Palette, in context: CGContext) {
        let heights: [CGFloat] = [30, 52, 20, 76, 38, 16, 60]
        var y: CGFloat = 380
        for (index, height) in heights.enumerated() where y + height <= 840 {
            context.setFillColor(palette.accent.colour(alpha: index.isMultiple(of: 2) ? 0.92 : 0.5))
            context.fill(CGRect(x: 0, y: y, width: side, height: height))
            y += height + 22
        }
    }

    private static func facets(_ palette: Palette, in context: CGContext) {
        let triangles: [(CGPoint, CGPoint, CGPoint, CGFloat)] = [
            (CGPoint(x: 120, y: 380), CGPoint(x: 520, y: 900), CGPoint(x: 700, y: 380), 0.85),
            (CGPoint(x: 420, y: 380), CGPoint(x: 760, y: 820), CGPoint(x: 930, y: 380), 0.55),
            (CGPoint(x: 60, y: 380), CGPoint(x: 260, y: 640), CGPoint(x: 400, y: 380), 0.4)
        ]
        for (a, b, c, alpha) in triangles {
            context.setFillColor(palette.accent.colour(alpha: alpha))
            context.move(to: a); context.addLine(to: b); context.addLine(to: c)
            context.closePath()
            context.fillPath()
        }
    }

    private static func dots(_ palette: Palette, in context: CGContext) {
        for row in 0..<9 {
            for column in 0..<12 {
                let radius = max(4, 30 - CGFloat(row) * 3 - CGFloat(abs(column - 6)) * 1.5)
                let centre = CGPoint(x: 90 + CGFloat(column) * 75, y: 420 + CGFloat(row) * 58)
                context.setFillColor(palette.accent.colour(alpha: 0.9 - CGFloat(row) * 0.07))
                context.fillEllipse(in: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2))
            }
        }
    }

    private static func waves(_ palette: Palette, in context: CGContext) {
        for index in 0..<6 {
            let baseline = 400 + CGFloat(index) * 86
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 0, y: baseline))
            var x: CGFloat = 0
            while x < side {
                path.addQuadCurve(to: CGPoint(x: x + 125, y: baseline), control: CGPoint(x: x + 62.5, y: baseline + 70))
                path.addQuadCurve(to: CGPoint(x: x + 250, y: baseline), control: CGPoint(x: x + 187.5, y: baseline - 70))
                x += 250
            }
            context.addPath(path)
            context.setStrokeColor(palette.accent.colour(alpha: 0.95 - CGFloat(index) * 0.13))
            context.setLineWidth(18)
            context.strokePath()
        }
    }

    private static func grid(_ palette: Palette, in context: CGContext) {
        let lit: Set<Int> = [2, 9, 11, 17, 20, 26, 31, 33]
        for row in 0..<5 {
            for column in 0..<8 {
                let rect = CGRect(x: 70 + CGFloat(column) * 110, y: 400 + CGFloat(row) * 104, width: 86, height: 80)
                let index = row * 8 + column
                context.setFillColor(palette.accent.colour(alpha: lit.contains(index) ? 1 : 0.16))
                context.addPath(CGPath(roundedRect: rect, cornerWidth: 14, cornerHeight: 14, transform: nil))
                context.fillPath()
            }
        }
    }

    // MARK: - Type

    enum Alignment { case leading, center }

    /// Sets `string` in `rect`, shrinking it until it fits.
    ///
    /// Core Text, because Core has no UIKit. The rectangle is in the
    /// context's own coordinates, origin at the bottom left.
    private static func text(
        _ string: String,
        font name: String,
        size: CGFloat,
        colour: CGColor,
        in rect: CGRect,
        context: CGContext,
        alignment: Alignment = .leading,
        lineSpacing: CGFloat = 0,
        tracking: CGFloat = 0,
        anchoredToBottom: Bool = false
    ) {
        var size = size
        while size > 18 {
            let attributed = attributedString(
                string, font: name, size: size, colour: colour,
                alignment: alignment, lineSpacing: lineSpacing, tracking: tracking
            )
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
                let line = CTLineCreateWithAttributedString(attributedString(
                    String(word), font: name, size: size, colour: colour,
                    alignment: alignment, lineSpacing: lineSpacing, tracking: tracking
                ))
                return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            }.max() ?? 0

            if fitted.height <= rect.height, widest <= rect.width {
                // Core Text fills a frame from its top. To sit the block on
                // the bottom of the rectangle instead, the frame is made
                // exactly as tall as the text.
                let frameRect = anchoredToBottom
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

    private static func attributedString(
        _ string: String,
        font name: String,
        size: CGFloat,
        colour: CGColor,
        alignment: Alignment,
        lineSpacing: CGFloat,
        tracking: CGFloat
    ) -> CFAttributedString {
        let font = CTFontCreateWithName(name as CFString, size, nil)
        var textAlignment: CTTextAlignment = alignment == .center ? .center : .left
        var spacing = lineSpacing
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
            kCTForegroundColorAttributeName: colour,
            kCTParagraphStyleAttributeName: paragraph,
            kCTKernAttributeName: tracking
        ]
        return CFAttributedStringCreate(nil, string as CFString, attributes as CFDictionary)
    }
}
#endif
