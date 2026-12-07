import Foundation
import XCTest
@testable import NotMuchRustIOS

final class LabelManagementTests: XCTestCase {
    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testSmartFolderPutBodyCarriesVersionAndOrderedFolders() throws {
        let body = SmartFolderWrite(version: "v7", folders: [
            SmartFolderEntry(name: "Work", query: "tag:work and not tag:done"),
            SmartFolderEntry(name: "Unread", query: "tag:unread")
        ])
        let json = try object(MailServer.json(body))
        XCTAssertEqual(Set(json.keys), ["version", "folders"])
        XCTAssertEqual(json["version"] as? String, "v7")
        let folders = try XCTUnwrap(json["folders"] as? [[String: String]])
        XCTAssertEqual(folders.map { $0["name"] }, ["Work", "Unread"])
        XCTAssertEqual(folders.first?["query"], "tag:work and not tag:done")
    }

    func testConflictCurrentListDecodes() throws {
        let data = Data("""
        {"error":"Smart folders changed on another device. The current list is shown; apply your change again.",
         "current":{"version":"v8","folders":[{"name":"Server","query":"tag:a"}]}}
        """.utf8)
        let failure = try XCTUnwrap(MailError.server(data, status: 409))
        let list = try XCTUnwrap(SmartFolderRules.conflictList(failure))
        XCTAssertEqual(list.version, "v8")
        XCTAssertEqual(list.folders, [SmartFolderEntry(name: "Server", query: "tag:a")])
        XCTAssertTrue(failure.message.contains("another device"))
    }

