import Foundation
import XCTest
@testable import NotMuchRustIOS

final class ComposeParityTests: XCTestCase {
    private func question(_ message: String, blocking: Bool?, confirmation: Bool) -> Preflight.Question {
        Preflight.Question(message: message, blocking: blocking, confirmation: confirmation)
    }

    func testNoQuestionsIsClear() {
        XCTAssertEqual(PreflightAssessment.assess([]), .clear)
    }

    func testConfirmationsMapToFixActions() {
        let result = PreflightAssessment.assess([
            question("This message has no subject.", blocking: false, confirmation: true),
            question("The text says attached but nothing is attached.", blocking: false, confirmation: true),
        ])
        guard case .confirm(let findings) = result else { return XCTFail("expected confirm") }
        XCTAssertEqual(findings.map(\.fix), [.addSubject, .addAttachment])
        XCTAssertFalse(findings.contains(where: \.blocking))
    }

    func testBlockingQuestionWinsAndHasNoFix() {
        let result = PreflightAssessment.assess([
            question("Message exceeds the account limit.", blocking: true, confirmation: false),
            question("No subject", blocking: false, confirmation: true),
        ])
        guard case .blocked(let findings) = result else { return XCTFail("expected blocked") }
        XCTAssertEqual(findings.count, 2)
        XCTAssertNil(findings[0].fix)
        XCTAssertTrue(findings[0].blocking)
    }

    func testMissingBlockingFlagFallsBackToConfirmation() {
        let result = PreflightAssessment.assess([question("Unknown", blocking: nil, confirmation: false)])
        guard case .blocked = result else { return XCTFail("expected blocked") }
        let soft = PreflightAssessment.assess([question("Unknown", blocking: nil, confirmation: true)])
        guard case .confirm = soft else { return XCTFail("expected confirm") }
    }

    func testReplyBelowMovesQuoteFirst() {
        let body = "\n\nOn Mon, Alex wrote:\n> hi"
        let below = ReplyBody.arrange(body, below: true)
        XCTAssertTrue(below.below)
        XCTAssertEqual(below.body, "On Mon, Alex wrote:\n> hi\n\n")
        let above = ReplyBody.arrange(body, below: false)
        XCTAssertFalse(above.below)
        XCTAssertEqual(above.body, body)
    }

    func testReplyBelowIgnoresBodiesWithoutLeadingBlankLines() {
        let saved = ReplyBody.arrange("Draft text", below: true)
        XCTAssertFalse(saved.below)
        XCTAssertEqual(saved.body, "Draft text")
    }

    func testQuickReplyTextPlacement() {
        let body = "\n\nOn Mon, Alex wrote:\n> hi"
        XCTAssertEqual(ReplyBody.insert("Yes", into: body, below: false), "Yes\n\nOn Mon, Alex wrote:\n> hi")
        let below = ReplyBody.arrange(body, below: true)
        XCTAssertEqual(
            ReplyBody.insert("Yes", into: below.body, below: below.below),
            "On Mon, Alex wrote:\n> hi\n\nYes"
        )
        XCTAssertEqual(ReplyBody.insert("Yes", into: "", below: true), "Yes")
    }

    func testIsReply() {
        XCTAssertTrue(ReplyBody.isReply("reply"))
        XCTAssertTrue(ReplyBody.isReply("reply_all"))
        XCTAssertFalse(ReplyBody.isReply("forward"))
        XCTAssertFalse(ReplyBody.isReply("new"))
    }

    func testUndoWindowMapping() {
        XCTAssertEqual(UndoWindow.bannerSeconds(setting: 10, cancellable: true), 10)
        XCTAssertEqual(UndoWindow.bannerSeconds(setting: 0, cancellable: true), 0)
        XCTAssertEqual(UndoWindow.bannerSeconds(setting: 10, cancellable: false), 0)
        let now = Date()
        XCTAssertEqual(UndoWindow.remaining(until: now.addingTimeInterval(4.2), now: now), 5)
        XCTAssertEqual(UndoWindow.remaining(until: now.addingTimeInterval(-3), now: now), 0)
    }

    func testAutosaveInterval() {
        XCTAssertNil(AutosavePolicy.interval(0))
        XCTAssertEqual(AutosavePolicy.interval(15), .seconds(15))
    }

