import Testing
import UIKit
@testable import QuietCastCore

/// Every CarPlay category row has an icon that exists (developer's photos,
/// 2026-09-27: only Downloaded had one, drawn as an empty dark circle, which
/// set that row in from all the others). A symbol name that does not resolve
/// would leave the same gap on the row that carries it.
struct CarPlayCategorySymbolTests {
    @Test("Every category on every tab names a real symbol", arguments: CarPlayTab.allCases)
    func everyCategoryHasASymbol(tab: CarPlayTab) {
        for category in CarPlayContent.categories(for: tab) {
            #expect(UIImage(systemName: category.symbolName) != nil, "\(category.title) has no symbol")
        }
    }

    /// One book beside every Books row said nothing (CarPlay simulator,
    /// 2026-09-27): each row gets its own.
    @Test("No two categories on a tab share an icon", arguments: CarPlayTab.allCases)
    func symbolsAreDistinct(tab: CarPlayTab) {
        let symbols = CarPlayContent.categories(for: tab).map(\.symbolName)
        #expect(Set(symbols).count == symbols.count, "\(tab) repeats \(symbols)")
    }
}
