import Foundation
import XCTest
@testable import NotMuchRustIOS

final class AccountsTests: XCTestCase {
    private let list = """
    [{"name":"work_mail","folder":"Work","query":null,"email":"me@example.test","display_name":"Me",
      "sending_profile":"smtp-work","sync_profile":"sync-work","offline":true,
      "sending_available":true,"sync_available":true,
      "dependencies":{"rules":2,"signature":true,"identity_templates":["reply"],"muted":false}},
     {"name":"Archive","folder":null,"query":"tag:archive","email":null,"display_name":null,
      "sending_profile":null,"sync_profile":null,"offline":false,
      "sending_available":false,"sync_available":false}]
    """

    func testExtendedListDecodesAndStillFeedsAccountSummary() throws {
        let data = Data(list.utf8)
        let accounts = try MailServer.decode([ManagedAccount].self, from: data)
        XCTAssertEqual(accounts.count, 2)
        XCTAssertEqual(accounts[0].sendingProfile, "smtp-work")
        XCTAssertEqual(accounts[0].dependencies?.identityTemplates, ["reply"])
        XCTAssertEqual(accounts[0].filterDescription, "folder: Work")
        XCTAssertNil(accounts[1].dependencies)
        XCTAssertEqual(accounts[1].filterDescription, "query: tag:archive")
        let summaries = try MailServer.decode([AccountSummary].self, from: data)
        XCTAssertEqual(summaries.map(\.name), ["work_mail", "Archive"])
    }

    func testDependencySummaryListsServerReportedSettings() throws {
        let accounts = try MailServer.decode([ManagedAccount].self, from: Data(list.utf8))
        let lines = try XCTUnwrap(accounts[0].dependencies).summary
        XCTAssertEqual(lines, ["2 tag rules", "A signature", "Identity templates: reply"])
    }

    func testServiceProfilesDecode() throws {
        let data = Data("""
        [{"id":"smtp-work","label":"Work SMTP","kind":"sending","version":"abc","available":true,
          "permitted_addresses":["me@example.test"]}]
        """.utf8)
        let profiles = try MailServer.decode([ManagedServiceProfile].self, from: data)
        XCTAssertEqual(profiles[0].permittedAddresses, ["me@example.test"])
    }

    func testStatisticsKeepUnderscoredAccountNames() throws {
        let data = Data("""
        {"shared":10,"accounts":{"work_mail":{"counts":{"total":5,"unread":1,"inbox":2,"sent":1,"received":[1,2]}},
         "broken":{"error":"filter failed"}}}
        """.utf8)
        let report = try AccountStatisticsReport.decode(data)
        XCTAssertEqual(report.accounts["work_mail"]?.counts?.unread, 1)
        XCTAssertEqual(report.accounts["broken"]?.error, "filter failed")
    }

    func testCreateAndUpdateBodiesUseSnakeCaseAndOmitEmptyFields() throws {
        var draft = AccountDraft()
        draft.name = " Work "
        draft.folder = "Work"
        draft.sendingProfile = "smtp-work"
        draft.displayName = "Me"
        let body = try XCTUnwrap(JSONSerialization.jsonObject(
            with: MailServer.json(draft.body())) as? [String: Any])
        XCTAssertEqual(body["name"] as? String, "Work")
        XCTAssertEqual(body["folder"] as? String, "Work")
        XCTAssertEqual(body["sending_profile"] as? String, "smtp-work")
        XCTAssertEqual(body["display_name"] as? String, "Me")
        XCTAssertEqual(body["offline"] as? Bool, false)
        XCTAssertNil(body["query"])
        XCTAssertNil(body["sync_profile"])
        XCTAssertNil(body["email"])
    }

    func testRemovalBodyCarriesExplicitConfirmation() throws {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(
            with: MailServer.json(AccountRemovalBody(confirmCleanup: true))) as? [String: Any])
        XCTAssertEqual(body.count, 1)
        XCTAssertEqual(body["confirm_cleanup"] as? Bool, true)
    }

    func testCreateRequiresValidNameAndAddress() {
        var draft = AccountDraft()
        XCTAssertFalse(draft.canCreate(permittedAddresses: []))
        draft.name = "   "
        XCTAssertFalse(draft.canCreate(permittedAddresses: []))
        draft.name = "work/mail"
        XCTAssertFalse(draft.canCreate(permittedAddresses: []))
        draft.name = "work_mail"
        XCTAssertTrue(draft.canCreate(permittedAddresses: []))
        XCTAssertTrue(draft.canCreate(permittedAddresses: ["me@example.test"]))
        XCTAssertFalse(draft.canCreate(permittedAddresses: ["not an address"]))
        XCTAssertFalse(draft.canCreate(permittedAddresses: ["me@example.test", "broken@"]))
    }

    func testAddressShapeCheck() {
        XCTAssertTrue(AccountDraft.looksLikeAddress(" me@example.test "))
        XCTAssertFalse(AccountDraft.looksLikeAddress("me@@example.test"))
        XCTAssertFalse(AccountDraft.looksLikeAddress("@example.test"))
        XCTAssertFalse(AccountDraft.looksLikeAddress("me@localhost"))
        XCTAssertFalse(AccountDraft.looksLikeAddress("me@example."))
        XCTAssertFalse(AccountDraft.looksLikeAddress(""))
    }

    func testAFailedIfMatchIsStaleLikeAConflict() {
        XCTAssertTrue(MailError("x", status: 409).isStale)
        XCTAssertTrue(MailError("x", status: 412).isStale)
        XCTAssertFalse(MailError("x", status: 422).isStale)
        XCTAssertFalse(MailError("x", status: 412).isConflict, "drafts keep their 409-only meaning")
    }
}
