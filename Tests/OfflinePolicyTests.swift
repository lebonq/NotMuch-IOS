import Foundation
import XCTest
@testable import NotMuchRustIOS

final class OfflinePolicyTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    // 2026-12-04 12:00 UTC
    private let now = Date(timeIntervalSince1970: 1_796_385_600)

    func testQueries() {
        var policy = OfflinePolicy()
        XCTAssertNil(policy.query(now: now, calendar: calendar))
        policy.window = .week
        XCTAssertEqual(policy.query(now: now, calendar: calendar), "date:2026-11-27..")
        policy.window = .month
        XCTAssertEqual(policy.query(now: now, calendar: calendar), "date:2026-11-04..")
        policy.window = .threeMonths
        XCTAssertEqual(policy.query(now: now, calendar: calendar), "date:2026-09-04..")
        policy.window = .custom(
            from: Date(timeIntervalSince1970: 1_796_385_600 - 86_400 * 10), to: now)
        XCTAssertEqual(policy.query(now: now, calendar: calendar), "date:2026-11-24..2026-12-04")
    }

    func testLimits() {
        var policy = OfflinePolicy()
        XCTAssertEqual(policy.maxEntries, 50)
        XCTAssertEqual(policy.maxBytes, 25 * 1024 * 1024)
        policy.window = .month
        policy.limitMB = 250
        XCTAssertEqual(policy.maxEntries, Int.max)
        XCTAssertEqual(policy.maxBytes, 250 * 1024 * 1024)
    }

    func testCodableRoundTrip() throws {
        var policy = OfflinePolicy()
        policy.window = .custom(from: now, to: now.addingTimeInterval(3600))
        policy.limitMB = 1000
        let data = try JSONEncoder().encode(policy)
        XCTAssertEqual(try JSONDecoder().decode(OfflinePolicy.self, from: data), policy)
    }
}
