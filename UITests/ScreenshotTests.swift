import XCTest

/// Captures every main screen in light and dark appearance from the shared fixtures in
/// `UITests/Fixtures/mail.json`, the same data `scripts/capture-pwa.mjs` gives the PWA.
/// Attachments are named `<theme>-<screen>` like the PWA captures, for side-by-side review.
final class ScreenshotTests: XCTestCase {
    private enum Screen: String, CaseIterable {
        case inbox, mailboxes, reader, labels, compose, outbox, settings
        case details, move, labelManager, smartFolders, contacts, accounts, movesReview
        case search, drawer, draftsOutbox, labelPicker, offline, connect, newsletter, attachments
    }

    override func setUp() {
        // Keep capturing the remaining screens when one navigation step fails.
        continueAfterFailure = true
    }

    // One test per screen, so a failed navigation step never hides the other screens.
    func testInbox() throws { try captureBothThemes(.inbox) }
    func testMailboxes() throws { try captureBothThemes(.mailboxes) }
    func testReader() throws { try captureBothThemes(.reader) }
    func testLabels() throws { try captureBothThemes(.labels) }
    func testCompose() throws { try captureBothThemes(.compose) }
    func testOutbox() throws { try captureBothThemes(.outbox) }
    func testSettings() throws { try captureBothThemes(.settings) }
    func testDetails() throws { try captureBothThemes(.details) }
    func testMove() throws { try captureBothThemes(.move) }
    func testLabelManager() throws { try captureBothThemes(.labelManager) }
    func testSmartFolders() throws { try captureBothThemes(.smartFolders) }
    func testContacts() throws { try captureBothThemes(.contacts) }
    func testAccounts() throws { try captureBothThemes(.accounts) }
    func testMovesReview() throws { try captureBothThemes(.movesReview) }
    func testSearch() throws { try captureBothThemes(.search) }
    func testDrawer() throws { try captureBothThemes(.drawer) }
    func testDraftsOutbox() throws { try captureBothThemes(.draftsOutbox) }
    func testLabelPicker() throws { try captureBothThemes(.labelPicker) }
    func testOffline() throws { try captureBothThemes(.offline) }
    func testConnect() throws { try captureBothThemes(.connect) }
    func testNewsletter() throws { try captureBothThemes(.newsletter) }
    func testAttachments() throws { try captureBothThemes(.attachments) }

    private func captureBothThemes(_ screen: Screen) throws {
        let fixtures = try fixtureText()
        for theme in ["light", "dark"] {
            do {
                try XCTContext.runActivity(named: "\(theme)-\(screen.rawValue)") { _ in
                    let app = XCUIApplication()
                    app.launchEnvironment["NOTMUCH_UI_FIXTURES"] = fixtures
                    if screen == .connect { app.launchEnvironment["NOTMUCH_UI_CONNECT"] = "1" }
                    app.launchArguments += ["-mail-appearance", theme]
                    app.launch()
                    defer { app.terminate() }
                    if screen == .connect {
                        XCTAssertTrue(app.buttons["Pair and show mail"].waitForExistence(timeout: 15), "Connect screen did not show")
                    } else {
                        XCTAssertTrue(element("Studio North", in: app).waitForExistence(timeout: 15), "Inbox did not load")
                    }
                    if screen == .search {
                        captureSearch(in: app, theme: theme)
                    } else {
                        try open(screen, in: app)
                        capture("\(theme)-\(screen.rawValue)")
                    }
                }
            }
        }
    }

