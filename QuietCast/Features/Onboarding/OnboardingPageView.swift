import SwiftUI
import QuietCastCore

struct OnboardingPageView: View {
    let model: OnboardingPageDisplayState
    let pageIndex: Int
    @State private var animateSymbol = false

    var body: some View {
        // No background of its own.
        //
        // It used to draw the gradient here and `.ignoresSafeArea()` it — but a
        // page inside a `TabView` cannot escape the `TabView`'s frame, and the
        // `TabView` began below a navigation bar that existed only to hold a
        // Skip button. The result was a hard horizontal seam an inch down the
        // screen, where the gradient started and the plain ground above it
        // stopped. The gradient belongs to the whole screen, so it is drawn once
        // at the root.
        ZStack {
            // One layout for all four pages.
            //
            // The last one used to be special-cased three times over — no
            // spacing, an extra 28pt spacer, and `lineLimit(2)` on its message —
            // presumably to make it fit beside the action button. What that
            // produced was a **truncated privacy claim**: "Your credentials are
            // stored in t…". The word the sentence exists for, and that
            // `OnboardingDisplayStateTests` explicitly guards, was the half
            // being cut off. The text wraps now.
            VStack(spacing: 22) {
                Spacer(minLength: 22)

                // The page's own symbol.
                //
                // Every page in `OnboardingDisplayState` carries a `systemImage`
                // — and this view threw all four away for a hard-coded switch on
                // the index, so each page drew something unrelated to what it
                // said. "Nothing leaves your network" was illustrated with a
                // **play button**; the page about downloads and CarPlay got a
                // padlock. The data was right and unused, which is the shape
                // this project keeps finding.
                Image(systemName: model.systemImage)
                    .font(.system(size: 90, weight: .regular))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(symbolColour)
                    .symbolEffect(.bounce, options: .nonRepeating, value: animateSymbol)
                    .accessibilityHidden(true)
                    .onAppear { animateSymbol.toggle() }

                VStack(spacing: 12) {
                    Text(model.title)
                        .font(.largeTitle.weight(.bold))
                        .foregroundStyle(QuietColours.textPrimary)
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.76)
                    Text(model.message)
                        .font(.body)
                        .foregroundStyle(QuietColours.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 330)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 12)
            }
            .padding(28)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(model.title). \(model.message)")
    }

    private var symbolColour: Color { Self.symbolColour(for: pageIndex) }

    /// The page's hue, shared with the root so the full-screen background can be
    /// tinted by whichever page is showing.
    static func symbolColour(for pageIndex: Int) -> Color {
        switch pageIndex {
        case 1: Color(.systemBlue)
        case 2: Color(.systemGreen)
        default: QuietColours.accent
        }
    }

    /// The wash behind the whole screen.
    ///
    /// Drawn by the root rather than by each page, because it has to reach the
    /// top and bottom edges of the display and a page inside a `TabView` cannot.
    static func background(for pageIndex: Int) -> some View {
        RadialGradient(
            colors: [
                symbolColour(for: pageIndex).opacity(pageIndex == 3 ? 0.20 : 0.14),
                Color(.systemGroupedBackground)
            ],
            center: UnitPoint(x: 0.5, y: 0.0),
            startRadius: 0,
            endRadius: 520
        )
    }
}
