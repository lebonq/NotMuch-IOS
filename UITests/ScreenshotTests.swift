import XCTest

/// Captures every main screen in light and dark appearance from the shared fixtures in
/// `UITests/Fixtures/mail.json`, the same data `scripts/capture-pwa.mjs` gives the PWA.
/// Attachments are named `<theme>-<screen>` like the PWA captures, for side-by-side review.
final class ScreenshotTests: XCTestCase {
    private enum Screen: String, CaseIterable {
        case inbox, mailboxes, reader, labels, compose, outbox, settings
        case details, move, labelManager, labelFilter, smartFolders, contacts, accounts, movesReview
        case search, labelPicker, offline, connect, newsletter, attachments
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
    func testLabelFilter() throws { try captureBothThemes(.labelFilter) }
    func testSmartFolders() throws { try captureBothThemes(.smartFolders) }
    func testContacts() throws { try captureBothThemes(.contacts) }
    func testAccounts() throws { try captureBothThemes(.accounts) }
    func testMovesReview() throws { try captureBothThemes(.movesReview) }
    func testSearch() throws { try captureBothThemes(.search) }
    func testLabelPicker() throws { try captureBothThemes(.labelPicker) }
    func testOffline() throws { try captureBothThemes(.offline) }
    func testConnect() throws { try captureBothThemes(.connect) }
    func testNewsletter() throws { try captureBothThemes(.newsletter) }
    func testAttachments() throws { try captureBothThemes(.attachments) }

