import SwiftUI
import QuietCastCore

/// The mark that separates a good rip from an ordinary one.
///
/// **Silence is the design.** Lossy files get nothing at all, which is what
/// makes a badge on the row above it mean something — a library where every row
/// carries a tag is a library where no row stands out. `AudioQuality.badgeLabel`
/// returns `nil` for lossy and for unknown, so this view disappears rather than
/// drawing an empty capsule.
///
/// Two weights, because two questions are being asked. *Lossless* is an outline:
/// noted, not celebrated. *Hi-res* is filled in the kind's accent, because it is
/// the one someone scanning a list is actually hunting for, and it carries the
/// numbers — "24/96" tells a collector more than the word does, and is narrower
/// in a row that also has to fit a track number, a title and a timecode.
///
/// Hue is never the only signal here, matching `QuietAccent`'s rule: the two
/// tiers differ in fill *and* in text, so they stay distinguishable in
/// greyscale and under any colour-vision deficiency.
struct QuietQualityBadge: View {
    private let tier: AudioQuality.Tier?
    private let label: String?
    private let surroundLabel: String?
    private let spokenLabel: String
    private let accent: QuietAccent
    private let hidesAtAccessibilitySizes: Bool

    /// One file. Says "24/96" for hi-res, "Lossless" for lossless, nothing at
    /// all for anything else.
    init(quality: AudioQuality?, accent: QuietAccent, style: Style = .compact) {
        self.accent = accent
        self.tier = quality?.tier
        self.label = switch style {
        case .compact: quality?.badgeLabel
        case .summary: quality?.summaryLabel
        }
        // Only on a row. In a header the detail line beside it already ends in
        // the channel layout, and saying "5.1" twice in one line reads as a bug.
        self.surroundLabel = style == .compact ? quality?.surroundLabel : nil
        var spoken = [quality?.accessibilityLabel].compactMap { $0 }
        if let surround = quality?.surroundLabel { spoken.append(String(localized: "\(surround) surround")) }
        self.spokenLabel = spoken.joined(separator: ", ")
        // A `.compact` badge is by definition in a row that is short of width;
        // a `.summary` one is in a header that has a whole line to itself.
        self.hidesAtAccessibilitySizes = style == .compact
    }

    /// A whole album or playlist, whose tier is the worst of its tracks — see
    /// `AudioQuality.collectionTier(of:)`. Always the word rather than numbers:
    /// a bit depth belongs to a file, not to a record.
    init(tier: AudioQuality.Tier?, accent: QuietAccent) {
        self.accent = accent
        self.tier = tier
        self.label = switch tier {
        case .hiRes: "Hi-Res"
        case .lossless: "Lossless"
        case .lossy, nil: nil
        }
        self.surroundLabel = nil
        self.spokenLabel = switch tier {
        case .hiRes: String(localized: "High resolution audio")
        case .lossless: String(localized: "Lossless audio")
        case .lossy, nil: ""
        }
        self.hidesAtAccessibilitySizes = false
    }

    enum Style {
        /// For a list row, beside a timecode.
        case compact
        /// For a header, where a word reads better than a ratio.
        case summary
    }

    /// Dropped from a list row at accessibility text sizes.
    ///
    /// A row already negotiates a track number, a two-line title, an offline
    /// mark and a timecode; at AX sizes every one of those is much wider and
    /// the title is what loses. The badge is the least of them — it is a
    /// refinement of information the row already carries, and the player shows
    /// the same fact in full, spelled out. This is a deliberate choice about
    /// what to spend width on rather than a layout accident.
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let label, let tier, !(hidesAtAccessibilitySizes && typeSize.isAccessibilitySize) {
            HStack(spacing: 4) {
                Text(label)
                if let surroundLabel {
                    // Multichannel, stated as the channel layout the server
                    // reported. Never "Atmos" — no server this app talks to has
                    // a field that would support the claim. See `AudioQuality`.
                    Text(surroundLabel)
                }
            }
            .font(QuietTypography.badge)
            .monospacedDigit()
            // **The badge is the rigid one; the title is what gives.** Both it
            // and the title are compressible `Text`s in one `HStack`, so
            // without this the row shrank the badge too and produced
            // "24-bit/48 k…" — a truncated unit being strictly worse than the
            // bare ratio this replaced. Safe here in a way the trap in
            // CLAUDE.md is not: this label is under a hundred points at badge
            // size, the title beside it truncates rather than refusing to
            // shrink, and at accessibility text sizes — the case where a fixed
            // width really could crowd a row out — the badge is not drawn at
            // all.
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(foreground(for: tier))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(background(for: tier))
            .overlay(border(for: tier))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenLabel)
        }
    }

    private func foreground(for tier: AudioQuality.Tier) -> Color {
        switch tier {
        case .hiRes: accent.colour
        case .lossless, .lossy: QuietColours.textSecondary
        }
    }

    @ViewBuilder
    private func background(for tier: AudioQuality.Tier) -> some View {
        switch tier {
        case .hiRes:
            Capsule().fill(accent.softColour)
        case .lossless, .lossy:
            Color.clear
        }
    }

    @ViewBuilder
    private func border(for tier: AudioQuality.Tier) -> some View {
        switch tier {
        case .hiRes:
            Capsule().strokeBorder(accent.colour.opacity(0.35), lineWidth: 0.5)
        case .lossless, .lossy:
            Capsule().strokeBorder(QuietColours.separator, lineWidth: 1)
        }
    }

}

#Preview("Tiers") {
    VStack(alignment: .leading, spacing: 12) {
        QuietQualityBadge(
            quality: AudioQuality(format: "flac", bitRateKbps: 2304, sampleRateHz: 96000, bitDepth: 24, channelCount: 2),
            accent: .music
        )
        QuietQualityBadge(
            quality: AudioQuality(format: "flac", bitRateKbps: 900, sampleRateHz: 44100, bitDepth: 16, channelCount: 2),
            accent: .music
        )
        QuietQualityBadge(
            quality: AudioQuality(format: "flac", bitRateKbps: 4600, sampleRateHz: 96000, bitDepth: 24, channelCount: 6),
            accent: .music
        )
        // Draws nothing, which is the point.
        QuietQualityBadge(
            quality: AudioQuality(format: "mp3", bitRateKbps: 320, sampleRateHz: 44100, channelCount: 2),
            accent: .music
        )
    }
    .padding()
}
