#if DEBUG && os(Android)
import Foundation

extension ShowcaseArtwork {
    /// Android's renderer, installed by the bridge (`NativeShowcase`): the
    /// drawing as JSON (`RecordingCanvas`) and the PNG to write; answers
    /// empty, or why it could not. Not installed, nothing is drawn, and the
    /// artwork pipeline shows its placeholder.
    nonisolated(unsafe) static var renderer: ((String, String) -> String)?

    private static let log = QuietLog(category: "showcase")

    /// Records the drawing and has Kotlin draw it with Android's own canvas:
    /// Core has no way to draw on Android, and the design stays in one place.
    static func render(to url: URL, draw: (any ShowcaseCanvas) -> Void) {
        guard let renderer else { return }
        let canvas = RecordingCanvas()
        draw(canvas)
        guard let data = try? JSONSerialization.data(withJSONObject: canvas.operations) else { return }
        let refusal = renderer(String(decoding: data, as: UTF8.self), url.path)
        if !refusal.isEmpty {
            log.error("A cover was not drawn: \(refusal, privacy: .public)")
        }
    }
}

/// The bridge's way in (`NativeShowcase`): `ShowcaseArtwork` is Core's own.
public enum ShowcaseDrawing {
    public static func install(_ renderer: @escaping (String, String) -> String) {
        ShowcaseArtwork.renderer = renderer
    }
}

/// Every call, in order, as plain JSON for `ShowcaseRenderer.kt`: an object
/// per call, named by `op`, with rectangles as `[x, y, width, height]`,
/// points as `[x, y]` and colours as `[red, green, blue, alpha]`, all in the
/// design's coordinates (origin at the bottom left).
final class RecordingCanvas: ShowcaseCanvas {
    private(set) var operations: [[String: Any]] = []

    private func record(_ op: String, _ fields: [String: Any]) {
        var entry = fields
        entry["op"] = op
        operations.append(entry)
    }

    private func rect(_ rect: CGRect) -> [Double] {
        [Double(rect.minX), Double(rect.minY), Double(rect.width), Double(rect.height)]
    }

    private func point(_ point: CGPoint) -> [Double] { [Double(point.x), Double(point.y)] }

    private func colour(_ colour: ShowcaseColour) -> [Double] {
        [colour.red, colour.green, colour.blue, colour.alpha]
    }

    func fill(_ rect: CGRect, _ colour: ShowcaseColour) {
        record("fill", ["rect": self.rect(rect), "colour": self.colour(colour)])
    }

    func strokeRect(_ rect: CGRect, _ colour: ShowcaseColour, width: CGFloat) {
        record("strokeRect", ["rect": self.rect(rect), "colour": self.colour(colour), "width": Double(width)])
    }

    func fillEllipse(_ rect: CGRect, _ colour: ShowcaseColour) {
        record("fillEllipse", ["rect": self.rect(rect), "colour": self.colour(colour)])
    }

    func strokeEllipse(_ rect: CGRect, _ colour: ShowcaseColour, width: CGFloat) {
        record("strokeEllipse", ["rect": self.rect(rect), "colour": self.colour(colour), "width": Double(width)])
    }

    func fillRoundedRect(_ rect: CGRect, radius: CGFloat, _ colour: ShowcaseColour) {
        record("fillRoundedRect", ["rect": self.rect(rect), "radius": Double(radius), "colour": self.colour(colour)])
    }

    func fillPolygon(_ points: [CGPoint], _ colour: ShowcaseColour) {
        record("fillPolygon", ["points": points.map(point), "colour": self.colour(colour)])
    }

    func strokeLine(from start: CGPoint, to end: CGPoint, _ colour: ShowcaseColour, width: CGFloat) {
        record("strokeLine", ["from": point(start), "to": point(end), "colour": self.colour(colour), "width": Double(width)])
    }

    func strokeCurves(from start: CGPoint, _ curves: [ShowcaseCurve], _ colour: ShowcaseColour, width: CGFloat) {
        record("strokeCurves", [
            "from": point(start),
            "curves": curves.map { point($0.control) + point($0.to) },
            "colour": self.colour(colour),
            "width": Double(width)
        ])
    }

    func linearGradient(in rect: CGRect, top: ShowcaseColour, bottom: ShowcaseColour) {
        record("linearGradient", ["rect": self.rect(rect), "top": colour(top), "bottom": colour(bottom)])
    }

    func clipped(to rect: CGRect, _ body: () -> Void) {
        record("clip", ["rect": self.rect(rect)])
        body()
        record("restore", [:])
    }

    func text(_ string: String, _ style: ShowcaseTextStyle, in rect: CGRect) {
        record("text", [
            "text": string,
            "rect": self.rect(rect),
            "font": style.font.rawValue,
            "size": Double(style.size),
            "colour": colour(style.colour),
            "centred": style.alignment == .center,
            "lineSpacing": Double(style.lineSpacing),
            "tracking": Double(style.tracking),
            "anchoredToBottom": style.anchoredToBottom
        ])
    }
}
#endif
