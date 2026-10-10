import SwiftUI

struct OnboardingActionView: View {
    let complete: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Button { complete() } label: {
                Label("Connect a server", systemImage: "externaldrive.badge.wifi")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .accessibilityLabel("Connect a server")
            .accessibilityHint("Opens setup for your Navidrome or Audiobookshelf server.")
        }
    }
}
