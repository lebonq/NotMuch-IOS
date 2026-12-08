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

final class LabelApplyCountTests: XCTestCase {
    func testPartialLabelCyclesMixedOnOff() {
        var edit = LabelEdit(initial: ["a", "b"], partial: ["b"])
        XCTAssertEqual(edit.state("b"), .mixed)
        XCTAssertEqual(edit.changeCount, 0)
        edit.toggle("b")
        XCTAssertEqual(edit.state("b"), .on)
        XCTAssertEqual(edit.add, ["b"])
        XCTAssertEqual(edit.changeCount, 1)
        edit.toggle("b")
        XCTAssertEqual(edit.remove, ["b"])
        edit.toggle("b")
        XCTAssertEqual(edit.state("b"), .mixed)
        XCTAssertEqual(edit.changeCount, 0)
    }

    func testChipRemoval() {
        var edit = LabelEdit(initial: ["a", "b"])
        edit.remove(label: "a")
        XCTAssertEqual(edit.remove, ["a"])
        XCTAssertEqual(edit.changeCount, 1)
    }

    func testBatchKnownSelection() {
        var edit = BatchLabelEdit(selection: [["a", "b"], ["a"]])
        XCTAssertEqual(edit.state("a"), .on)
        XCTAssertEqual(edit.state("b"), .mixed)
        edit.tap("b")
        edit.tap("a")
        edit.tap("z")
        XCTAssertEqual(edit.add, ["b", "z"])
        XCTAssertEqual(edit.remove, ["a"])
        XCTAssertEqual(edit.changeCount, 3)
        edit.tap("z")
        edit.tap("z")
        XCTAssertEqual(edit.changeCount, 3)
    }

    func testBatchUnknownSelectionCycles() {
        var edit = BatchLabelEdit()
        edit.tap("x")
        XCTAssertEqual(edit.add, ["x"])
        edit.tap("x")
        XCTAssertEqual(edit.remove, ["x"])
        XCTAssertEqual(edit.changeCount, 1)
        edit.tap("x")
        XCTAssertEqual(edit.changeCount, 0)
    }

    func testFolderLabelSplit() {
        XCTAssertEqual(FolderLabel("Personal/Projects").account, "Personal")
        XCTAssertEqual(FolderLabel("Personal/Projects").display, "Personal / Projects")
        XCTAssertNil(FolderLabel("Inbox").account)
    }
}
