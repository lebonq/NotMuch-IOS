import Foundation
import XCTest
@testable import NotMuchRustIOS

final class SettingsPreferencesTests: XCTestCase {
    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testPreferencesDecodeWithCompositionFields() throws {
        let data = Data("""
        {"reader":{"prefer_text":true,"fold_quotes":false,"mark_read":"opened","remote_images":"blocked","sender_address":true},
         "composition":{"signatures":{"a":"sig"},"templates":{"t":"x"},"identity_templates":{"a":{"t":"y"}},
           "autosave_seconds":30,"undo_send_seconds":10,"reply_below":true,"attachment_reminder":false,"warn_empty_subject":false,"plain_text":true}}
        """.utf8)
        let prefs = try MailServer.decode(MailPreferences.self, from: data)
        XCTAssertTrue(prefs.reader.senderAddress)
        XCTAssertEqual(prefs.composition?.signatures["a"], "sig")
        XCTAssertEqual(prefs.composition?.identityTemplates["a"]?["t"], "y")
        let values = CompositionPreferences(prefs.composition)
        XCTAssertEqual(values.autosaveSeconds, 30)
        XCTAssertEqual(values.undoSendSeconds, 10)
        XCTAssertTrue(values.replyBelow)
        XCTAssertFalse(values.attachmentReminder)
        XCTAssertFalse(values.warnEmptySubject)
    }

    func testPreferencesDecodeWithoutCompositionFieldsUsesDefaults() throws {
        let data = Data("""
        {"reader":{"prefer_text":false,"mark_read":"never"},
         "composition":{"signatures":{},"templates":{},"identity_templates":{}}}
        """.utf8)
        let prefs = try MailServer.decode(MailPreferences.self, from: data)
        XCTAssertFalse(prefs.reader.senderAddress)
        XCTAssertEqual(prefs.reader.markRead, "never")
        XCTAssertEqual(CompositionPreferences(prefs.composition), CompositionPreferences())
        XCTAssertEqual(CompositionPreferences(nil).autosaveSeconds, 15)
        XCTAssertTrue(CompositionPreferences(nil).attachmentReminder)
    }

    func testReaderPreferencesRoundTrip() throws {
        var reader = ReaderPreferences()
        reader.senderAddress = true
        reader.foldQuotes = true
        let decoded = try MailServer.decode(ReaderPreferences.self, from: try MailServer.json(reader))
        XCTAssertEqual(decoded, reader)
    }

    func testCompositionPatchOnlyIncludesChangedKeys() throws {
        let saved = CompositionPreferences()
        var changed = saved
        changed.undoSendSeconds = 10
        changed.replyBelow = true
        let patch = changed.patch(from: saved)
        let body = try object(MailServer.json(PreferencesPatch(composition: patch)))
        XCTAssertNil(body["reader"])
        let composition = try XCTUnwrap(body["composition"] as? [String: Any])
        XCTAssertEqual(Set(composition.keys), ["undo_send_seconds", "reply_below"])
        XCTAssertTrue(saved.patch(from: saved).isEmpty)
        XCTAssertTrue(PreferencesPatch(composition: saved.patch(from: saved)).isEmpty)
    }

    func testReaderPatchOnlyIncludesChangedKeys() throws {
        let saved = ReaderPreferences()
        var changed = saved
        changed.senderAddress = true
        let body = try object(MailServer.json(PreferencesPatch(reader: ReaderPatch.diff(from: saved, to: changed))))
        XCTAssertEqual(Set((body["reader"] as? [String: Any] ?? [:]).keys), ["sender_address"])
        XCTAssertNil(body["composition"])
    }

    func testResetPatchTouchesNoSignaturesOrTemplates() throws {
        let body = try object(MailServer.json(PreferencesPatch(reader: .defaults, composition: .defaults)))
        let composition = try XCTUnwrap(body["composition"] as? [String: Any])
        XCTAssertEqual(Set(composition.keys),
                       ["autosave_seconds", "undo_send_seconds", "reply_below", "attachment_reminder", "warn_empty_subject"])
        let reader = try XCTUnwrap(body["reader"] as? [String: Any])
        XCTAssertNil(reader["trusted_authserv_ids"])
        XCTAssertEqual(reader["mark_read"] as? String, "opened")
    }

    func testIntervalLabelsMatchDesktop() {
        XCTAssertEqual(CompositionPreferences.intervalLabel(300), "5 min")
        XCTAssertEqual(CompositionPreferences.intervalLabel(45), "45 s")
        XCTAssertEqual(CompositionPreferences.intervalLabel(7200), "2 h")
    }

