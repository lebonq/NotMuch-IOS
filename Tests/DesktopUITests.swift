import XCTest
@testable import NotMuchRustIOS

final class DesktopUITests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }
    private let now = Date(timeIntervalSince1970: 1_700_000_000 + 0) // 2023-11-14 22:13 UTC

    func testBoundaries() {
        let startOfToday = calendar.startOfDay(for: now)
        XCTAssertEqual(MailSections.section(for: startOfToday, now: now, calendar: calendar), "TODAY")
        XCTAssertEqual(MailSections.section(for: startOfToday.addingTimeInterval(-1), now: now, calendar: calendar), "YESTERDAY")
        XCTAssertEqual(MailSections.section(for: startOfToday.addingTimeInterval(-86_400 - 1), now: now, calendar: calendar), "OLDER")
        XCTAssertEqual(MailSections.section(for: nil, now: now, calendar: calendar), "OLDER")
    }

    func testGroupKeepsOrder() {
        let today = now
        let old = now.addingTimeInterval(-10 * 86_400)
        let items: [(Int, Date?)] = [(1, today), (2, today), (3, old), (4, nil), (5, today)]
        let groups = MailSections.group(items, date: { $0.1 }, now: now, calendar: calendar)
        XCTAssertEqual(groups.map { $0.title }, ["TODAY", "OLDER", "TODAY"])
        XCTAssertEqual(groups.map { $0.items.map { $0.0 } }, [[1, 2], [3, 4], [5]])
    }
}

final class TriStateTests: XCTestCase {
    func testComputesOffOnMixed() {
        let sets: [Set<String>] = [["a", "b"], ["a"], []]
        XCTAssertEqual(TriState.compute(tag: "a", in: sets), .mixed)
        XCTAssertEqual(TriState.compute(tag: "z", in: sets), .off)
        XCTAssertEqual(TriState.compute(tag: "a", in: [["a"], ["a", "b"]]), .on)
        XCTAssertEqual(TriState.compute(tag: "a", in: []), .off)
    }

    func testTapTogglesMixedToOn() {
        XCTAssertEqual(TriState.mixed.toggled, .on)
        XCTAssertEqual(TriState.on.toggled, .off)
        XCTAssertEqual(TriState.off.toggled, .on)
    }
}
