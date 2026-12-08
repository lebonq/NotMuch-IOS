import XCTest
@testable import NotMuchRustIOS

final class ToastTests: XCTestCase {
    func testActionMessagesNameTheChange() {
        for action in MailAction.allCases {
            XCTAssertNotEqual(MutationToast.message(forPath: ["actions", action.rawValue]), MutationToast.fallback, action.rawValue)
        }
        XCTAssertEqual(MutationToast.message(forPath: ["actions", "archive"]), "Archived")
        XCTAssertEqual(MutationToast.message(forPath: ["actions", "trash"]), "Moved to Trash")
        XCTAssertEqual(MutationToast.message(forPath: ["actions", "mark_read"]), "Marked read")
        XCTAssertEqual(MutationToast.message(forPath: ["actions", "mark_unread"]), "Marked unread")
    }

    func testLabelsAndUnknownPaths() {
        XCTAssertEqual(MutationToast.message(forPath: ["tags"]), "Labels changed")
        XCTAssertEqual(MutationToast.message(forPath: ["actions", "mystery"]), "Change applied")
        XCTAssertEqual(MutationToast.message(forPath: []), "Change applied")
    }
}
