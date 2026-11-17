import Foundation
import Testing
@testable import QuietCastCore

/// Home's greeting, moved from `HomeView` into Core so the Android Home asks
/// the same rule rather than keeping a copy of it.
@Suite("Home's greeting")
struct HomeGreetingTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        return calendar
    }

    private func at(_ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 16, hour: hour, minute: minute))!
    }

    @Test("The boundaries are noon and six in the evening", arguments: [
        (0, HomeGreeting.morning), (11, .morning), (12, .afternoon), (17, .afternoon), (18, .evening), (23, .evening),
    ])
    func boundaries(hour: Int, expected: HomeGreeting) {
        #expect(HomeGreeting(now: at(hour, 30), calendar: calendar) == expected)
    }

    @Test("The next change is the next boundary, midnight included")
    func nextChange() {
        #expect(HomeGreeting.secondsUntilNext(now: at(11, 0), calendar: calendar) == 3600)
        #expect(HomeGreeting.secondsUntilNext(now: at(17, 30), calendar: calendar) == 1800)
        #expect(HomeGreeting.secondsUntilNext(now: at(23, 0), calendar: calendar) == 3600)
    }

    @Test("Never less than a minute, so a clock change cannot spin the loop")
    func floored() {
        #expect(HomeGreeting.secondsUntilNext(now: at(11, 59).addingTimeInterval(50), calendar: calendar) == 60)
    }
}