    private func open(_ screen: Screen, in app: XCUIApplication) throws {
        switch screen {
        case .inbox:
            break
        case .mailboxes:
            app.buttons["Mailboxes and accounts"].tap()
            XCTAssertTrue(app.buttons["Projects"].waitForExistence(timeout: 5))
        case .reader:
            row("Studio North", in: app).tap()
            XCTAssertTrue(element("Thanks! I prefer the second option.", in: app).waitForExistence(timeout: 10))
        case .newsletter:
            // The selected first message of this conversation is the HTML newsletter, so it opens expanded.
            row("Studio North", in: app).tap()
            XCTAssertTrue(
                element("Plan your next trip", in: app).waitForExistence(timeout: 20),
                "Formatted newsletter did not render"
            )
            // Give images and the fit-to-width pass time to settle.
            Thread.sleep(forTimeInterval: 1.5)
        case .attachments:
            row("Studio North", in: app).tap()
            let toggle = app.buttons["Show 5 attachments"]
            for _ in 0..<6 where !toggle.exists || !toggle.isHittable { app.swipeUp() }
            XCTAssertTrue(toggle.waitForExistence(timeout: 20), "Attachments row missing")
            toggle.tap()
            XCTAssertTrue(element("report.pdf", in: app).waitForExistence(timeout: 5), "Attachment list did not expand")
        case .labels:
            app.buttons["Mail options"].tap()
            app.buttons["Select messages"].tap()
            // In selection mode the row label starts with the selection icon, so match by containment.
            let rowButton = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Studio North")).firstMatch
            XCTAssertTrue(rowButton.waitForExistence(timeout: 5), "Row not found")
            // The whole row is one button in selection mode; tapping its centre toggles the selection.
            rowButton.tap()
            let selected = app.buttons["1 selected"]
            XCTAssertTrue(selected.waitForExistence(timeout: 5), "Row was not selected")
            selected.tap()
            // "1 selected" is a menu: its items appear as buttons once it opens.
            let labelsItem = app.buttons["Labels"].firstMatch
            XCTAssertTrue(labelsItem.waitForExistence(timeout: 5), "Labels item missing from the selection menu")
            labelsItem.tap()
            // The label sheet shows an Apply button and a "New label" field.
            XCTAssertTrue(app.textFields["New label"].waitForExistence(timeout: 10), "Label sheet did not open")
        case .compose:
            app.buttons["Compose"].tap()
            XCTAssertTrue(app.textViews["Message body"].waitForExistence(timeout: 10))
        case .connect:
            XCTAssertTrue(app.textFields["Server address"].waitForExistence(timeout: 5))
        case .search:
            preconditionFailure("Search states share a capture session")
        case .drawer:
            app.buttons["Mailboxes and accounts"].tap()
            XCTAssertTrue(app.buttons["Projects"].waitForExistence(timeout: 5))
        case .draftsOutbox:
            try open(.outbox, in: app)
        case .labelPicker:
            row("Studio North", in: app).tap()
            XCTAssertTrue(element("Thanks! I prefer the second option.", in: app).waitForExistence(timeout: 10))
            let labels = app.buttons["Labels"].firstMatch
            XCTAssertTrue(labels.waitForExistence(timeout: 10), "Labels bottom bar button missing")
            labels.tap()
            XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 10), "Label sheet did not open")
        case .offline:
            try openSettingsLink("Offline mail", in: app)
            XCTAssertTrue(app.navigationBars["Offline mail"].waitForExistence(timeout: 10))
        case .outbox:
            app.buttons["Mailboxes and accounts"].tap()
            let outboxRow = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Drafts and outbox")).firstMatch
            XCTAssertTrue(outboxRow.waitForExistence(timeout: 5), "Drafts and outbox row missing from the drawer")
            outboxRow.tap()
            XCTAssertTrue(element("Minutes from Monday", in: app).waitForExistence(timeout: 10))
        case .settings:
            app.tabBars.buttons["Settings"].tap()
            XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        case .details:
            try openMessageAction("Message details…", in: app)
            XCTAssertTrue(element("List-Unsubscribe", in: app).waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["Unsubscribe from Studio North updates"].waitForExistence(timeout: 10)
                          || element("Unsubscribe from Studio North updates", in: app).waitForExistence(timeout: 5))
        case .move:
            try openMessageAction("Move to folder…", in: app)
            let copy = app.switches.firstMatch
            XCTAssertTrue(copy.waitForExistence(timeout: 10), "Copies did not load")
            // A centre tap on the row does not flip a SwiftUI toggle; tap the knob.
            copy.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            let folder = row("Personal / Projects", in: app)
            XCTAssertTrue(folder.waitForExistence(timeout: 10), "Folders did not load")
            folder.tap()
            let preview = app.buttons["Preview"]
            let enabled = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: preview)
            XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 5), .completed, "Preview should be enabled")
        case .labelManager:
            try openSettingsLink("Labels", in: app)
            XCTAssertTrue(app.navigationBars["Labels"].waitForExistence(timeout: 10))
        case .smartFolders:
            try openSettingsLink("Smart folders", in: app)
            XCTAssertTrue(element("tag:project", in: app).waitForExistence(timeout: 10))
        case .contacts:
            try openSettingsLink("Contacts", in: app)
            XCTAssertTrue(element("Camille Laurent", in: app).waitForExistence(timeout: 10))
        case .accounts:
            try openSettingsLink("Accounts and sending identities", in: app)
            XCTAssertTrue(element("alex@work.example.test", in: app).waitForExistence(timeout: 10))
        case .movesReview:
            try openSettingsLink("Moves to review", in: app)
            XCTAssertTrue(element("No moves to review.", in: app).waitForExistence(timeout: 10))
        }
    }

    private func captureSearch(in app: XCUIApplication, theme: String) {
        app.tabBars.buttons["Search"].tap()
        let field = app.textFields["Notmuch query"]
        guard field.waitForExistence(timeout: 10) else {
            XCTFail("Search query field missing")
            return
        }

        guard app.staticTexts["SAVED SEARCHES"].waitForExistence(timeout: 10) else {
            XCTFail("Search context did not load")
            return
        }

        let suggestions = [
            ("searchTags", "tag:", "LABELS · 6"),
            ("searchFrom", "from:", "RECEIVED FROM · 2"),
            ("searchTo", "to:", "SENT TO · 2"),
        ]
        for (screen, query, heading) in suggestions {
            enterSearch(query, in: field, app: app)
            guard app.staticTexts[heading].waitForExistence(timeout: 5) else {
                XCTFail("Search suggestions missing for \(query)")
                continue
            }
            if screen != "searchTags",
               !app.staticTexts["CONTACTS · 2"].waitForExistence(timeout: 5) {
                XCTFail("Address book suggestions missing for \(query)")
                continue
            }
            capture("\(theme)-\(screen)")
        }

        // Finish the tag token before submitting so the results replace suggestions.
        enterSearch("tag:project \n", in: field, app: app)
        guard app.buttons["Save as folder"].waitForExistence(timeout: 10) else {
            XCTFail("Search results did not load")
            return
        }
        capture("\(theme)-search")
    }

    private func enterSearch(_ text: String, in field: XCUIElement, app: XCUIApplication) {
        let clear = app.buttons["Clear query"]
        if clear.exists { clear.tap() }
        field.tap()
        field.typeText(text)
    }

    /// Reader → "Message actions" menu → the named item.
    private func openMessageAction(_ title: String, in app: XCUIApplication) throws {
        row("Studio North", in: app).tap()
        XCTAssertTrue(element("Thanks! I prefer the second option.", in: app).waitForExistence(timeout: 10))
        let menu = app.buttons["Message actions"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 10), "Message actions menu is missing")
        menu.tap()
        let item = app.buttons[title]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "\(title) is missing from the menu")
        item.tap()
    }

    /// Settings tab → a navigation link in the settings list.
    private func openSettingsLink(_ title: String, in app: XCUIApplication) throws {
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        let link = app.buttons[title].firstMatch
        for _ in 0..<5 where !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.waitForExistence(timeout: 5), "\(title) is missing from Settings")
        link.tap()
    }

    /// SwiftUI merges a button's texts into one accessibility label, so match by containment.
    private func element(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func row(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", text)).firstMatch
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func fixtureText() throws -> String {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "mail", withExtension: "json"),
                                "UITests/Fixtures/mail.json is missing from the test bundle")
        return try String(contentsOf: url, encoding: .utf8)
    }
}
