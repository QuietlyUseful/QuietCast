import SwiftUI
import QuietCastCore

struct OnboardingRootView: View {
    var complete: () -> Void
    @State private var selectedPage = 0

    init(complete: @escaping () -> Void) {
        self.complete = complete
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-quietcastOnboardingPage"), arguments.indices.contains(index + 1), let page = Int(arguments[index + 1]) {
            _selectedPage = State(initialValue: min(max(page, 0), 3))
        }
        #endif
    }

    private let pages = OnboardingDisplayState.pages

    /// No `NavigationStack`, and no Skip.
    ///
    /// The stack existed for one reason: to hold a Skip button in a toolbar. It
    /// cost a reserved navigation bar at the top of every page, and because a
    /// `TabView` page cannot draw outside the `TabView`, the gradient stopped
    /// dead at that bar — a hard seam an inch below the status bar with plain
    /// ground above it.
    ///
    /// Skip is gone too. Four pages ending in a button that opens server setup
    /// is not a form to escape from, and the page it skipped *to* is the one
    /// thing the app cannot work without.
    var body: some View {
        ZStack {
            // Full-bleed, behind everything, including the status bar.
            OnboardingPageView.background(for: selectedPage)
                .ignoresSafeArea()
                // The hue belongs to the page, so it crosses over as the pages
                // do rather than cutting from one to the next.
                .animation(.easeInOut(duration: 0.45), value: selectedPage)

            VStack(spacing: 0) {
                TabView(selection: $selectedPage) {
                    ForEach(Array(pages.enumerated()), id: \.offset) { index, page in
                        OnboardingPageView(model: page, pageIndex: index)
                            .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))

                VStack(spacing: 16) {
                    if selectedPage == pages.indices.last {
                        OnboardingActionView(complete: complete)
                        progressPills
                    } else {
                        Button(action: advance) {
                            Text("Continue")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .accessibilityLabel("Continue")
                        .accessibilityHint("Shows the next QuietCast introduction page.")
                        progressPills
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 28)
            }
        }
    }

    private var progressPills: some View {
        HStack(spacing: 6) {
            ForEach(0..<pages.count, id: \.self) { index in
                Capsule()
                    // Not `elevated`: that is lighter than the page ground in
                    // light mode, so the three pages still to come were white
                    // dots on near-white and could not be seen (checked on the
                    // iOS 27 simulator, 2026-09-26).
                    .fill(index == selectedPage ? QuietColours.accent : QuietColours.textTertiary.opacity(0.45))
                    .frame(width: index == selectedPage ? 24 : 8, height: 8)
                    .animation(.spring(response: 0.3, dampingFraction: 0.7), value: selectedPage)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityLabel("Onboarding page \(selectedPage + 1) of \(pages.count)")
    }

    private func advance() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            selectedPage = min(selectedPage + 1, pages.count - 1)
        }
    }
}
