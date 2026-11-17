import Foundation
import Testing
@testable import QuietCastCore

/// Lengths and relative dates in words, on both platforms: Android's has no
/// `RelativeDateTimeFormatter` and uses swift-foundation's format style.
@Suite("Lengths and dates in words")
struct LengthTextTests {

    @Test("A length is hours and minutes, or minutes alone")
    func lengths() {
        #expect(TimeInterval(4_800).formattedDuration.contains("1"))
        #expect(TimeInterval(4_800).formattedDuration.contains("20"))
        #expect(TimeInterval(2_940).formattedDuration.contains("49"))
        #expect(!TimeInterval(2_940).formattedDuration.contains("0h"))
    }

    /// Asserted by the number, not the words, which follow the language
    /// (§3.61: a test that runs in one language is asserting that language).
    @Test("A date two hours ago says two of something, in the past")
    func relativeDate() {
        let text = Date(timeIntervalSinceNow: -2 * 3_600 - 60).relativeDescription
        #expect(!text.isEmpty)
        #expect(text.contains("2") || text.contains("٢"))
    }
}
