#if DEBUG
import Foundation

/// What the showcase's covers are drawn on: the few things they need, in
/// CoreGraphics' own coordinates (a 1,000 point square, origin at the bottom
/// left). One design in `ShowcaseArtwork`, and a renderer per platform:
/// CoreGraphics and Core Text on Apple (`ShowcaseArtwork+Apple`), Android's
/// own canvas through the bridge (`ShowcaseArtwork+Android`). Before, Android
/// had no covers at all, and so no pictures for the Play Store.
protocol ShowcaseCanvas {
    func fill(_ rect: CGRect, _ colour: ShowcaseColour)
    func strokeRect(_ rect: CGRect, _ colour: ShowcaseColour, width: CGFloat)
    func fillEllipse(_ rect: CGRect, _ colour: ShowcaseColour)
    func strokeEllipse(_ rect: CGRect, _ colour: ShowcaseColour, width: CGFloat)
    func fillRoundedRect(_ rect: CGRect, radius: CGFloat, _ colour: ShowcaseColour)
    func fillPolygon(_ points: [CGPoint], _ colour: ShowcaseColour)
    func strokeLine(from start: CGPoint, to end: CGPoint, _ colour: ShowcaseColour, width: CGFloat)
    /// A run of quadratic curves from `start`.
    func strokeCurves(from start: CGPoint, _ curves: [ShowcaseCurve], _ colour: ShowcaseColour, width: CGFloat)
    /// Top of `rect` to the bottom of it, which is the larger y to the smaller.
    func linearGradient(in rect: CGRect, top: ShowcaseColour, bottom: ShowcaseColour)
    /// Draws `body` with nothing showing outside `rect`.
    func clipped(to rect: CGRect, _ body: () -> Void)
    /// Sets `string` in `rect`, shrinking it until it fits: no line taller,
    /// and no single word wider, than the rectangle.
    func text(_ string: String, _ style: ShowcaseTextStyle, in rect: CGRect)
}

struct ShowcaseColour: Equatable, Sendable {
    let red: Double, green: Double, blue: Double, alpha: Double
}

struct ShowcaseCurve: Equatable, Sendable {
    let control: CGPoint
    let to: CGPoint
}

/// The type the covers use, by role: Apple and Android have different faces.
enum ShowcaseFont: String, Sendable {
    case heavy, heavyCondensed, demiBold, serif, serifSemiBold
}

struct ShowcaseTextStyle: Equatable, Sendable {
    enum Alignment: String, Sendable { case leading, center }

    let font: ShowcaseFont
    let size: CGFloat
    let colour: ShowcaseColour
    var alignment: Alignment = .leading
    var lineSpacing: CGFloat = 0
    var tracking: CGFloat = 0
    /// Sits the block on the bottom of the rectangle rather than its top.
    var anchoredToBottom = false
}
#endif
