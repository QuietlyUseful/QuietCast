import SwiftUI

// `QuietLayout.bottomContentClearance` and `QuietBottomListSpacer` lived here.
// Both existed to reserve room under a hand-rolled tab bar that was pinned with
// `safeAreaInset`. The native iOS 26 `TabView` and its bottom accessory publish
// their own safe-area inset, so scroll content is spaced correctly without help
// — keeping the manual padding would have double-counted the tab bar.

extension View {
    func shimmering() -> some View {
        modifier(QuietShimmerModifier())
    }
}

private struct QuietShimmerModifier: ViewModifier {
    /// A sweep across a whole screen of placeholders is exactly the kind of
    /// large, repeating, unprompted motion Reduce Motion exists to stop. The
    /// placeholders still draw; they simply hold still.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animating = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if !reduceMotion {
                    GeometryReader { proxy in
                        // **Nothing to sweep across a view with no height.**
                        // `.mask(content)` makes Core Animation rasterise the
                        // whole placeholder block into an offscreen slot, and a
                        // slot cannot have a zero dimension: a skeleton that is
                        // full-width but not yet tall — a list whose count is
                        // still nought, or the frame before a transition gives
                        // the block its height — asks for one anyway, and the
                        // render server refuses it out loud:
                        //
                        //     Failed to create 1179x0 image slot (alpha=1 wide=1)
                        //
                        // 1179 is a 393pt screen at 3×, which is what said this
                        // was a full-width placeholder rather than a cover. The
                        // sweep is invisible at that size either way, so
                        // skipping it costs nothing and saves a rasterisation
                        // attempt per layout pass.
                        if proxy.size.width > 0, proxy.size.height > 0 {
                            // White, not `surface`. A sweep has to move the
                            // placeholder *away* from the page ground to read
                            // as a highlight, and `surface` does the opposite
                            // in both modes: in light it is white at 0.6 over a
                            // light grey, washing the shape back into the
                            // background until it vanishes; in dark it is
                            // darker than the placeholder, so the "highlight"
                            // was a shadow.
                            LinearGradient(
                                colors: [.clear, .white.opacity(0.28), .clear],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: proxy.size.width * 2)
                            .offset(x: animating ? proxy.size.width : -proxy.size.width)
                        }
                    }
                    .mask(content)
                }
            }
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) {
                    animating = true
                }
            }
    }
}
