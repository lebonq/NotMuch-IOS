import Foundation
import UIKit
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

    func testCopiedCodeStaysOnThisIPhoneAndExpiresWithTheGrant() {
        let now = Date(timeIntervalSince1970: 1_000)
        let expiry = now.addingTimeInterval(240)
        let options = PairingFormat.pasteboardOptions(expiry: expiry, now: now)
        XCTAssertEqual(options[.localOnly] as? Bool, true)
        XCTAssertEqual(options[.expirationDate] as? Date, expiry)
        XCTAssertEqual(
            PairingFormat.pasteboardOptions(expiry: nil, now: now)[.expirationDate] as? Date,
            now.addingTimeInterval(600))
    }
}
