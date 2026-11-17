import Foundation

/// The A to Z rail beside a long list: which letters it holds and where each
/// begins. Decided once, for iOS's rail and Android's alike.
///
/// A big library's Artists list was one long page with no way to the middle
/// of it (the tester, 2026-10-25). The letter is the title's first letter
/// with its accents folded ("Édith" files under E), uppercased in the
/// listener's locale; anything that is not a letter ("...And You Will Know
/// Us", "2Pac") files under `other`, at the end, where Apple Music puts it.
public struct AlphabetIndex: Equatable, Sendable {
    public struct Mark: Equatable, Sendable {
        /// The letter as drawn, or `AlphabetIndex.other`.
        public let letter: String
        /// The first row filed under it.
        public let position: Int
    }

    public static let other = "#"

    /// The marks, in the list's order; empty for a list too short to need
    /// one (`minimumCount`).
    public let marks: [Mark]

    /// Below this many rows the rail is clutter, not a shortcut: twenty is
    /// five screens of a grid, where a drag beats a scroll.
    public static let minimumCount = 20

    public init(titles: [String], locale: Locale = .autoupdatingCurrent) {
        guard titles.count >= Self.minimumCount else {
            marks = []
            return
        }
        var marks: [Mark] = []
        var seen: Set<String> = []
        var firstOther: Int?
        for (position, title) in titles.enumerated() {
            let letter = Self.letter(of: title, locale: locale)
            if letter == Self.other {
                if firstOther == nil { firstOther = position }
                continue
            }
            if seen.insert(letter).inserted {
                marks.append(Mark(letter: letter, position: position))
            }
        }
        if let firstOther { marks.append(Mark(letter: Self.other, position: firstOther)) }
        self.marks = marks
    }

    /// The letter `title` files under. A leading English article is skipped
    /// ("The Lantern Works" is under L): Navidrome orders its index by the
    /// sort name, which drops it, and the rail follows the list it is
    /// beside; on the demo server "T" sat between J and K until it did.
    public static func letter(of title: String, locale: Locale = .autoupdatingCurrent) -> String {
        var folded = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: locale)
            .trimmingCharacters(in: .whitespaces)
        for article in ["the ", "a ", "an "] where folded.hasPrefix(article) && folded.count > article.count {
            folded = String(folded.dropFirst(article.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        guard let first = folded.unicodeScalars.first(where: { !$0.properties.isWhitespace }),
              first.properties.isAlphabetic
        else { return other }
        return String(first).uppercased(with: locale)
    }

    /// The row a drag at `fraction` of the rail's height (0 at the top)
    /// should jump to: the nearest mark's. The finger decides, not the
    /// letters' sizes, so the rail works the same at any text size.
    public func position(atFraction fraction: Double) -> Int? {
        guard !marks.isEmpty else { return nil }
        let index = Int((fraction * Double(marks.count)).rounded(.down))
        return marks[max(0, min(marks.count - 1, index))].position
    }

    /// Whether a Library list gets the rail: Artists, whose whole index the
    /// server hands over in one response, so every letter is reachable.
    public static func offers(filter: LibraryFilter) -> Bool {
        filter == .artists
    }
}