    private func captureBothThemes(_ screen: Screen) throws {
        let fixtures = try fixtureText(plainReader: screen == .reader)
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
                        if screen == .labelFilter {
                            let filter = app.searchFields.firstMatch
                            guard type("proj", into: filter, in: app) else { return }
                            capture("\(theme)-labelFilter", when: button(containing: "project", in: app))
                        } else {
                            capture("\(theme)-\(screen.rawValue)")
                            captureRelated(to: screen, in: app, theme: theme)
                        }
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
            XCTAssertTrue(element("Here are the first sketches for Thursday.", in: app).waitForExistence(timeout: 10))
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
        case .labelManager, .labelFilter:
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

    /// Reuse the open screen for related captures to avoid another app launch per image.
    private func captureRelated(to screen: Screen, in app: XCUIApplication, theme: String) {
        switch screen {
        case .mailboxes:
            capture("\(theme)-drawer")
        case .outbox:
            capture("\(theme)-draftsOutbox")
        case .compose:
            guard tap(app.buttons["Cc/Bcc"]) else { return }
            let cc = app.textFields["compose-recipient-Cc"]
            capture("\(theme)-composeCopyFields", when: app.textFields["compose-recipient-Bcc"])
            guard type("fam", into: cc, in: app) else { return }
            capture("\(theme)-composeRecipientSuggestions", when: button(containing: "Family", in: app))
        case .labelPicker:
            let query = app.textFields["Find or create a label"]
            guard type("follow-up", into: query, in: app) else { return }
            capture("\(theme)-labelPickerCreate", when: app.buttons["Create “follow-up”"].firstMatch)
        case .move:
            guard tap(app.buttons["Preview"]) else { return }
            let confirm = app.buttons["Move 1 copy"]
            guard tap(confirm, scrolling: app) else { return }
            capture("\(theme)-moveConfirm", when: app.alerts.buttons["Move"].firstMatch)
        case .reader:
            guard tap(app.buttons["Show all recipients"].firstMatch) else { return }
            capture("\(theme)-readerRecipients", when: app.buttons["Hide recipients"].firstMatch)
        case .settings:
            guard element("Administrator", in: app).waitForExistence(timeout: 10) else {
                XCTFail("Settings permissions did not load")
                return
            }
            guard tap(app.buttons["Notifications"].firstMatch, scrolling: app) else { return }
            capture("\(theme)-notifications", when: app.switches["Announce new mail"])
        case .offline:
            guard tap(button(containing: "Changes made offline", in: app), scrolling: app) else { return }
            capture("\(theme)-offlineChanges", when: element("Everything is in sync", in: app))
        case .labelManager:
            guard tap(button(containing: "project", in: app)) else { return }
            capture("\(theme)-labelAppearance", when: app.switches["Hide from lists"])
            guard tap(app.buttons["Rename…"].firstMatch, scrolling: app) else { return }
            capture("\(theme)-labelRename", when: app.textFields["New label name"])
        case .smartFolders:
            guard tap(button(containing: "Projects", in: app)) else { return }
            capture("\(theme)-smartFolderEditor", when: app.navigationBars["Edit smart folder"])
        case .contacts:
            guard tap(button(containing: "Camille Laurent", in: app)) else { return }
            capture("\(theme)-contactEditor", when: app.navigationBars["Edit contact"])
            guard tap(app.navigationBars["Edit contact"].buttons["Cancel"]),
                  tap(app.buttons["Add"]), tap(app.buttons["Add group"]) else { return }
            capture("\(theme)-contactGroupEditor", when: app.navigationBars["New group"])
            guard tap(app.navigationBars["New group"].buttons["Cancel"]),
                  tap(app.buttons["Import"], scrolling: app) else { return }
            capture("\(theme)-contactImport", when: app.navigationBars["Import contacts"])
        case .accounts:
            guard tap(app.buttons["Add account"]) else { return }
            capture("\(theme)-accountCreate", when: app.navigationBars["New account"])
            guard tap(app.navigationBars["New account"].buttons["Cancel"]),
                  tap(button(containing: "alex@example.test", in: app)) else { return }
            capture("\(theme)-accountDetails", when: app.textFields["Folder"])
        default:
            break
        }
    }

    private func capture(_ name: String, when element: XCUIElement) {
        guard element.waitForExistence(timeout: 10), element.isHittable else {
            XCTFail("Could not see the expected content for \(name): \(element)")
            return
        }
        capture(name)
    }

    @discardableResult
    private func tap(_ element: XCUIElement, scrolling app: XCUIApplication? = nil) -> Bool {
        if let app {
            for _ in 0..<5 where !element.isHittable { app.swipeUp() }
        }
        guard element.waitForExistence(timeout: 5), element.isHittable else {
            XCTFail("Could not tap \(element)")
            return false
        }
        element.tap()
        return true
    }

    private func button(containing title: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", title)).firstMatch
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

        capture("\(theme)-searchSaved")

        let suggestions = [
            ("searchTags", "tag:", "LABELS · 6"),
            ("searchFrom", "from:", "RECEIVED FROM · 2"),
            ("searchTo", "to:", "SENT TO · 2"),
        ]
        for (screen, query, heading) in suggestions {
            resetSearch(in: app)
            guard type(query, into: field, in: app),
                  app.staticTexts[heading].waitForExistence(timeout: 5) else {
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
        resetSearch(in: app)
        guard tap(field) else { return }
        field.typeText("tag:project \n")
        guard app.buttons["Save as folder"].waitForExistence(timeout: 10) else {
            XCTFail("Search results did not load")
            return
        }
        capture("\(theme)-search")
    }

    private func resetSearch(in app: XCUIApplication) {
        let clear = app.buttons["Clear query"]
        if clear.exists { clear.tap() }
    }

    private func type(_ text: String, into field: XCUIElement, in app: XCUIApplication) -> Bool {
        guard tap(field) else { return false }
        guard app.keyboards.firstMatch.waitForExistence(timeout: 5) else {
            XCTFail("The keyboard did not appear for \(field)")
            return false
        }
        field.typeText(text)
        return true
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
        tap(app.buttons[title].firstMatch, scrolling: app)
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

    private func fixtureText(plainReader: Bool) throws -> String {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "mail", withExtension: "json"),
                                "UITests/Fixtures/mail.json is missing from the test bundle")
        let data = try Data(contentsOf: url)
        guard plainReader else { return String(decoding: data, as: UTF8.self) }
        // Keep the newsletter formatted while the reader walkthrough shows the plain-text view.
        var fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var routes = try XCTUnwrap(fixture["routes"] as? [String: [String: Any]])
        var route = try XCTUnwrap(routes["GET /preferences"])
        var preferences = try XCTUnwrap(route["json"] as? [String: Any])
        var reader = try XCTUnwrap(preferences["reader"] as? [String: Any])
        reader["prefer_text"] = true
        preferences["reader"] = reader
        route["json"] = preferences
        routes["GET /preferences"] = route
        fixture["routes"] = routes
        return String(decoding: try JSONSerialization.data(withJSONObject: fixture), as: UTF8.self)
    }
}
