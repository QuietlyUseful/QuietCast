import SwiftUI
import QuietCastCore

/// The two controls that sit between the Library's title and its content: which
/// kind you are browsing, and how that kind is sliced.
///
/// Two rows rather than one menu because they answer different questions. The
/// kind is where you are — it changes the whole screen, and the segmented
/// control makes all of it visible at once. The filter is how you are looking,
/// which is a longer and kind-specific list, so it scrolls.
struct LibraryFilterBar: View {
    let tabs: [LibraryTab]
    let filters: [LibraryFilter]
    @Binding var tab: LibraryTab
    @Binding var filter: LibraryFilter

    var body: some View {
        VStack(spacing: 10) {
            // One connected server means one possible answer, and a segmented
            // control with a single segment is furniture.
            if tabs.count > 1 {
                Picker("Library", selection: $tab) {
                    ForEach(tabs) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20)
                .quietHaptic(.selection, on: tab)
            }

            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(filters) { option in
                        LibraryFilterChip(
                            title: option.title,
                            accent: QuietAccent(tab.kind),
                            isSelected: option == filter
                        ) {
                            filter = option
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
            .scrollIndicators(.hidden)
            // The chips are one control: reading eleven separate buttons is not
            // how anyone navigates this.
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Filter \(tab.title)")
        }
        // The chips now carry their own vertical padding to reach 44pt, so the
        // bar gives back what they added rather than growing by it.
        .padding(.top, 10)
        .padding(.bottom, 4)
        .background(QuietColours.background)
    }
}

private struct LibraryFilterChip: View {
    let title: String
    let accent: QuietAccent
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button {
            // These chips change the whole screen beneath them, which is exactly
            // the kind of state change a selection haptic is for.
            QuietHaptics.selection.play()
            action()
        } label: {
            Text(title)
                .font(QuietTypography.itemSubtitle.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? accent.colour : QuietColours.textSecondary)
                .padding(.horizontal, 14)
                // The chip drew at about 32pt tall. It keeps that look, but the
                // tappable area is padded out to the 44pt floor rather than
                // leaving a row of undersized targets across the top of Library.
                .frame(minHeight: 32)
                .contentShape(Capsule(style: .continuous))
                .background {
                    Capsule(style: .continuous)
                        .fill(isSelected ? accent.softColour : QuietColours.surface)
                }
                .overlay {
                    // Selection cannot rest on hue alone.
                    Capsule(style: .continuous)
                        .strokeBorder(isSelected ? accent.colour.opacity(0.6) : .clear, lineWidth: 1)
                }
                .padding(.vertical, (QuietGlass.minimumHitTarget - 32) / 2)
        }
        .buttonStyle(.quietPress)
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isSelected)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}
