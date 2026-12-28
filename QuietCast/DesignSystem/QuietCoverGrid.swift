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
            // Top, so the covers of a row line up. A grid centres its cells
            // in the row by default, and a tile with one line under it
            // ("Favourite songs", which has no subtitle) sat half a line
            // lower than the tile beside it (seen in Favourites, 2026-12-27).
            columns: [GridItem(.adaptive(minimum: QuietMetrics.Artwork.gridMinimum),
                               spacing: QuietMetrics.Artwork.gridSpacing,
                               alignment: .top)],
            spacing: QuietMetrics.Artwork.gridRowSpacing
        ) {
            content
        }
    }
}
