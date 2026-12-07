import XCTest
@testable import NotMuchRustIOS

final class LabelPickerTests: XCTestCase {
    func testNoChangeInitially() {
        let edit = LabelEdit(initial: ["a", "b"])
        XCTAssertEqual(edit.changeCount, 0)
        XCTAssertTrue(edit.add.isEmpty)
        XCTAssertTrue(edit.remove.isEmpty)
    }

    func testToggleAddsAndRemoves() {
        var edit = LabelEdit(initial: ["a", "b"])
        edit.toggle("b")
        edit.toggle("z")
        edit.toggle("c")
        XCTAssertEqual(edit.add, ["c", "z"])
        XCTAssertEqual(edit.remove, ["b"])
        XCTAssertEqual(edit.changeCount, 3)
    }

    func testTogglingTwiceCancels() {
        var edit = LabelEdit(initial: ["a"])
        edit.toggle("x")
        edit.toggle("x")
        edit.toggle("a")
        edit.toggle("a")
        XCTAssertEqual(edit.changeCount, 0)
        XCTAssertTrue(edit.isOn("a"))
    }
}
