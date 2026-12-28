import SwiftUI
import QuietCastCore

/// Cover art, everywhere.
///
/// This replaces the same twenty lines copied into six files — Home's shelf
/// card, the Library grid tile and row, the collection header and its album
/// grid, both players, and the downloads row — each of which drew its own
/// gradient, picked its own corner radius and decided for itself what to show
/// when there was no image.
///
/// That divergence was visible, not just untidy. **The app had two different
/// placeholders for the same state**: `ArtworkImage` drew a title-coloured
/// gradient with the item's initial, while every feature view drew an
/// accent-coloured gradient with the media kind's symbol. Which one you saw
/// depended on whether the item had no artwork at all or had artwork that had
/// not loaded yet — a distinction no listener can see or cares about.
///
/// One placeholder now, and it is the title-derived one, because it gives each
/// item its own colour. A grid of twelve albums under the kind-symbol version
/// was twelve identical violet squares.
struct QuietArtwork: View {
    let url: URL?
    let title: String
    /// Chooses the placeholder symbol when there is no title to take an initial
    /// from, and the tint for the progress bar.
    var kind: MediaKind?
    var edge: CGFloat?
    /// The largest this may be drawn, for a cover whose size is the layout's
    /// to decide rather than the caller's (`QuietCoverStack`). Only the decode
    /// size is taken from it: without it an unsized cover is decoded for a
    /// shelf card and drawn soft at a player's size.
    var pixelEdge: CGFloat?
    var cornerRadius: CGFloat?
    /// Draw as a circle instead of a rounded square.
    ///
    /// A radius cannot express this in a `LazyVGrid`: the cell's width is
    /// decided by the grid at layout time and nothing here knows it, so
    /// "half the edge" is not a number this view can supply. Clipping the
    /// already-square container is independent of size and always exact.
    var isCircular: Bool = false

    /// Listening progress, 0–1. Drawn as a bar across the foot of the cover,
    /// which is how you tell at a glance what you are part way through.
    var progress: Double?
    var isDownloaded: Bool = false
    /// Drawn when this is the item currently loaded in the player.
    var isPlaying: Bool = false

    private var radius: CGFloat {
        cornerRadius ?? QuietMetrics.Radius.forArtwork(edge: edge ?? QuietMetrics.Artwork.shelf)
    }

    private var accent: QuietAccent { kind.map(QuietAccent.init) ?? .music }

    @Environment(\.colorScheme) private var colourScheme
    @Environment(\.colorSchemeContrast) private var contrast

    /// A hairline round every cover.
    ///
    /// A black cover on the dark page had no edge at all: the book "REF 230"
    /// was white words floating on the screen, in the grid, on its own page
    /// and in the mini player (seen in the dark tour, 2026-12-27). A white
    /// cover does the same on the light page. Faint enough to go unseen on a
    /// cover with a colour of its own, and stronger under Increase Contrast,
    /// where an edge is what was asked for.
    private var edgeColour: Color {
        let increased = contrast == .increased
        return colourScheme == .dark
            ? Color.white.opacity(increased ? 0.32 : 0.1)
            : Color.black.opacity(increased ? 0.28 : 0.07)
    }

    /// The one outline everything here clips and tints against, so the cover,
    /// the now-playing scrim and the circle cannot disagree about the edge.
    private var shape: AnyShape {
        isCircular
            ? AnyShape(Circle())
            : AnyShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    var body: some View {
        // The square comes from an empty flexible view, not from
        // `.aspectRatio` on the image.
        //
        // `.aspectRatio(1, contentMode: .fit)` applied to the artwork resolves
        // against the *proposed* size, and a `LazyVGrid` proposes a fixed width
        // with unbounded height. With no height to fit inside, SwiftUI falls
        // back to the child's ideal size — the image's own dimensions. Every
        // square cover looked correct and the one portrait audiobook cover in a
        // library grew its whole grid row and knocked every row below it out of
        // alignment. `Color.clear` has no ideal size to fall back to, so the
        // ratio always resolves from the width.
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                ArtworkImage(
                    url: url,
                    cornerRadius: radius,
                    maxPixelSize: (edge ?? pixelEdge ?? QuietMetrics.Artwork.shelf) * 2.2,
                    title: title,
                    fallbackSymbol: accent.symbolName
                )
            }
            .frame(width: edge, height: edge)
            .overlay(alignment: .bottom) {
                if let progress, progress > 0.005, progress < 1 {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(.black.opacity(0.35))
                            Rectangle()
                                .fill(accent.colour)
                                .frame(width: proxy.size.width * min(1, progress))
                        }
                    }
                    .frame(height: 4)
                }
            }
            .clipShape(shape)
            // Inside the outline, so the cover is the size it was: a one
            // point line on the edge, and the half outside it clipped away.
            .overlay { shape.stroke(edgeColour, lineWidth: 1).clipShape(shape) }
            .overlay(alignment: .topTrailing) {
                if isDownloaded {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.caption)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, accent.colour)
                        .padding(5)
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                if isPlaying {
                    ZStack {
                        shape.fill(.black.opacity(0.35))
                        Image(systemName: "waveform")
                            .font(.system(size: (edge ?? 100) * 0.22, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .accessibilityHidden(true)
                }
            }
    }
}
