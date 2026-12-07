import Foundation
import XCTest
@testable import NotMuchRustIOS

final class PairingCodeTests: XCTestCase {
    func testNormalizeIgnoresCaseSpacesAndDash() {
        XCTAssertEqual(PairingCode.normalize("k7mp-4qxd"), "K7MP4QXD")
        XCTAssertEqual(PairingCode.normalize(" K7MP 4QXD "), "K7MP4QXD")
        XCTAssertEqual(PairingCode.normalize("K7MP4QXD"), "K7MP4QXD")
    }

    func testNormalizeRejectsBadCodes() {
        XCTAssertNil(PairingCode.normalize(""))
        XCTAssertNil(PairingCode.normalize("K7MP-4QX"))
        XCTAssertNil(PairingCode.normalize("K7MP-4QXDA"))
        XCTAssertNil(PairingCode.normalize("K7MP-4QX0"))
        XCTAssertNil(PairingCode.normalize("K7MP-4QXO"))
        XCTAssertNil(PairingCode.normalize("K7MP-4QX1"))
        XCTAssertNil(PairingCode.normalize("K7MP-4QXU"))
    }

    func testDisplayFormatsGroups() {
        XCTAssertEqual(PairingCode.display("K7MP4QXD"), "K7MP-4QXD")
        XCTAssertEqual(PairingCode.display("k7m"), "K7M")
        XCTAssertEqual(PairingCode.display("k7mp4"), "K7MP-4")
        XCTAssertEqual(PairingCode.display("K7MP-4QXD99"), "K7MP-4QXD")
    }
}
