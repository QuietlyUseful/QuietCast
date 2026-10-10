import QuietCastCore
import SwiftUI

/// A song's lyrics, following the song when the server has timings for them.
///
/// Synced lyrics highlight the line being sung and keep it in view, and a tap
/// on a line moves the song there, which is how Apple Music and Spotify both
/// behave. Plain lyrics are simply the text. Never offered in the car.
struct LyricsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let controller: PlaybackController
    let lyrics: Lyrics
    let accent: Color

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: QuietMetrics.Spacing.section) {
                        ForEach(Array(lyrics.lines.enumerated()), id: \.offset) { index, line in
                            lineView(line, index: index)
                                .id(index)
                        }
                    }
                    .padding(.horizontal, QuietMetrics.screenInset)
                    .padding(.vertical, 40)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: currentIndex) { _, index in
                    guard let index else { return }
                    withAnimation(.easeInOut(duration: 0.35)) {
                        reader.scrollTo(index, anchor: .center)
                    }
                }
                .onAppear {
                    if let currentIndex { reader.scrollTo(currentIndex, anchor: .center) }
                }
            }
            .background(QuietColours.background.ignoresSafeArea())
            .navigationTitle(controller.item?.title ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var currentIndex: Int? {
        lyrics.currentLineIndex(at: controller.itemTime)
    }

    @ViewBuilder
    private func lineView(_ line: Lyrics.Line, index: Int) -> some View {
        let isCurrent = index == currentIndex
        let text = Text(line.text.isEmpty ? " " : line.text)
            .font(lyrics.isSynced ? QuietTypography.subtitle : QuietTypography.body)
            .foregroundStyle(
                !lyrics.isSynced || isCurrent ? QuietColours.textPrimary : QuietColours.textSecondary
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentTransition(.opacity)

        if let start = line.start {
            Button {
                QuietHaptics.selection.play()
                controller.seek(to: start)
            } label: { text }
            .buttonStyle(.plain)
            .accessibilityHint("Plays from this line.")
        } else {
            text
        }
    }
}
