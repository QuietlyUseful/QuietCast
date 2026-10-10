import SwiftUI
import QuietCastCore

enum SettingsDestination: Hashable {
    case downloads
    case privacy
    case storage
    case listening
    case podcasts
    case help
    case about
    case pro
}



struct SettingsSummaryRow: View {
    /// **`LocalizedStringKey`, not `String`.** `Text(aString)` uses the
    /// verbatim initialiser: it does not localise, and — worse — the string
    /// extractor never sees the literal at the call site, so the string is
    /// silently absent from the catalogue rather than present and untranslated.
    /// Changing the parameter type localises thirty call sites at once and
    /// makes every one of them extractable.
    ///
    /// `subtitle` stays a `String` deliberately: several call sites build it at
    /// runtime from the listener's own settings, and a `LocalizedStringKey`
    /// made from an interpolated value looks up a key that cannot exist.
    let title: LocalizedStringKey
    let subtitle: String
    let systemImage: String
    var iconColour: Color = Color(.systemGray)
    /// Draws the disclosure chevron a `NavigationLink` supplies for itself.
    ///
    /// "Servers" is presented as a sheet rather than pushed — Settings is
    /// itself a sheet, so it cannot ask the root for a second one — and it was
    /// therefore the only row in the list with no chevron, while behaving
    /// exactly like the rows that had one. Whether a row is a push or a
    /// presentation is an implementation detail; that it leads somewhere is
    /// not.
    var showsChevron: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.headline)
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(iconColour, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(QuietColours.textPrimary)
                Text(subtitle)
                    .font(QuietTypography.caption)
                    .foregroundStyle(QuietColours.textSecondary)
                    .lineLimit(2)
            }

            if showsChevron {
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(QuietColours.textTertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 4)
        .quietTappableRow()
    }
}



struct HelpDisclosureRow: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        DisclosureGroup {
            Text(detail)
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        } label: {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(QuietColours.textPrimary)
        }
        .padding(.vertical, 4)
    }
}



struct SettingsTextRow: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(QuietColours.textPrimary)
            Text(detail)
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
    }
}



extension View {
    /// `LocalizedStringKey`, not `String`: `navigationTitle` with a `String`
    /// is verbatim, so every Settings page kept its English title in every
    /// language. Fixed at the type, so a new page cannot reintroduce it.
    func quietSettingsScreen(title: LocalizedStringKey) -> some View {
        listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(QuietColours.background.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}
