import SwiftUI
import QuietCastCore

/// Where the small print lives. One place, so the paywall and About cannot
/// point at different pages, and `nil`-checked where they are used, because a
/// shipping build has no force-unwrapped `URL(string:)` anywhere.
///
/// **All three were 404 until 2026-10-02**, when the pages were published;
/// the sources are in `docs/website/`. The support page is the parent of the
/// other two, so its address is `/quietcast/`: this said `/quietcast/support`,
/// a page that has never existed, and was saved from being a dead link only
/// by nothing using it.
enum QuietLinks {
    /// The same URL entered in App Store Connect's Privacy Policy field.
    static let privacy = URL(string: "https://quietlyuseful.co.uk/quietcast/privacy")
    static let terms = URL(string: "https://quietlyuseful.co.uk/quietcast/terms")
    /// The same URL entered in App Store Connect's Support URL field.
    static let support = URL(string: "https://quietlyuseful.co.uk/quietcast/")
}

extension ProFeature {
    var title: LocalizedStringKey {
        switch self {
        case .downloads: "Download as much as you like"
        case .automaticDownloads: "What's next, already there"
        case .carPlayLibrary: "Your whole library in the car"
        }
    }

    var detail: LocalizedStringKey {
        switch self {
        case .downloads:
            "Albums, playlists, books and episodes kept on this iPhone, for the train, the plane and anywhere with no signal."
        case .automaticDownloads:
            "New podcast episodes as they come out, and the book or show you are part way through with what follows it, downloaded before you leave the house."
        case .carPlayLibrary:
            "Browse your music, books and podcasts from CarPlay. Carrying on with what you were playing is free."
        }
    }

    var symbolName: String {
        switch self {
        case .downloads: "arrow.down.circle.fill"
        case .automaticDownloads: "sparkles"
        case .carPlayLibrary: "car.fill"
        }
    }
}

/// QuietCast Pro as a sheet: what a refused download, or the Downloads tab,
/// raises.
struct ProSheet: View {
    @Environment(\.dismiss) private var dismiss
    /// What the listener was reaching for, shown first.
    var reason: ProFeature?
    /// Offered unasked, after the first server connects: "Not now", in words,
    /// so nobody has to find a close icon to decline.
    var isIntroduction = false

    var body: some View {
        NavigationStack {
            ProContent(reason: reason, onUnlocked: { dismiss() })
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        if isIntroduction {
                            Button("Not now") { dismiss() }
                        } else {
                            Button {
                                dismiss()
                            } label: {
                                Image(systemName: "xmark")
                            }
                            .accessibilityLabel("Close")
                        }
                    }
                }
        }
    }
}

/// The one thing QuietCast sells, said plainly.
///
/// Three benefits, one price, one button, and what stays free said as
/// prominently as what does not. No countdown, no "most popular", no second
/// tier: there is one product and it is bought once.
struct ProContent: View {
    @Environment(ProStore.self) private var pro
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize

    var reason: ProFeature?
    /// Called once when ownership arrives while this is on screen, so a sheet
    /// can put itself away. A pushed page passes nothing and simply changes to
    /// its thank-you state.
    var onUnlocked: (() -> Void)?

    /// How far above the pinned button the page fades into the ground.
    private static let fadeHeight: CGFloat = 28

    /// The purchase is pinned under the list while it is small enough to
    /// leave the list room. At the accessibility sizes it is the end of the
    /// page instead, at full size: pinned, it was capped, and the button's
    /// own words stopped growing at about 165%, where Apple asks that buying,
    /// as a common task, still works at 200%.
    private var pinsPurchase: Bool { !typeSize.isAccessibilitySize }