    func testSendGateReasons() {
        func reason(busy: Bool = false, conflict: Bool = false, editable: Bool = true,
                    status: String = "draft", to: String = "a@b.c") -> String? {
            SendGate.reason(busy: busy, hasConflict: conflict, editable: editable, status: status, recipients: to)
        }
        XCTAssertNil(reason())
        XCTAssertNil(reason(busy: true, to: ""))
        XCTAssertEqual(reason(conflict: true), "Resolve the conflict first")
        XCTAssertEqual(reason(editable: false, status: "sent"), "Already sent")
        XCTAssertEqual(reason(to: "  "), "Add a recipient")
    }

    func testQuickReplyEnablement() {
        XCTAssertTrue(QuickReplyRules.canSend(text: "ok", offline: false, busy: false))
        XCTAssertFalse(QuickReplyRules.canSend(text: "  \n", offline: false, busy: false))
        XCTAssertFalse(QuickReplyRules.canSend(text: "ok", offline: true, busy: false))
        XCTAssertFalse(QuickReplyRules.canSend(text: "ok", offline: false, busy: true))
        XCTAssertNotNil(QuickReplyRules.blockedReason(offline: true, busy: false))
        XCTAssertNil(QuickReplyRules.blockedReason(offline: false, busy: false))
        XCTAssertEqual(QuickReplyRules.mode(replyAll: true), "reply_all")
        XCTAssertEqual(QuickReplyRules.mode(replyAll: false), "reply")
        XCTAssertEqual(QuickReplyRules.caption(name: "Camille", address: "c@x.y", replyAll: false), "Reply to Camille")
        XCTAssertEqual(QuickReplyRules.caption(name: " ", address: "c@x.y", replyAll: false), "Reply to c@x.y")
    }

    private func draft(version: Int, body: String) throws -> Draft {
        try MailServer.decode(Draft.self, from: Data("""
        {"id":"d","version":\(version),"account":null,"to":"a@x.y","cc":"","bcc":"","subject":"S","body":"\(body)",
         "body_format":"markdown","attachments":[],"status":"draft","error":null}
        """.utf8))
    }

    func testSaveMergeAppliesResponseWhenNothingChanged() throws {
        let sent = try draft(version: 1, body: "one").fields
        let response = try draft(version: 2, body: "one")
        let merged = DraftSaveMerge.apply(sent: sent, current: sent, response: response)
        XCTAssertEqual(merged.draft.fields, response.fields)
        XCTAssertEqual(merged.saved, response.fields)
    }

    func testSaveMergeKeepsTextTypedDuringTheSave() throws {
        let sent = try draft(version: 1, body: "one").fields
        var current = sent
        current.body = "one two"
        let response = try draft(version: 2, body: "one")
        let merged = DraftSaveMerge.apply(sent: sent, current: current, response: response)
        XCTAssertEqual(merged.draft.fields.body, "one two")
        XCTAssertEqual(merged.draft.fields.version, 2)
        XCTAssertEqual(merged.saved.body, "one")
        XCTAssertEqual(merged.saved.version, 2)
        XCTAssertNotEqual(merged.draft.fields, merged.saved)
    }

    func testQuickReplyFailureAfterTheFieldEmptiedSaysWhereTheTextIs() {
        let refused = QuickReplyBar.afterDraftSaved(MailError("Recipient missing", status: 422)) as? MailError
        XCTAssertEqual(refused?.message, "Not sent. Your reply is saved as a draft. Recipient missing")
        XCTAssertEqual(refused?.status, 422)
        let offline = QuickReplyBar.afterDraftSaved(URLError(.notConnectedToInternet))
        XCTAssertTrue(offline.localizedDescription.hasPrefix("Not sent. Your reply is saved as a draft."))
        // Possibly delivered, or an expired session: reported as they are.
        let unconfirmed = MailError("may already have happened", code: "delivery_unconfirmed")
        XCTAssertEqual((QuickReplyBar.afterDraftSaved(unconfirmed) as? MailError)?.message, unconfirmed.message)
        let expired = MailError("expired", expired: true, status: 401)
        XCTAssertEqual((QuickReplyBar.afterDraftSaved(expired) as? MailError)?.expired, true)
    }
}
