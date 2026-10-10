import QuietCastCore
import SwiftUI

/// The "this server isn't answering" strip, for every screen that browses.
///
/// It was written inline in `LibraryView` and existed only there — so a server
/// that went away mid-browse emptied Home's shelves and stranded a collection
/// page with nothing on either screen saying why or offering a way back. The
/// Library is not where a failure is noticed; Home is the screen the app opens
/// on.
///
/// Deliberately a strip rather than a full-screen state: a server going away
/// does not invalidate what is already on screen, and replacing content that
/// still reads correctly with an error is worse than annotating it.
struct ServerFailureBanner: View {
    let connection: ServerStore.Connection
    /// Asks for the password again. `nil` on screens with nowhere to present it,
    /// which fall back to offering a retry.
    var onSignIn: (() -> Void)?
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(QuietColours.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(connection.descriptor.kind.displayName) isn't connected")
                    .font(QuietTypography.itemTitle)
                    .foregroundStyle(QuietColours.textPrimary)
                Text(message)
                    .font(QuietTypography.caption)
                    .foregroundStyle(QuietColours.textSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Button(needsSignIn ? "Sign in" : "Retry") {
                // Straight to *this* server's page. The banner names the server;
                // asking which one on the next screen is a tap that answers a
                // question the user already answered by tapping.
                if needsSignIn, let onSignIn { onSignIn() } else { onRetry() }
            }
            .buttonStyle(.glass)
            .font(QuietTypography.itemSubtitle.weight(.semibold))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(QuietColours.surface)
        // `.contain`, never `.combine` — combining discards the button's action,
        // and this banner's only purpose is that button.
        .accessibilityElement(children: .contain)
    }

    /// An expired or rejected credential needs the password again, and a
    /// changed certificate needs looking at; anything else is worth simply
    /// retrying.
    private var needsSignIn: Bool {
        guard onSignIn != nil, case let .failed(error) = connection.status else { return false }
        return error.needsServerPage
    }

    private var message: String {
        guard case let .failed(error) = connection.status else { return "" }
        return needsSignIn && error.isAuthenticationFailure
            ? String(localized: "Your sign-in expired. Enter your password to reconnect.")
            : ServerErrorText.message(for: error)
    }
}

extension ServerStore {
    /// Every server that is configured and not answering.
    ///
    /// On the store rather than on one view, because three screens need the same
    /// answer and the one that had it was the one where it mattered least.
    var failedConnections: [Connection] {
        connections.filter {
            if case .failed = $0.status { return true }
            return false
        }
    }
}
