import SwiftUI
import QuietCastCore

/// The A to Z rail beside a long list: Core's `AlphabetIndex` says which
/// letters and where each begins; a finger on the rail jumps the list.
///
/// A drag anywhere on the rail picks by its fraction of the rail's height,
/// not by which letter is under the finger, so it works the same at any
/// text size, and the type is capped so twenty-seven letters still fit a
/// 6.1 inch screen at the largest accessibility size. Each letter is also a
/// button, for VoiceOver and for a tap.
struct QuietLetterRail: View {
    let index: AlphabetIndex
    let accent: Color
    let onJump: (Int) -> Void

    @State private var lastPosition: Int?

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                ForEach(Array(index.marks.enumerated()), id: \.offset) { _, mark in
                    Button {
                        jump(to: mark.position)
                    } label: {
                        Text(verbatim: mark.letter)
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .minimumScaleFactor(0.5)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: mark.letter))
                }
            }
            .foregroundStyle(accent)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let fraction = max(0, min(1, value.location.y / max(geometry.size.height, 1)))
                        if let position = index.position(atFraction: fraction) { jump(to: position) }
                    }
                    .onEnded { _ in lastPosition = nil }
            )
        }
        .frame(width: 24)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.trailing, 2)
        .dynamicTypeSize(...DynamicTypeSize.large)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Jump to letter")
    }

    private func jump(to position: Int) {
        guard position != lastPosition else { return }
        lastPosition = position
        QuietHaptics.selection.play()
        onJump(position)
    }
}
