import XCTest
@testable import NotMuchRustIOS

final class CorrespondentSuggestionsTests: XCTestCase {
    typealias C = CorrespondentSuggestions

    private func book() -> ContactBook {
        ContactBook(entries: [
            .init(name: "Alice Martin", email: "alice@example.test", additionalEmails: ["al.work@example.test"]),
            .init(name: "Bob", email: "bob@example.test", additionalEmails: nil),
        ], groups: [:])
    }

    func testTokenDetection() {
        let token = C.activeToken(in: "tag:x -to:Al")
        XCTAssertEqual(token?.direction, .to)
        XCTAssertEqual(token?.negated, true)
        XCTAssertEqual(token?.prefix, "Al")
        XCTAssertEqual(C.activeToken(in: "FROM:")?.direction, .from)
        XCTAssertNil(C.activeToken(in: "from:a "))
        XCTAssertNil(C.activeToken(in: "tag:from"))
        XCTAssertEqual(C.activeToken(in: "from:\"a b")?.prefix, "a b")
    }

    func testReplaceKeepsRestAndQuotes() {
        let query = "tag:x -from:al"
        let token = C.activeToken(in: query)!
        XCTAssertEqual(
            C.replace(token, in: query, with: "alice@example.test"),
            "tag:x -from:" + LabelContract.quoted("alice@example.test") + " "
        )
    }

    func testRequestBodyValidation() throws {
        let data = try XCTUnwrap(C.requestBody(direction: .to, text: "al"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["direction"] as? String, "to")
        XCTAssertEqual(json["text"] as? String, "al")
        XCTAssertEqual(json["limit"] as? Int, 20)
        XCTAssertTrue(json["account"] is NSNull)
        XCTAssertNil(C.requestBody(direction: .from, text: String(repeating: "a", count: 201)))
        XCTAssertNil(C.requestBody(direction: .from, text: "a\nb"))
    }

    func testDecode() {
        let json = #"{"correspondents":[{"name":null,"address":"a@example.test","count":3,"last":1704189600}]}"#
        XCTAssertEqual(C.decode(Data(json.utf8))?.first?.count, 3)
        XCTAssertNil(C.decode(Data("{}".utf8)))
    }

    func testContactsMatchNameOrAnyAddress() {
        XCTAssertEqual(C.merge(book: book(), server: [], text: "ALICE").contacts.count, 2)
        let byAddress = C.merge(book: book(), server: [], text: "al.work").contacts
        XCTAssertEqual(byAddress.map(\.address), ["al.work@example.test"])
        XCTAssertEqual(C.merge(book: book(), server: [], text: "").contacts.count, 3)
        XCTAssertTrue(C.merge(book: book(), server: [], text: "zzz").isEmpty)
    }

    func testServerRowsExcludeContactsAndContactsGetCounts() {
        let server = [
            C.Correspondent(name: "Alice", address: "Alice@Example.test", count: 5, last: 1_704_189_600),
            C.Correspondent(name: nil, address: "carol@example.test", count: 2, last: 1_704_000_000),
        ]
        let result = C.merge(book: book(), server: server, text: "a")
        XCTAssertEqual(result.server.map(\.address), ["carol@example.test"])
        let alice = result.contacts.first { $0.address == "alice@example.test" }
        XCTAssertEqual(alice?.count, 5)
        XCTAssertNotNil(alice?.last)
        XCTAssertNil(result.contacts.first { $0.address == "bob@example.test" }?.count)
        XCTAssertEqual(result.contacts.first?.address, "alice@example.test")
    }

    func testCapsAtTwentyRows() {
        let server = (0..<30).map { C.Correspondent(name: nil, address: "p\($0)@example.test", count: 30 - $0, last: 0) }
        let result = C.merge(book: book(), server: server, text: "")
        XCTAssertEqual(result.all.count, 20)
        XCTAssertEqual(result.contacts.count, 3)
        XCTAssertEqual(result.server.first?.address, "p0@example.test")
    }

    func testInitials() {
        XCTAssertEqual(C.initials(name: "Alice Martin", address: "x@example.test"), "AM")
        XCTAssertEqual(C.initials(name: "bob", address: "x@example.test"), "B")
        XCTAssertEqual(C.initials(name: nil, address: "zed@example.test"), "Z")
        XCTAssertEqual(C.initials(name: "", address: "@"), "?")
    }

    func testDateLabels() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 12))!
        func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
            calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 3))!
        }
        XCTAssertEqual(C.dateLabel(day(2026, 12, 7), now: now, calendar: calendar), "Today")
        XCTAssertEqual(C.dateLabel(day(2026, 12, 6), now: now, calendar: calendar), "Yesterday")
        XCTAssertEqual(C.dateLabel(day(2026, 11, 6), now: now, calendar: calendar), "6 Nov")
        XCTAssertEqual(C.dateLabel(day(2025, 11, 6), now: now, calendar: calendar), "6 Nov 2025")
        let row = C.Row(name: nil, address: "a@example.test", count: 3, last: day(2026, 12, 7))
        XCTAssertEqual(C.trailing(row, now: now, calendar: calendar), "3 \u{00B7} Today")
        let bare = C.Row(name: nil, address: "a@example.test", count: nil, last: nil)
        XCTAssertNil(C.trailing(bare, now: now, calendar: calendar))
    }

    func testRowIdentityIgnoresCase() {
        let a = C.Row(name: nil, address: "A@Example.test", count: nil, last: nil)
        let b = C.Row(name: nil, address: "a@example.test", count: nil, last: nil)
        XCTAssertEqual(a.id, b.id)
    }
}
