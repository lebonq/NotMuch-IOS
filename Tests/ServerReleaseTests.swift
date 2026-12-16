import XCTest
@testable import NotMuchRustIOS

final class ServerReleaseTests: XCTestCase {
    func testMatchingMissingAndMismatchedHealthVersions() throws {
        func warning(_ json: String) throws -> String? {
            try MailServer.decode(ServerRelease.self, from: Data(json.utf8))
                .warning(expected: "0.2.0", appVersion: "0.1.0")
        }

        XCTAssertNil(try warning(#"{"status":"ok","version":"0.2.0"}"#))
        XCTAssertNil(try warning(#"{"status":"ok"}"#))
        XCTAssertNil(try warning(#"{"status":"ok","version":" "}"#))
        let mismatch = try XCTUnwrap(warning(#"{"status":"ok","version":"0.3.0"}"#))
        XCTAssertTrue(mismatch.contains("iPhone app 0.1.0"))
        XCTAssertTrue(mismatch.contains("Connected server: 0.3.0"))
    }
}
