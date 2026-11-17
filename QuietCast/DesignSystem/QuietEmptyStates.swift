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
    /// What it says and which button it offers: Core's, so Android's says
    /// the same.
    let notice: ServerFailureNotice
    /// Asks for the password again.
    let onSignIn: () -> Void
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(QuietColours.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.title)
                    .font(QuietTypography.itemTitle)
                    .foregroundStyle(QuietColours.textPrimary)
                Text(notice.message)
                    .font(QuietTypography.caption)
                    .foregroundStyle(QuietColours.textSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Button(notice.actionTitle) {
                // Straight to *this* server's page. The banner names the server;
                // asking which one on the next screen is a tap that answers a
                // question the user already answered by tapping.
                if notice.needsSignIn { onSignIn() } else { onRetry() }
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
}
