import Foundation
import XCTest
@testable import NotMuchRustIOS

final class MailContractTests: XCTestCase {
    func testUnreadableSearchSlotsKeepTheirPositions() throws {
        let data = Data("""
        {
          "page":1,"size":2,"total":5,"skipped":1,
          "slots":[{"start":0,"end":0,"skipped":1},{"start":0,"end":1,"skipped":0}],
          "messages":[
            {"id":"two","thread_id":"thread","subject":"Subject","sender":"sender@example.test",
             "sender_name":"Sender","date":null,"tags":["unread"]}
          ],
          "thread_stats":[{"thread_id":"thread","messages":2,"unread":1}]
        }
        """.utf8)
        let page = try MailServer.decode(MailPage.self, from: data)
        XCTAssertEqual(page.slots.map(\.start), [0, 0])
        XCTAssertEqual(page.slots.map(\.end), [0, 1])
        XCTAssertEqual(page.skipped, 1)
        XCTAssertEqual(page.threadStats?.first?.unread, 1)
    }

    func testMutationBindsScopeAndRevisionToSelectedLogicalIDs() throws {
        let input = MessageMutation(
            ids: ["one", "two"], account: "Work", q: "tag:inbox and from:a+b@example.test",
            expectedRevision: "db:12", add: ["review"], remove: []
        )
        let data = try MailServer.json(input)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["ids"] as? [String], ["one", "two"])
        XCTAssertEqual(body["account"] as? String, "Work")
        XCTAssertEqual(body["q"] as? String, "tag:inbox and from:a+b@example.test")
        XCTAssertEqual(body["expected_revision"] as? String, "db:12")
        XCTAssertNil(body["logical_replay"])
    }

    func testMissingAndPartiallyUpdatedMessagesAreReported() throws {
        let missing = Data("""
        {"updates":[{"id":"one","tags":["inbox"],"errors":[]}],"undo_token":"token"}
        """.utf8)
        let partial = Data("""
        {"updates":[{"id":"one","tags":null,"errors":["Read-only mail"]}],"undo_token":null}
        """.utf8)
        XCTAssertNotNil(try MailServer.decode(MutationResult.self, from: missing).issue(expected: ["one", "two"]))
        XCTAssertEqual(try MailServer.decode(MutationResult.self, from: partial).issue(expected: ["one"]), "Read-only mail")
    }

    func testVersionedDraftPreservesOtherFields() throws {
        let data = Data("""
        {
          "id":"draft","version":8,"account":"Work","to":"to@example.test","cc":"cc@example.test",
          "bcc":"","subject":"Subject","body":"Original","body_format":"markdown",
          "attachments":[],"status":"draft","error":null
        }
        """.utf8)
        var draft = try MailServer.decode(Draft.self, from: data)
        draft.fields.body = "Updated"
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: MailServer.json(draft.fields)) as? [String: Any])
        XCTAssertEqual(body["version"] as? Int, 8)
        XCTAssertEqual(body["cc"] as? String, "cc@example.test")
        XCTAssertEqual(body["body_format"] as? String, "markdown")
        XCTAssertNil(body["status"])
    }

    func testIncompleteDraftEncodesForSaveAndReopensWithoutRecipients() throws {
        let fields = DraftFields(
            version: 8, account: nil, to: "", cc: "", bcc: "", subject: "",
            body: "Work in progress", bodyFormat: "plain"
        )
        let update = try MailServer.json(fields)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: update) as? [String: Any])
        XCTAssertNil(body["account"])
        XCTAssertEqual(body["version"] as? Int, 8)
        XCTAssertEqual(body["to"] as? String, "")
        XCTAssertEqual(body["cc"] as? String, "")
        XCTAssertEqual(body["bcc"] as? String, "")
        XCTAssertEqual(body["subject"] as? String, "")
        XCTAssertEqual(body["body"] as? String, "Work in progress")
        XCTAssertEqual(body["body_format"] as? String, "plain")

        let reply = Data("""
        {
          "id":"draft","version":9,"account":null,"to":"","cc":"","bcc":"","subject":"",
          "body":"Work in progress","body_format":"plain","attachments":[],"status":"draft","error":null
        }
        """.utf8)
        let reopened = try MailServer.decode(Draft.self, from: reply)
        var saved = fields
        saved.version = 9
        XCTAssertTrue(reopened.editable)
        XCTAssertEqual(reopened.fields, saved)
        XCTAssertEqual(SendGate.reason(
            busy: false, hasConflict: false, editable: reopened.editable, status: reopened.status,
            recipients: [reopened.fields.to, reopened.fields.cc, reopened.fields.bcc].joined(separator: " ")
        ), "Add a recipient")
    }

    func testRecipientSuggestionRetainsQuotedDisplayNameAndPriorAddress() {
        let input = RecipientInput("\"Doe, Jane\" <jane@example.test>, ali")
        XCTAssertEqual(input.query, "ali")
        XCTAssertEqual(input.inserting("alice@example.test"), "\"Doe, Jane\" <jane@example.test>, alice@example.test")
    }

    // MARK: Beta daily flows

    private func snapshot(page: Int, total: Int, ids: [String], revision: String) throws -> MailSnapshot {
        let messages = ids.map {
            "{\"id\":\"\($0)\",\"thread_id\":\"t-\($0)\",\"subject\":\"S\",\"sender\":\"a@example.test\",\"sender_name\":\"A\",\"date\":null,\"tags\":[]}"
        }
        let slots = ids.indices.map { "{\"start\":\($0),\"end\":\($0 + 1)}" }
        let json = """
        {"page":\(page),"size":2,"total":\(total),"skipped":0,"slots":[\(slots.joined(separator: ","))],
         "messages":[\(messages.joined(separator: ","))]}
        """
        return MailSnapshot(page: try MailServer.decode(MailPage.self, from: Data(json.utf8)), revision: revision)
    }

    func testPagesFromAnotherRevisionAreRefused() throws {
        var results = PagedResults(threaded: false)
        XCTAssertTrue(results.append(try snapshot(page: 0, total: 5, ids: ["a", "b"], revision: "db:1")))
        XCTAssertTrue(results.append(try snapshot(page: 1, total: 5, ids: ["c", "d"], revision: "db:1")))
        XCTAssertTrue(results.hasMore)
        XCTAssertFalse(results.append(try snapshot(page: 2, total: 5, ids: ["e"], revision: "db:2")))
        XCTAssertEqual(results.rows.map(\.id), ["a", "b", "c", "d"])
        XCTAssertEqual(results.revision, "db:1")
        XCTAssertEqual(results.lastPage, 1)
    }

    func testPagesMustFollowEachOther() throws {
        var results = PagedResults(threaded: false)
        XCTAssertFalse(results.append(try snapshot(page: 1, total: 4, ids: ["c", "d"], revision: "db:1")))
        XCTAssertTrue(results.append(try snapshot(page: 0, total: 2, ids: ["a", "b"], revision: "db:1")))
        XCTAssertFalse(results.hasMore)
    }

    func testDraftConflictCarriesTheServerVersion() throws {
        let body = Data("""
        {"error":"Draft changed; reload it before editing or sending","current":{
          "id":"draft","version":9,"account":"Work","to":"other@example.test","cc":"","bcc":"",
          "subject":"Subject","body":"Server text","body_format":"plain","attachments":[],"status":"draft","error":null}}
        """.utf8)
        let failure = try XCTUnwrap(MailError.server(body, status: 409))
        let server = try XCTUnwrap(Draft.conflict(failure))
        XCTAssertEqual(server.fields.version, 9)
        let local = DraftFields(
            version: 8, account: "Work", to: "to@example.test", cc: "", bcc: "",
            subject: "Subject", body: "My text", bodyFormat: "plain"
        )
        let conflict = DraftConflict(server: server, local: local)
        XCTAssertEqual(conflict.changedFields, ["To", "Message"])
        XCTAssertEqual(conflict.keepingLocal.version, 9)
        XCTAssertEqual(conflict.keepingLocal.body, "My text")
        XCTAssertNil(Draft.conflict(MailError("Draft is queued", status: 409)))
    }

    func testSelectionChangeCodeIsRecognized() throws {
        let body = Data(#"{"error":"Mail changed after this selection.","code":"mail_selection_changed"}"#.utf8)
        XCTAssertTrue(try XCTUnwrap(MailError.server(body, status: 409)).selectionChanged)
        XCTAssertFalse(MailError("Other", status: 409).selectionChanged)
    }

    func testLostResponseOutcomes() {
        let pending = Data(#"{"id":"x","kind":"compose","state":"running","result":null,"error":null}"#.utf8)
        let sent = Data("""
        {"state":"succeeded","result":{"http_status":200,"response":{
          "id":"draft","version":3,"account":"Work","to":"t@example.test","cc":"","bcc":"","subject":"S",
          "body":"B","body_format":"plain","attachments":[],"status":"pending","error":null}}}
        """.utf8)
        let refused = Data(#"{"state":"succeeded","result":{"http_status":409,"response":{"error":"Draft changed"}}}"#.utf8)
        let review = Data(#"{"state":"needs_review","result":null,"error":"Interrupted"}"#.utf8)
        let serverError = Data(#"{"state":"failed","result":{"http_status":500,"response":{"error":"x"}}}"#.utf8)

        if case .pending = OperationOutcome<Draft>.read(pending) {} else { XCTFail("running is pending") }
        if case .completed(let draft) = OperationOutcome<Draft>.read(sent) {
            XCTAssertTrue(draft.cancellable)
        } else { XCTFail("stored 200 completes") }
        if case .rejected(let failure) = OperationOutcome<Draft>.read(refused) {
            XCTAssertEqual(failure.status, 409)
            XCTAssertEqual(failure.message, "Draft changed")
        } else { XCTFail("stored 409 is a refusal") }
        if case .unknown = OperationOutcome<Draft>.read(review) {} else { XCTFail("needs_review is unknown") }
        if case .unknown = OperationOutcome<Draft>.read(serverError) {} else { XCTFail("5xx is unknown") }
    }

    func testPendingDeliveryReceiptBlocksASecondSend() throws {
        let review = DeliveryReview(origin: URL(string: "https://tests.invalid")!, login: UUID().uuidString)
        defer { review.clear() }
        let receipt = try review.begin(draftID: "draft")
        XCTAssertEqual(try review.receipt()?.operationID, receipt.operationID)
        XCTAssertThrowsError(try review.begin(draftID: "other"))
        review.clear()
        XCTAssertNil(try review.receipt())
    }

    func testAutomaticReadFollowsServerPolicyNames() {
        XCTAssertEqual(ReaderPreferences.automaticReadPolicies, ["opened", "after_delay"])
    }

    func testReaderOpensFormattedMailUntilServerPreferencesSayOtherwise() {
        // The server's `prefer_text` defaults to false; a reader opened before the
        // preferences load (or without them) must not fall back to plain text.
        XCTAssertFalse(ReaderPreferences().preferText)
    }
}