    var body: some View {
        ScrollView {
            VStack(spacing: QuietMetrics.Spacing.shelf) {
                header
                VStack(spacing: QuietMetrics.Spacing.row) {
                    benefits
                    familySharing
                }
                freeForGood
                if !pinsPurchase {
                    purchaseBar
                }
            }
            .padding(.horizontal, QuietMetrics.screenInset)
            .padding(.top, 4)
            .padding(.bottom, pinsPurchase ? 12 : 24)
        }
        // A page that fits does not move, so nothing is ever drawn under the
        // bar above it or the button below it on the phones it fits.
        .scrollBounceBehavior(.basedOnSize)
        .background(QuietColours.background.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if pinsPurchase {
                purchaseBar
                    .padding(.horizontal, QuietMetrics.screenInset)
                    .padding(.top, pro.isPro ? 18 : QuietMetrics.Spacing.row)
                    .padding(.bottom, pro.isPro ? 18 : 4)
                    .frame(maxWidth: .infinity)
                    .background(QuietColours.background.ignoresSafeArea(edges: .bottom))
                    // Where the page is longer than the phone, it fades out
                    // above the button. The bar had a hard top edge, and on a
                    // 6.3 inch phone that edge ran through the middle of
                    // "Free, for good": the tops of its letters and nothing
                    // else (seen in both appearances, 2026-12-27).
                    .overlay(alignment: .top) {
                        LinearGradient(
                            colors: [QuietColours.background.opacity(0), QuietColours.background],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: Self.fadeHeight)
                        .offset(y: -Self.fadeHeight)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
            }
        }
        // The mark, in the bar. It was the first 80 points of the page, which
        // is what pushed "Free, for good" under the button; and it scrolled,
        // so at the foot of the page it was cut in half by the top of the
        // sheet, behind the back button. In the bar it does neither.
        .toolbar {
            ToolbarItem(placement: .principal) {
                Image("LaunchLogo")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(QuietColours.accent)
                    .frame(width: 34, height: 34)
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: pro.isPro) { _, isPro in
            guard isPro else { return }
            QuietHaptics.success.play()
            onUnlocked?()
        }
        .onDisappear { pro.dismissError() }
        // The price, if there was no connection to fetch it with at launch.
        .task { await pro.loadProduct() }
    }

    // MARK: - Pieces

    private var header: some View {
        VStack(spacing: QuietMetrics.Spacing.row) {
            Text("QuietCast Pro")
                .font(QuietTypography.largeTitle)
                .foregroundStyle(QuietColours.textPrimary)
                .multilineTextAlignment(.center)

            Text(pro.isPro ? "Unlocked. Thank you for supporting QuietCast." : "Pay once. Yours for good. No subscription.")
                .font(QuietTypography.body)
                .foregroundStyle(QuietColours.textSecondary)
                .multilineTextAlignment(.center)

            if pro.saysAllowanceSpent(reaching: reason) {
                Text("You have used your three free downloads. Streaming stays free.")
                    .font(QuietTypography.itemSubtitle)
                    .foregroundStyle(QuietColours.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var benefits: some View {
        VStack(alignment: .leading, spacing: QuietMetrics.Spacing.section) {
            ForEach(ProStore.features(leading: reason)) { feature in
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: feature.symbolName)
                        .font(.title3)
                        .foregroundStyle(QuietColours.accent)
                        .frame(width: 30)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(feature.title)
                            .font(QuietTypography.itemTitle)
                            .foregroundStyle(QuietColours.textPrimary)
                        Text(feature.detail)
                            .font(QuietTypography.itemSubtitle)
                            .foregroundStyle(QuietColours.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(QuietMetrics.Spacing.section)
        .frame(maxWidth: .infinity, alignment: .leading)
        .quietCard()
    }

    /// Said only when the App Store says it. Family Sharing is switched on
    /// for the product in App Store Connect, and a line promising it here
    /// while it is off there would be a claim about a purchase that is false.
    @ViewBuilder
    private var familySharing: some View {
        if pro.product?.isFamilyShareable == true {
            Label("One purchase covers your Family Sharing group", systemImage: "person.2.fill")
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
        }
    }

    /// What nobody is being asked to pay for. On the paywall on purpose: the
    /// first question a listener has at a price is "what do I lose if I
    /// don't", and the honest answer here is nothing they have now.
    private var freeForGood: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Free, for good")
                .font(QuietTypography.itemTitle)
                .foregroundStyle(QuietColours.textPrimary)
            Text("Streaming everything on your servers, on your iPhone, the Lock Screen, AirPlay and Apple Watch. Your first three downloads. Carrying on in the car with whatever you were playing.")
                .font(QuietTypography.itemSubtitle)
                .foregroundStyle(QuietColours.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var purchaseBar: some View {
        if pro.isPro {
            Label("QuietCast Pro is unlocked", systemImage: "checkmark.seal.fill")
                .font(QuietTypography.itemTitle)
                .foregroundStyle(QuietColours.success)
                .frame(maxWidth: .infinity)
        } else {
            VStack(spacing: QuietMetrics.Spacing.row) {
                ProPurchaseStatus(notice: pro.notice)
                    .multilineTextAlignment(.center)

                Button {
                    Task { await pro.purchase() }
                } label: {
                    Group {
                        if pro.state == .working {
                            ProgressView()
                        } else if let price = pro.product?.displayPrice {
                            Text("Unlock Pro for \(price)")
                        } else {
                            Text("Unlock Pro")
                        }
                    }
                    .font(QuietTypography.section)
                    .frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.glassProminent)
                // Not until there is a price on it (AR10).
                .disabled(!pro.canPurchase)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: QuietMetrics.Spacing.section) { smallPrint }
                    VStack(spacing: QuietMetrics.Spacing.tight) { smallPrint }
                }
                .font(QuietTypography.caption)
                .foregroundStyle(QuietColours.textSecondary)
                .buttonStyle(.plain)
                // One line each while pinned, where height is the list's;
                // free to wrap once the bar is part of the page.
                .lineLimit(pinsPurchase ? 1 : nil)
            }
        }
    }

    @ViewBuilder
    private var smallPrint: some View {
        Button("Restore purchase") {
            Task { await pro.restore() }
        }
        .modifier(SmallPrintTarget(isPinned: pinsPurchase))
        if let terms = QuietLinks.terms {
            Button("Terms") { openURL(terms) }
                .modifier(SmallPrintTarget(isPinned: pinsPurchase))
        }
        if let privacy = QuietLinks.privacy {
            Button("Privacy") { openURL(privacy) }
                .modifier(SmallPrintTarget(isPinned: pinsPurchase))
        }
    }
}

/// A line of small print that is 44 points to a finger and to VoiceOver.
///
/// Pinned under the button it is drawn at the height of its words, and the
/// target reaches **down**, into the strip beside the home indicator where
/// nothing else takes a tap: laid out 44 points tall, the three links cost
/// the page a line of "Free, for good". Never upwards, where the purchase
/// button is (state-of-the-app §3.72). As part of the page, at the
/// accessibility sizes, it is simply 44 points tall.
private struct SmallPrintTarget: ViewModifier {
    let isPinned: Bool

    func body(content: Content) -> some View {
        if isPinned {
            content
                .padding(.vertical, 6)
                .contentShape([.interaction, .accessibility], DownwardTargetShape())
        } else {
            content.frame(minHeight: QuietGlass.minimumHitTarget)
        }
    }
}

/// A view's rectangle, at least the minimum target wide about its middle and
/// tall from its top edge down.
private struct DownwardTargetShape: Shape {
    func path(in rect: CGRect) -> Path {
        let width = max(rect.width, QuietGlass.minimumHitTarget)
        let height = max(rect.height, QuietGlass.minimumHitTarget)
        return Path(CGRect(x: rect.midX - width / 2, y: rect.minY, width: width, height: height))
    }
}

/// What the App Store said about the last attempt, where there is something
/// to say. Its own view so the paywall and Settings cannot word it
/// differently.
struct ProPurchaseStatus: View {
    let notice: ProStore.Notice?

    var body: some View {
        switch notice {
        case .failed:
            // Makes no claim about money. A purchase whose receipt did not
            // verify lands here too, and "nothing was charged" would be a
            // sentence about someone's bank account that this app cannot know.
            message("That did not go through. Try again in a moment. If you have already paid, Restore purchase will find it.", isProblem: true)
        case .pending:
            message("Waiting for approval. Pro unlocks as soon as it is given.", isProblem: false)
        case .nothingToRestore:
            message("No earlier purchase was found for this Apple Account.", isProblem: false)
        case .storeUnreachable:
            message("The App Store can't be reached at the moment.", isProblem: false)
        case nil:
            EmptyView()
        }
    }

    private func message(_ text: LocalizedStringKey, isProblem: Bool) -> some View {
        Text(text)
            .font(QuietTypography.caption)
            .foregroundStyle(isProblem ? QuietColours.destructive : QuietColours.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
