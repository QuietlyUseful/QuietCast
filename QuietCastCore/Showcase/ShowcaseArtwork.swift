#if DEBUG
import Foundation

/// Draws every cover in the showcase library, from a title and a palette.
///
/// Nothing here is a photograph or anybody's artwork: shapes, gradients and
/// type, so the pictures in an App Store or Play Store screenshot are the
/// project's own. Each cover is drawn once, written as a PNG into the
/// temporary directory, and handed out as a file URL, which the artwork
/// pipeline already loads. The design is here, once; drawing it is each
/// platform's (`ShowcaseCanvas`, `render(to:draw:)`).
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
        let red: Double, green: Double, blue: Double

        init(_ hex: UInt32) {
            red = Double((hex >> 16) & 0xFF) / 255
            green = Double((hex >> 8) & 0xFF) / 255
            blue = Double(hex & 0xFF) / 255
        }

        func colour(alpha: Double = 1) -> ShowcaseColour {
            ShowcaseColour(red: red, green: green, blue: blue, alpha: alpha)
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

    static let side: CGFloat = 1_000

    private static let white = ShowcaseColour(red: 1, green: 1, blue: 1, alpha: 1)
    private static let shade = ShowcaseColour(red: 0, green: 0, blue: 0, alpha: 0.5)

    // MARK: - Where the pictures live

    private static let directory: URL = {
        let url = FileManager.default.temporaryDirectory.appending(path: "quietcast-showcase-art", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// Bump whenever a drawing changes: the files outlive a build, and a
    /// stale cover would be photographed as if it were the new one.
    private static let version = 3

    /// The file for `key`, drawing it on first use. A platform that cannot
    /// draw leaves no file, and the artwork pipeline shows its placeholder.
    static func url(for key: String, draw: (any ShowcaseCanvas) -> Void) -> URL {
        let url = directory.appending(path: "\(key)-v\(version).png")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        render(to: url, draw: draw)
        return url
    }

    // MARK: - Covers

    static func albumCover(title: String, artist: String, style: Style, palette index: Int, in canvas: any ShowcaseCanvas) {
        let palette = palette(index)
        gradient(palette, in: canvas)

        switch style {
        case .horizon: horizon(palette, in: canvas)
        case .rings: rings(palette, in: canvas)
        case .type: break
        case .bands: bands(palette, in: canvas)
        case .facets: facets(palette, in: canvas)
        case .dots: dots(palette, in: canvas)
        case .waves: waves(palette, in: canvas)
        case .grid: grid(palette, in: canvas)
        }

        if style == .type {
            // The title is the picture.
            canvas.text(
                title.uppercased(),
                ShowcaseTextStyle(font: .heavyCondensed, size: 250, colour: palette.accent.colour(), lineSpacing: -24),
                in: CGRect(x: 70, y: 150, width: 860, height: 640)
            )
            canvas.text(
                artist,
                ShowcaseTextStyle(font: .demiBold, size: 44, colour: palette.ink.colour(alpha: 0.9)),
                in: CGRect(x: 76, y: 70, width: 850, height: 64)
            )
        } else {
            canvas.text(
                title,
                ShowcaseTextStyle(font: .heavy, size: 92, colour: palette.ink.colour(), lineSpacing: -8),
                in: CGRect(x: 70, y: 86, width: 860, height: 230)
            )
            canvas.text(
                artist.uppercased(),
                ShowcaseTextStyle(font: .demiBold, size: 34, colour: palette.ink.colour(alpha: 0.82), tracking: 5),
                in: CGRect(x: 74, y: 884, width: 852, height: 50)
            )
        }
    }

    /// A cloth-bound book: a frame, the title in a serif, the author beneath.
    static func bookCover(title: String, author: String, palette index: Int, in canvas: any ShowcaseCanvas) {
        let palette = palette(index)
        canvas.fill(CGRect(x: 0, y: 0, width: side, height: side), palette.bottom.colour())
        // A darker spine down the leading edge.
        canvas.fill(CGRect(x: 0, y: 0, width: 86, height: side), palette.top.colour(alpha: 0.55))

        let frame = palette.accent.colour(alpha: 0.9)
        canvas.strokeRect(CGRect(x: 150, y: 70, width: 780, height: 860), frame, width: 6)
        canvas.strokeRect(CGRect(x: 168, y: 88, width: 744, height: 824), frame, width: 2)

        // A small ornament between the title and the author.
        canvas.fillPolygon(
            [CGPoint(x: 540, y: 372), CGPoint(x: 566, y: 346), CGPoint(x: 540, y: 320), CGPoint(x: 514, y: 346)],
            palette.accent.colour()
        )
        canvas.strokeLine(from: CGPoint(x: 330, y: 346), to: CGPoint(x: 490, y: 346), frame, width: 3)
        canvas.strokeLine(from: CGPoint(x: 590, y: 346), to: CGPoint(x: 750, y: 346), frame, width: 3)

        canvas.text(
            title,
            ShowcaseTextStyle(
                font: .serifSemiBold, size: 104, colour: palette.ink.colour(),
                alignment: .center, lineSpacing: -6, anchoredToBottom: true
            ),
            in: CGRect(x: 205, y: 410, width: 670, height: 440)
        )
        canvas.text(
            author.uppercased(),
            ShowcaseTextStyle(font: .serif, size: 40, colour: palette.ink.colour(alpha: 0.86), alignment: .center, tracking: 6),
            in: CGRect(x: 205, y: 190, width: 670, height: 110)
        )
    }

    /// A podcast's square: a bar of sound and the name set large.
    static func showCover(title: String, palette index: Int, in canvas: any ShowcaseCanvas) {
        let palette = palette(index)
        canvas.fill(CGRect(x: 0, y: 0, width: side, height: side), palette.top.colour())

        // A waveform across the middle.
        let heights: [CGFloat] = [70, 150, 240, 120, 310, 200, 90, 260, 340, 180, 110, 230, 150, 280, 100, 60]
        for (index, height) in heights.enumerated() {
            let x = 78 + CGFloat(index) * 54
            canvas.fillRoundedRect(CGRect(x: x, y: 600 - height / 2, width: 30, height: height), radius: 15, palette.accent.colour())
        }

        canvas.text(
            title.uppercased(),
            ShowcaseTextStyle(font: .heavyCondensed, size: 150, colour: palette.ink.colour(), lineSpacing: -18),
            in: CGRect(x: 70, y: 70, width: 860, height: 320)
        )
    }

    /// A playlist: four tiles of the palette and its name.
    static func playlistCover(title: String, palette index: Int, in canvas: any ShowcaseCanvas) {
        let base = palette(index)
        let neighbours = [base, palette(index + 3), palette(index + 6), palette(index + 9)]
        for (slot, tile) in neighbours.enumerated() {
            let rect = CGRect(
                x: CGFloat(slot % 2) * side / 2,
                y: CGFloat(slot / 2) * side / 2,
                width: side / 2,
                height: side / 2
            )
            canvas.clipped(to: rect) {
                canvas.linearGradient(in: rect, top: tile.top.colour(), bottom: tile.bottom.colour())
                // Discs in the upper tiles only: the lower ones sit under the
                // name, and a disc showing through the plate muddies it.
                if slot >= 2 {
                    canvas.fillEllipse(rect.insetBy(dx: 140, dy: 140).offsetBy(dx: 40, dy: -20), tile.accent.colour(alpha: 0.9))
                }
            }
        }
        // A plate for the name, so it reads over any four tiles.
        canvas.fill(CGRect(x: 0, y: 0, width: side, height: 300), shade)
        canvas.text(
            title,
            ShowcaseTextStyle(font: .heavy, size: 96, colour: white, lineSpacing: -8),
            in: CGRect(x: 64, y: 60, width: 872, height: 200)
        )
    }

    /// An artist or an author: a disc of colour and their initials. The grid
    /// clips it to a circle.
    static func portrait(name: String, palette index: Int, in canvas: any ShowcaseCanvas) {
        let palette = palette(index)
        canvas.linearGradient(in: CGRect(x: 0, y: 0, width: side, height: side), top: palette.bottom.colour(), bottom: palette.top.colour())
        canvas.fillEllipse(CGRect(x: 520, y: 480, width: 760, height: 760), palette.accent.colour(alpha: 0.22))
        canvas.fillEllipse(CGRect(x: -260, y: -300, width: 820, height: 820), palette.accent.colour(alpha: 0.16))

        let initials = name
            .split(separator: " ")
            .filter { $0.first?.isLetter == true && !["the", "&", "and"].contains($0.lowercased()) }
            .prefix(2)
            .compactMap(\.first)
            .map(String.init)
            .joined()
        canvas.text(
            initials.uppercased(),
            ShowcaseTextStyle(font: .heavy, size: 330, colour: palette.ink.colour(alpha: 0.95), alignment: .center),
            in: CGRect(x: 0, y: 290, width: side, height: 420)
        )
    }

    // MARK: - Motifs

    private static func gradient(_ palette: Palette, in canvas: any ShowcaseCanvas) {
        canvas.linearGradient(in: CGRect(x: 0, y: 0, width: side, height: side), top: palette.top.colour(), bottom: palette.bottom.colour())
    }

    private static func horizon(_ palette: Palette, in canvas: any ShowcaseCanvas) {
        canvas.fillEllipse(CGRect(x: 310, y: 400, width: 380, height: 380), palette.accent.colour())
        // Water, covering the lower half of the sun.
        canvas.fill(CGRect(x: 0, y: 0, width: side, height: 560), palette.bottom.colour())
        for (index, inset) in [CGFloat(250), 320, 390, 450].enumerated() {
            let y = 530 - CGFloat(index) * 42
            canvas.strokeLine(
                from: CGPoint(x: inset, y: y), to: CGPoint(x: side - inset, y: y),
                palette.accent.colour(alpha: 0.75), width: CGFloat(12 - index * 2)
            )
        }
    }

    private static func rings(_ palette: Palette, in canvas: any ShowcaseCanvas) {
        let centre = CGPoint(x: 640, y: 600)
        for index in 0..<7 {
            let radius = 90 + CGFloat(index) * 78
            canvas.strokeEllipse(
                CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2),
                palette.accent.colour(alpha: 0.95 - Double(index) * 0.11), width: 26
            )
        }
        canvas.fillEllipse(CGRect(x: centre.x - 46, y: centre.y - 46, width: 92, height: 92), palette.accent.colour())
    }

    /// Between the title and the artist's name, never under either.
    private static func bands(_ palette: Palette, in canvas: any ShowcaseCanvas) {
        let heights: [CGFloat] = [30, 52, 20, 76, 38, 16, 60]
        var y: CGFloat = 380
        for (index, height) in heights.enumerated() where y + height <= 840 {
            canvas.fill(CGRect(x: 0, y: y, width: side, height: height), palette.accent.colour(alpha: index.isMultiple(of: 2) ? 0.92 : 0.5))
            y += height + 22
        }
    }

    private static func facets(_ palette: Palette, in canvas: any ShowcaseCanvas) {
        let triangles: [(CGPoint, CGPoint, CGPoint, Double)] = [
            (CGPoint(x: 120, y: 380), CGPoint(x: 520, y: 900), CGPoint(x: 700, y: 380), 0.85),
            (CGPoint(x: 420, y: 380), CGPoint(x: 760, y: 820), CGPoint(x: 930, y: 380), 0.55),
            (CGPoint(x: 60, y: 380), CGPoint(x: 260, y: 640), CGPoint(x: 400, y: 380), 0.4)
        ]
        for (a, b, c, alpha) in triangles {
            canvas.fillPolygon([a, b, c], palette.accent.colour(alpha: alpha))
        }
    }

    private static func dots(_ palette: Palette, in canvas: any ShowcaseCanvas) {
        for row in 0..<9 {
            for column in 0..<12 {
                let radius = max(4, 30 - CGFloat(row) * 3 - CGFloat(abs(column - 6)) * 1.5)
                let centre = CGPoint(x: 90 + CGFloat(column) * 75, y: 420 + CGFloat(row) * 58)
                canvas.fillEllipse(
                    CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2),
                    palette.accent.colour(alpha: 0.9 - Double(row) * 0.07)
                )
            }
        }
    }

    private static func waves(_ palette: Palette, in canvas: any ShowcaseCanvas) {
        for index in 0..<6 {
            let baseline = 400 + CGFloat(index) * 86
            var curves: [ShowcaseCurve] = []
            var x: CGFloat = 0
            while x < side {
                curves.append(ShowcaseCurve(control: CGPoint(x: x + 62.5, y: baseline + 70), to: CGPoint(x: x + 125, y: baseline)))
                curves.append(ShowcaseCurve(control: CGPoint(x: x + 187.5, y: baseline - 70), to: CGPoint(x: x + 250, y: baseline)))
                x += 250
            }
            canvas.strokeCurves(
                from: CGPoint(x: 0, y: baseline), curves,
                palette.accent.colour(alpha: 0.95 - Double(index) * 0.13), width: 18
            )
        }
    }

    private static func grid(_ palette: Palette, in canvas: any ShowcaseCanvas) {
        let lit: Set<Int> = [2, 9, 11, 17, 20, 26, 31, 33]
        for row in 0..<5 {
            for column in 0..<8 {
                let rect = CGRect(x: 70 + CGFloat(column) * 110, y: 400 + CGFloat(row) * 104, width: 86, height: 80)
                let index = row * 8 + column
                canvas.fillRoundedRect(rect, radius: 14, palette.accent.colour(alpha: lit.contains(index) ? 1 : 0.16))
            }
        }
    }
}
#endif