    func testAccentMapping() {
        XCTAssertEqual(AccentChoice(stored: "violet"), .violet)
        XCTAssertEqual(AccentChoice(stored: "garbage"), .teal)
        XCTAssertEqual(AccentChoice(stored: ""), .teal)
        XCTAssertEqual(AccentChoice.allCases.map(\.rawValue), ["teal", "blue", "violet", "amber", "rose"])
        let dark = AccentChoice.teal.rgb(dark: true)
        XCTAssertEqual([dark.0, dark.1, dark.2], [0x67, 0xC9, 0xBE])
        let light = AccentChoice.rose.rgb(dark: false)
        XCTAssertEqual([light.0, light.1, light.2], [170, 40, 60])
    }

    func testListStartStorage() {
        XCTAssertEqual(ListStart(stored: "inbox"), .inbox)
        XCTAssertEqual(ListStart(stored: "last-search"), .lastSearch)
        XCTAssertEqual(ListStart(stored: "smart-folder:Work"), .smartFolder("Work"))
        XCTAssertEqual(ListStart(stored: "smart-folder:"), .inbox)
        XCTAssertEqual(ListStart(stored: "nonsense"), .inbox)
        XCTAssertEqual(ListStart.smartFolder("A:b").stored, "smart-folder:A:b")
        XCTAssertEqual(ListStart(stored: ListStart.smartFolder("A:b").stored), .smartFolder("A:b"))
    }

    func testSettingsSearchFilter() {
        XCTAssertEqual(SettingsSection.visible(for: ""), Set(SettingsSection.allCases))
        XCTAssertEqual(SettingsSection.visible(for: "undo"), [.composing])
        XCTAssertEqual(SettingsSection.visible(for: "  ACCENT "), [.lookAndFeel])
        XCTAssertTrue(SettingsSection.visible(for: "sender address").contains(.reading))
        XCTAssertTrue(SettingsSection.visible(for: "zzzz").isEmpty)
    }

    func testBackupContent() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(SettingsBackup.fileName(date: date, calendar: calendar), "notmuch-settings-2023-11-14.json")
        let server = Data(#"{"reader":{"fold_quotes":true},"hidden_tags":["x"]}"#.utf8)
        let data = try SettingsBackup.document(
            serverPreferences: server,
            local: ["accent-color": "rose", "mail-appearance": "dark", "list-start": "inbox"], date: date)
        let root = try object(data)
        XCTAssertEqual(root["version"] as? Int, 1)
        let local = try XCTUnwrap(root["local"] as? [String: Any])
        XCTAssertEqual(local["accent-color"] as? String, "rose")
        let prefs = try XCTUnwrap(root["server_preferences"] as? [String: Any])
        XCTAssertEqual(prefs["hidden_tags"] as? [String], ["x"])
        let without = try object(SettingsBackup.document(serverPreferences: nil, local: [:], date: date))
        XCTAssertNil(without["server_preferences"])
    }

    func testReaderAutosavePatch() {
        let saved = ReaderPreferences()
        XCTAssertTrue(ReaderAutosave.patch(saved: saved, current: saved).isEmpty)
        var changed = saved
        changed.foldQuotes = true
        let patch = ReaderAutosave.patch(saved: saved, current: changed)
        XCTAssertEqual(patch.foldQuotes, true)
        XCTAssertNil(patch.markRead)
        XCTAssertGreaterThan(ReaderAutosave.debounce, .milliseconds(0))
    }

    func testSmartFolderOperatorInsert() {
        XCTAssertEqual(SmartFolderOperators.insert("from:", into: ""), "from:")
        XCTAssertEqual(SmartFolderOperators.insert("tag:", into: "from:a"), "from:a tag:")
        XCTAssertEqual(SmartFolderOperators.insert("is:unread", into: "tag:x "), "tag:x is:unread")
        XCTAssertEqual(SmartFolderOperators.all, ["from:", "to:", "tag:", "date:", "is:unread"])
    }

    func testSmartFolderPreviewBodyAndSummary() throws {
        let data = try SmartFolderPreview.countBody(query: "tag:a and \"b c\"")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let queries = try XCTUnwrap(root["queries"] as? [[String: String]])
        XCTAssertEqual(queries.first?["query"], "tag:a and \"b c\"")
        XCTAssertEqual(SmartFolderPreview.summary(count: 1), "1 message matches")
        XCTAssertEqual(SmartFolderPreview.summary(count: 12), "12 messages match")
    }

    func testNotificationSampleFollowsContentChoice() {
        XCTAssertEqual(NotificationSample.lines(hideContent: false).title, "Studio North")
        XCTAssertEqual(NotificationSample.lines(hideContent: false).body, "Project update")
        XCTAssertEqual(NotificationSample.lines(hideContent: true).title, "New mail")
    }
}
