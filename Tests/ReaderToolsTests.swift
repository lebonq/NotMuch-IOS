import Foundation
import XCTest
@testable import NotMuchRustIOS

final class ReaderToolsTests: XCTestCase {
    private let request = MoveRequest(
        copies: [CopyReference(messageId: "m1", copyId: "c1"), CopyReference(messageId: "m1", copyId: "c2")],
        destinationID: "folder-a", revision: "uuid:42"
    )

    func testMoveRequestEncodesSnakeCaseWithoutPaths() throws {
        let data = try MailServer.json(request)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"kind\":\"move\""))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["copies", "kind", "destination_id", "expected_revision"])
        XCTAssertEqual(object["destination_id"] as? String, "folder-a")
        XCTAssertEqual(object["expected_revision"] as? String, "uuid:42")
        let copies = try XCTUnwrap(object["copies"] as? [[String: Any]])
        XCTAssertEqual(copies.count, 2)
        for copy in copies { XCTAssertEqual(Set(copy.keys), ["message_id", "copy_id"]) }
        XCTAssertFalse(text.contains("path"))
    }

    private func operation(state: String, items: [(String, String, String?)], error: String? = nil) throws
        -> (FileOperation, [FileOperation.Item]) {
        let list = items.map { item -> String in
            let failure = item.2.map { "\"\($0)\"" } ?? "null"
            return "{\"copy_id\":\"\(item.0)\",\"message_id\":\"m1\",\"state\":\"\(item.1)\",\"error\":\(failure)}"
        }.joined(separator: ",")
        let failure = error.map { "\"\($0)\"" } ?? "null"
        let json = "{\"id\":\"op\",\"kind\":\"file-operations\",\"state\":\"\(state)\","
            + "\"result\":{\"items\":[\(list)],\"total_items\":\(items.count),\"next_offset\":null},\"error\":\(failure)}"
        let decoded = try MailServer.decode(FileOperation.self, from: Data(json.utf8))
        return (decoded, decoded.result?.items ?? [])
    }

    func testProvesCompletionOnlyForExactSuccess() throws {
        let done = [("c1", "done", nil as String?), ("c2", "done", nil as String?)]
        var result = try operation(state: "succeeded", items: done)
        XCTAssertTrue(result.0.provesCompletion(of: request, items: result.1))

        result = try operation(state: "partial", items: done)
        XCTAssertFalse(result.0.provesCompletion(of: request, items: result.1))

        result = try operation(state: "needs_review", items: done)
        XCTAssertFalse(result.0.provesCompletion(of: request, items: result.1))

        result = try operation(state: "succeeded", items: [("c1", "done", nil)])
        XCTAssertFalse(result.0.provesCompletion(of: request, items: result.1))

        result = try operation(state: "succeeded", items: done + [("c3", "done", nil)])
        XCTAssertFalse(result.0.provesCompletion(of: request, items: result.1))

        result = try operation(state: "succeeded", items: [("c1", "done", nil), ("c9", "done", nil)])
        XCTAssertFalse(result.0.provesCompletion(of: request, items: result.1))

        result = try operation(state: "succeeded", items: [("c1", "done", nil), ("c2", "failed", nil)])
        XCTAssertFalse(result.0.provesCompletion(of: request, items: result.1))

        result = try operation(state: "succeeded", items: [("c1", "done", nil), ("c2", "done", "disk full")])
        XCTAssertFalse(result.0.provesCompletion(of: request, items: result.1))
    }

    func testInspectionPagesDecode() throws {
        let headers = Data("""
        {"links":[],"section":"headers","text":"Subject: Hi\\r\\n","parts":[],"next_offset":12,"truncated":true,"error":null}
        """.utf8)
        let first = try MailServer.decode(MessageInspection.self, from: headers)
        XCTAssertEqual(first.nextOffset, 12)
        XCTAssertTrue(first.truncated)
        XCTAssertEqual(first.text, "Subject: Hi\r\n")

        let mime = Data("""
        {"section":"mime","text":null,"next_offset":null,"truncated":false,"error":null,
         "parts":[{"index":0,"parent":null,"mime_type":"multipart/mixed","disposition":"","name":null,"size":900,"displayed":false},
                  {"index":1,"parent":0,"mime_type":"text/plain","disposition":"inline","name":null,"size":120,"displayed":true}]}
        """.utf8)
        let page = try MailServer.decode(MessageInspection.self, from: mime)
        XCTAssertEqual(page.parts.map(\.mimeType), ["multipart/mixed", "text/plain"])
        XCTAssertEqual(page.parts[1].parent, 0)
        XCTAssertNil(page.nextOffset)

        let failed = Data("""
        {"links":[],"section":"mime","text":null,"parts":[],"next_offset":null,"truncated":false,"error":"Cannot parse this message"}
        """.utf8)
        XCTAssertEqual(try MailServer.decode(MessageInspection.self, from: failed).error, "Cannot parse this message")
    }

    func testUnsubscribeOptionsDecode() throws {
        let data = Data("""
        [{"url":"https://lists.example.test/u?id=1","label":"Open unsubscribe page (lists.example.test)"},
         {"url":"mailto:leave@example.test","label":"Compose unsubscribe email"}]
        """.utf8)
        let options = try MailServer.decode([UnsubscribeOption].self, from: data)
        XCTAssertEqual(options.count, 2)
        XCTAssertEqual(options[1].url, "mailto:leave@example.test")
    }
}

final class RecipientSummaryTests: XCTestCase {
    private let me: Set<String> = ["me@example.test"]

    func testYouComesFirstThenNamesAndCount() {
        XCTAssertEqual(
            RecipientSummary.text(to: ["Camille <c@example.test>", "Me <ME@example.test>"], cc: ["Robin <r@example.test>"], me: me),
            "to you, Camille +1")
    }

    func testNoIdentityMatchListsNames() {
        XCTAssertEqual(RecipientSummary.text(to: ["Alex <a@example.test>"], cc: [], me: me), "to Alex")
        XCTAssertEqual(
            RecipientSummary.text(to: ["a@example.test", "b@example.test", "c@example.test"], cc: [], me: []),
            "to a@example.test, b@example.test +1")
    }

    func testOnlyYou() {
        XCTAssertEqual(RecipientSummary.text(to: ["me@example.test"], cc: [], me: me), "to you")
    }

    func testEmpty() {
        XCTAssertEqual(RecipientSummary.text(to: [], cc: [], me: me), "")
    }
}
