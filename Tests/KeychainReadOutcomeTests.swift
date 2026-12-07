import Foundation
import Security
import XCTest
@testable import NotMuchRustIOS

final class KeychainReadOutcomeTests: XCTestCase {
    func testSuccessIsFound() {
        XCTAssertEqual(KeychainReadOutcome.classify(errSecSuccess), .found)
    }

    func testItemNotFoundIsEmpty() {
        XCTAssertEqual(KeychainReadOutcome.classify(errSecItemNotFound), .empty)
    }

    func testMissingEntitlementIsEmpty() {
        XCTAssertEqual(KeychainReadOutcome.classify(-34018), .empty)
    }

    func testOtherStatusIsFailure() {
        XCTAssertEqual(KeychainReadOutcome.classify(errSecInteractionNotAllowed), .failure)
    }
}
