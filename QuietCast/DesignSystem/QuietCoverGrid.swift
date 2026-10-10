import SwiftUI

/// The grid of covers: albums, books, series, artists and authors.
///
/// There is one of these so that there is one column rule. Two columns on a
/// phone was decided on 2026-08-10 (design-system §8.7) and written down as
/// `QuietMetrics.Artwork.gridMinimum`, and the two grids that mattered went on
/// hard-coding a 108pt minimum beside it, which is three columns and a
/// truncated title under every tile (forensic audit V3). A view that wants a
/// grid of covers uses this rather than building its own `LazyVGrid`.
struct QuietCoverGrid<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: QuietMetrics.Artwork.gridMinimum),
                               spacing: QuietMetrics.Artwork.gridSpacing)],
            spacing: QuietMetrics.Artwork.gridRowSpacing
        ) {
            content
        }
    }
}