    func testUnprocessableMessageIsKept() throws {
        let data = Data(#"{"error":"Every smart folder needs a name."}"#.utf8)
        let failure = try XCTUnwrap(MailError.server(data, status: 422))
        XCTAssertNil(SmartFolderRules.conflictList(failure))
        XCTAssertEqual(failure.message, "Every smart folder needs a name.")
    }

    func testListValidation() {
        let one = SmartFolderEntry(name: "A", query: "tag:a")
        XCTAssertNil(SmartFolderRules.problem([one]))
        XCTAssertNotNil(SmartFolderRules.problem([one, one]))
        XCTAssertNotNil(SmartFolderRules.problem([SmartFolderEntry(name: " ", query: "x")]))
        XCTAssertNotNil(SmartFolderRules.problem([SmartFolderEntry(name: "B", query: "")]))
        let many = (0..<201).map { SmartFolderEntry(name: "f\($0)", query: "tag:x") }
        XCTAssertNotNil(SmartFolderRules.problem(many))
        XCTAssertNil(SmartFolderRules.problem(Array(many.prefix(200))))
    }

    func testRebaseAppliesEditsOnServerList() {
        let a = SmartFolderEntry(name: "A", query: "tag:a")
        let b = SmartFolderEntry(name: "B", query: "tag:b")
        let c = SmartFolderEntry(name: "C", query: "tag:c")
        let aEdited = SmartFolderEntry(name: "A", query: "tag:a2")
        let d = SmartFolderEntry(name: "D", query: "tag:d")
        // I removed B, edited A and added D; the server meanwhile added C.
        let merged = SmartFolderRules.rebase(base: [a, b], mine: [aEdited, d], server: [a, b, c])
        XCTAssertEqual(merged, [aEdited, c, d])
    }

    func testRenamePreviewDecodes() throws {
        let data = Data("""
        {"token":"tok","expires_in_seconds":300,"affected":12,"destination_count":3,
         "overlap":2,"color_collision":true}
        """.utf8)
        let preview = try MailServer.decode(LabelContract.RenamePreview.self, from: data)
        XCTAssertEqual(preview.token, "tok")
        XCTAssertEqual(preview.affected, 12)
        XCTAssertEqual(preview.destinationCount, 3)
        XCTAssertEqual(preview.overlap, 2)
        XCTAssertTrue(preview.colorCollision)
        XCTAssertTrue(preview.needsMerge)
    }

    func testRenameApplyBodyMatchesServerStruct() throws {
        let merge = try object(MailServer.json(
            LabelContract.RenameApply(token: "tok", confirm: true, merge: true, color: "destination")
        ))
        XCTAssertEqual(Set(merge.keys), ["token", "confirm", "merge", "color"])
        XCTAssertEqual(merge["confirm"] as? Bool, true)
        XCTAssertEqual(merge["merge"] as? Bool, true)
        XCTAssertEqual(merge["color"] as? String, "destination")
        let plain = try object(MailServer.json(
            LabelContract.RenameApply(token: "tok", confirm: true, merge: false, color: nil)
        ))
        XCTAssertNil(plain["color"])
        let request = try object(MailServer.json(LabelContract.RenameRequest(source: "a", destination: "b")))
        XCTAssertEqual(request as? [String: String], ["source": "a", "destination": "b"])
    }

    func testPreferencesPatchKeepsTagNamesVerbatim() throws {
        let data = try LabelContract.preferencesPatch(colors: ["My_Tag": "#aabbcc"], hidden: nil)
        let json = try object(data)
        XCTAssertEqual(Set(json.keys), ["tag_colors"])
        XCTAssertEqual((json["tag_colors"] as? [String: String])?["My_Tag"], "#aabbcc")
        let hidden = try object(LabelContract.preferencesPatch(colors: nil, hidden: ["x"]))
        XCTAssertEqual(hidden["hidden_tags"] as? [String], ["x"])
    }

    func testPreferencesParseKeepsTagNames() throws {
        let data = Data(##"{"tag_colors":{"foo_bar":"#112233"},"hidden_tags":null}"##.utf8)
        let parsed = try XCTUnwrap(LabelContract.Preferences.parse(data, version: "e1"))
        XCTAssertEqual(parsed.colors, ["foo_bar": "#112233"])
        XCTAssertEqual(parsed.hidden, [])
    }

    func testHexRoundTrip() throws {
        XCTAssertEqual(LabelHex.normalize("#46A758"), "#46a758")
        XCTAssertEqual(LabelHex.normalize("46a758"), "#46a758")
        XCTAssertNil(LabelHex.normalize("#46a75"))
        XCTAssertNil(LabelHex.normalize("#gggggg"))
        let parts = try XCTUnwrap(LabelHex.components("#46a758"))
        XCTAssertEqual(LabelHex.string(red: parts.red, green: parts.green, blue: parts.blue), "#46a758")
        XCTAssertEqual(LabelHex.string(red: 0, green: 0, blue: 0), "#000000")
        XCTAssertEqual(LabelHex.string(red: 1.2, green: 0, blue: -1), "#ff0000")
    }

    func testCountQueriesQuoteTagNames() {
        XCTAssertEqual(LabelContract.quoted("work"), "work")
        XCTAssertEqual(LabelContract.quoted("to do"), "\"to do\"")
        XCTAssertEqual(LabelContract.quoted("a\"b"), "\"a\"\"b\"")
    }

    func testMergeDedupesDropsEmptyAndSortsCaseInsensitively() {
        let merged = LabelCatalog.merge(["work", "Banana", ""], ["apple", "work"], ["cherry", ""])
        XCTAssertEqual(merged, ["apple", "Banana", "cherry", "work"])
        XCTAssertEqual(LabelCatalog.merge(), [])
    }

    func testFilterMatchesTrimmedQueryIgnoringCase() {
        let names = ["Work", "home", "network"]
        XCTAssertEqual(LabelCatalog.filter(names, query: "  WORK "), ["Work", "network"])
        XCTAssertEqual(LabelCatalog.filter(names, query: "   "), names)
        XCTAssertEqual(LabelCatalog.filter(names, query: "zzz"), [])
    }

    func testCatalogWithoutLabelsKeyDecodesWithNilLabels() throws {
        let catalog = OfflineCatalog(
            accounts: ["a"], mailboxes: [], folders: [], tagColors: ["work": "#ff0000"],
            reader: ReaderPreferences(), capabilities: nil, labels: ["work", "home"]
        )
        let encoded = try JSONEncoder().encode(catalog)
        XCTAssertEqual(try JSONDecoder().decode(OfflineCatalog.self, from: encoded).labels, ["work", "home"])
        var document = try object(encoded)
        document.removeValue(forKey: "labels")
        let old = try JSONDecoder().decode(
            OfflineCatalog.self, from: JSONSerialization.data(withJSONObject: document)
        )
        XCTAssertNil(old.labels)
        XCTAssertEqual(old.tagColors, ["work": "#ff0000"])
    }
}
