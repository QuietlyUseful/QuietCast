import SwiftUI

/// Loading placeholders shaped like the content that is coming.
///
/// Every screen in this app showed a centred `ProgressView` where content would
/// be. A spinner says "wait" and nothing else: it gives no sense of how much is
/// arriving, and the layout jumps the moment it is replaced, because a 40pt
/// spinner and a screen of shelves have nothing in common.
///
/// A skeleton says "roughly this much, in roughly this arrangement" and lands
/// without moving anything. Apple Music and Spotify both do this on every list
/// they load.
///
/// The `shimmering()` modifier these use has existed in the design system since
/// the beginning and was called from nowhere.
enum QuietSkeleton {

    /// The flat tone a placeholder is drawn in — see `QuietColours.skeleton`
    /// for why this is not `elevated`.
    static var fill: Color { QuietColours.skeleton }
}

/// One placeholder block.
struct QuietSkeletonShape: View {
    var width: CGFloat?
    var height: CGFloat
    var cornerRadius: CGFloat = 6

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(QuietSkeleton.fill)
            .frame(width: width, height: height)
    }
}

/// A Home shelf: a title, then a row of covers.
struct QuietSkeletonShelf: View {
    var cards = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            QuietSkeletonShape(width: 148, height: 17, cornerRadius: 5)
                .padding(.horizontal, QuietMetrics.screenInset)

            // A plain `HStack` here was wider than the screen, which widened its
            // parent `VStack` and let SwiftUI centre the whole shelf — so the
            // first card was clipped off the leading edge and the title bar sat
            // 20pt too far left. A disabled horizontal `ScrollView` is also
            // exactly what the real shelf uses, so the geometry matches rather
            // than merely resembling it.
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(0..<cards, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: QuietMetrics.Spacing.tight) {
                            QuietSkeletonShape(
                                width: QuietMetrics.Artwork.shelf,
                                height: QuietMetrics.Artwork.shelf,
                                cornerRadius: QuietMetrics.Radius.medium
                            )
                            QuietSkeletonShape(width: 110, height: 12)
                            QuietSkeletonShape(width: 74, height: 10)
                        }
                    }
                }
                .padding(.horizontal, QuietMetrics.screenInset)
            }
            .scrollDisabled(true)
            .scrollIndicators(.hidden)
        }
    }
}

/// The Library grid.
struct QuietSkeletonGrid: View {
    var count = 9

    var body: some View {
        QuietCoverGrid {
            ForEach(0..<count, id: \.self) { _ in
                VStack(alignment: .leading, spacing: QuietMetrics.Spacing.tight) {
                    RoundedRectangle(cornerRadius: QuietMetrics.Radius.medium, style: .continuous)
                        .fill(QuietSkeleton.fill)
                        .aspectRatio(1, contentMode: .fit)
                    QuietSkeletonShape(height: 12)
                    QuietSkeletonShape(width: 60, height: 10)
                }
            }
        }
        .padding(QuietMetrics.screenInset)
    }
}

/// A list of rows — search results, tracks, episodes.
struct QuietSkeletonList: View {
    var count = 8
    /// Track lists lead with a number rather than a thumbnail.
    var showsArtwork = true

    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                HStack(spacing: QuietMetrics.Spacing.row) {
                    if showsArtwork {
                        QuietSkeletonShape(
                            width: QuietMetrics.Artwork.thumbnail,
                            height: QuietMetrics.Artwork.thumbnail,
                            cornerRadius: QuietMetrics.Radius.small
                        )
                    } else {
                        QuietSkeletonShape(width: 18, height: 12)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        // Varied widths, so the block reads as text rather than
                        // as a stack of identical bars.
                        QuietSkeletonShape(width: index.isMultiple(of: 3) ? 190 : 140, height: 13)
                        QuietSkeletonShape(width: index.isMultiple(of: 2) ? 96 : 120, height: 10)
                    }

                    Spacer(minLength: 8)

                    QuietSkeletonShape(width: 34, height: 10)
                }
                .padding(.horizontal, QuietMetrics.screenInset)
                .padding(.vertical, 11)
            }
        }
    }
}

extension View {
    /// Marks a view as a loading placeholder.
    ///
    /// Shimmers it, makes it inert, and collapses the whole block into a single
    /// accessibility element saying what is being waited for. VoiceOver has
    /// nothing useful to say about thirty grey rectangles, and hiding them
    /// outright would leave the screen silent while it loaded.
    func quietSkeleton(_ label: LocalizedStringResource) -> some View {
        shimmering()
            .allowsHitTesting(false)
            .transition(.opacity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(label))
            .accessibilityAddTraits(.updatesFrequently)
    }
}
