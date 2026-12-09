import XCTest

/// Captures every main screen in light and dark appearance from the shared fixtures in
/// `UITests/Fixtures/mail.json`, the same data `scripts/capture-pwa.mjs` gives the PWA.
/// Attachments are named `<theme>-<screen>` like the PWA captures, for side-by-side review.
final class ScreenshotTests: XCTestCase {
    private enum Screen: String, CaseIterable {
        case inbox, inboxUnread, mailboxes, reader, labels, compose, outbox, settings
        case details, move, labelManager, labelFilter, smartFolders, contacts, accounts, movesReview
        case search, labelPicker, offline, connect, newsletter, attachments
        case searchFromPrefix, searchEmpty, searchError, searchOffline, composeReply, composeDialogs
        case notifications, toast

        /// Search states whose fixture leaves the inbox empty or failing.
        var startsWithoutInbox: Bool { [.searchEmpty, .searchError, .searchOffline].contains(self) }
    }

    override func setUp() {
        // Keep capturing the remaining screens when one navigation step fails.
        continueAfterFailure = true
    }

    // One test per screen, so a failed navigation step never hides the other screens.
    func testInbox() throws { try captureBothThemes(.inbox) }
    func testInboxUnread() throws { try captureBothThemes(.inboxUnread) }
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
    func testSearchFromPrefix() throws { try captureBothThemes(.searchFromPrefix) }
    func testSearchEmpty() throws { try captureBothThemes(.searchEmpty) }
    func testSearchError() throws { try captureBothThemes(.searchError) }
    func testSearchOffline() throws { try captureBothThemes(.searchOffline) }
    func testComposeReply() throws { try captureBothThemes(.composeReply) }
    func testComposeDialogs() throws { try captureBothThemes(.composeDialogs) }
    func testNotifications() throws { try captureBothThemes(.notifications) }
    func testToast() throws { try captureBothThemes(.toast) }

    func testOfflineListColdStart() throws {
        let fixture = try fixtureText(for: .inbox)
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(fixture.utf8)) as? [String: Any])
        var routes = try XCTUnwrap(document["routes"] as? [String: [String: Any]])
        var capabilities = try XCTUnwrap(routes["GET /capabilities"]?["json"] as? [String: Any])
        capabilities["features"] = (capabilities["features"] as? [String] ?? []) + ["mail_index"]
        routes["GET /capabilities"] = ["json": capabilities]
        let search = try XCTUnwrap(routes["GET /search"]?["json"] as? [String: Any])
        var messages = try XCTUnwrap(search["messages"] as? [[String: Any]])
        for index in messages.indices { messages[index]["accounts"] = [] as [String] }
        routes["GET /mail-index/snapshot"] = ["json": [
            "status": "page", "store": "fixture", "cursor": "fixture:0", "total": messages.count, "messages": messages,
        ]]
        routes["GET /mail-index/changes"] = ["json": [
            "status": "page", "store": "fixture", "cursor": "fixture:0", "more": false, "changes": [],
        ]]
        document["routes"] = routes
        let app = XCUIApplication()
        app.launchEnvironment["NOTMUCH_UI_FIXTURES"] = String(decoding: try JSONSerialization.data(withJSONObject: document), as: UTF8.self)
        app.launch()
        XCTAssertTrue(element("Studio North", in: app).waitForExistence(timeout: 15))
        try openSettingsLink("Offline mail", in: app)
        XCTAssertTrue(element("Last synced", in: app).waitForExistence(timeout: 15))
        app.terminate()

        for path in ["GET /search", "GET /capabilities", "GET /threads/*"] {
            routes[path] = ["unreachable": true]
        }
        document["routes"] = routes
        app.launchEnvironment["NOTMUCH_UI_FIXTURES"] = String(decoding: try JSONSerialization.data(withJSONObject: document), as: UTF8.self)
        app.launch()
        defer { app.terminate() }
        let message = row("Studio North", in: app)
        XCTAssertTrue(message.waitForExistence(timeout: 15))
        message.tap()
        XCTAssertTrue(element("This message isn’t saved on this iPhone. Connect to the server to open it.", in: app).waitForExistence(timeout: 10))
    }

    private func captureBothThemes(_ screen: Screen) throws {
        let fixtures = try fixtureText(for: screen)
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
                    } else if screen.startsWithoutInbox {
                        XCTAssertTrue(app.tabBars.buttons["Search"].waitForExistence(timeout: 15), "App did not start")
                    } else {
                        XCTAssertTrue(element("Studio North", in: app).waitForExistence(timeout: 15), "Inbox did not load")
                    }
                    if screen == .search {
                        captureSearch(in: app, theme: theme)
                    } else if [.searchFromPrefix, .searchEmpty, .searchError, .searchOffline].contains(screen) {
                        captureSearchVariant(screen, in: app, theme: theme)
                    } else if screen == .composeDialogs {
                        captureComposeDialogs(in: app, theme: theme)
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
        case .toast:
            // Swipe right on a row: the full swipe archives it and offers Undo in a floating toast.
            let target = row("Studio North", in: app)
            XCTAssertTrue(target.waitForExistence(timeout: 10), "Row missing")
            target.swipeRight(velocity: .fast)
            // A partial swipe only reveals the Archive button: tap it.
            let archive = app.buttons["Archive"]
            if !app.buttons["Undo"].waitForExistence(timeout: 2), archive.exists { archive.tap() }
            XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 10), "Undo toast did not show")
        case .inboxUnread:
            let chip = app.buttons["Unread"]
            XCTAssertTrue(chip.waitForExistence(timeout: 5), "Unread chip missing")
            chip.tap()
            Thread.sleep(forTimeInterval: 1)
        case .mailboxes:
            app.buttons["Mailboxes and accounts"].tap()
            XCTAssertTrue(button(containing: "Projects", in: app).waitForExistence(timeout: 5))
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
            XCTAssertTrue(app.buttons["Hide attachments"].waitForExistence(timeout: 5), "Attachment header did not toggle")
            // The rows are created lazily below the header: scroll them into view.
            let file = element("report.pdf", in: app)
            for _ in 0..<4 where !file.exists || !file.isHittable { app.swipeUp() }
            XCTAssertTrue(file.waitForExistence(timeout: 5), "Attachment list did not expand")
        case .labels:
            app.buttons["Mail options"].tap()
            app.buttons["Select messages"].tap()
            // In selection mode the row label starts with the selection icon, so match by containment.
            let rowButton = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Studio North")).firstMatch
            XCTAssertTrue(rowButton.waitForExistence(timeout: 5), "Row not found")
            // The whole row is one button in selection mode; tapping its centre toggles the selection.
            rowButton.tap()
            XCTAssertTrue(element("1 selected", in: app).waitForExistence(timeout: 5), "Row was not selected")
            XCTAssertTrue(app.buttons["Done"].exists, "Done button missing while selecting")
            app.buttons["Selection actions"].tap()
            // The ellipsis menu lists the actions and Labels as buttons once it opens.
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
        case .search, .searchFromPrefix, .searchEmpty, .searchError, .searchOffline, .composeDialogs:
            preconditionFailure("These states have their own capture session")
        case .composeReply:
            row("Studio North", in: app).tap()
            XCTAssertTrue(element("Thanks! I prefer the second option.", in: app).waitForExistence(timeout: 10))
            XCTAssertTrue(tap(app.buttons["Reply"].firstMatch), "Reply button missing")
            XCTAssertTrue(app.textViews["Message body"].waitForExistence(timeout: 10), "Reply composer did not open")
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
            // The sheet opens on the summary; headers and unsubscribe sit lower (captureRelated).
            XCTAssertTrue(element("THIS MESSAGE", in: app).waitForExistence(timeout: 10), "Details summary missing")
            XCTAssertTrue(element("Message-ID", in: app).waitForExistence(timeout: 10), "Message-ID row missing")
        case .move:
            try openMessageAction("Move to folder…", in: app)
            // Each physical copy is a check row that shows its size, e.g. "Personal, Inbox, 474 KB".
            let copy = button(containing: "KB", in: app)
            XCTAssertTrue(copy.waitForExistence(timeout: 10), "Copies did not load")
            copy.tap()
            let folder = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Personal", "Projects")).firstMatch
            XCTAssertTrue(folder.waitForExistence(timeout: 10), "Folders did not load")
            folder.tap()
            let review = app.buttons["Review"]
            let enabled = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: review)
            XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 5), .completed, "Review should be enabled")
        case .labelManager, .labelFilter:
            try openSettingsLink("Labels", in: app)
            XCTAssertTrue(app.navigationBars["Labels"].waitForExistence(timeout: 10))
        case .notifications:
            try openSettingsLink("Notifications", in: app)
            XCTAssertTrue(app.switches["Announce new mail"].waitForExistence(timeout: 10), "Notification settings did not load")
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
            XCTAssertTrue(element("No moves to review", in: app).waitForExistence(timeout: 10))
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
            // To already holds the draft's address: tap its end and start a second recipient.
            // Match the suggestion by address: the inbox row behind the sheet also starts with the name.
            let to = app.textFields["compose-recipient-To"]
            if to.waitForExistence(timeout: 5) {
                to.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
            }
            if app.keyboards.firstMatch.waitForExistence(timeout: 5) {
                // The comma turns the address into a chip and empties the field; let SwiftUI
                // apply that before typing on, or the next letters land on the old text.
                to.typeText(",")
                Thread.sleep(forTimeInterval: 1)
                to.typeText(" stu")
                let suggestion = button(containing: "studio@example.test", in: app)
                // Contacts and mail history load after launch; the first launch can be slow.
                _ = suggestion.waitForExistence(timeout: 25)
                capture("\(theme)-composeToSuggestions", when: suggestion, needsHittable: false)
                // Picking the suggestion is only housekeeping for the next captures: when the card
                // already closed (autosave re-renders can drop focus), clear the typed text instead.
                if suggestion.exists, suggestion.isHittable {
                    suggestion.tap()
                } else if app.keyboards.firstMatch.exists {
                    to.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4))
                }
            }
            guard tap(app.buttons["Cc/Bcc"]) else { return }
            let cc = app.textFields["compose-recipient-Cc"]
            capture("\(theme)-composeCopyFields", when: app.textFields["compose-recipient-Bcc"])
            guard type("fam", into: cc, in: app) else { return }
            Thread.sleep(forTimeInterval: 1)
            capture("\(theme)-composeRecipientSuggestions", when: button(containing: "Family", in: app), needsHittable: false)
        case .labelPicker:
            let query = app.textFields["Search or create a label"]
            guard type("follow-up", into: query, in: app) else { return }
            capture("\(theme)-labelPickerCreate", when: button(containing: "Create new label", in: app))
        case .move:
            guard tap(app.buttons["Review"]) else { return }
            let confirm = app.buttons["Move 1 copy"]
            guard tap(confirm, scrolling: app) else { return }
            // The confirmation is a bottom sheet titled "Move 1 copy?" with its own primary button.
            capture("\(theme)-moveConfirm", when: app.staticTexts["Move 1 copy?"])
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
            // Rows open the pushed "Edit label" screen; Rename… and Merge into… live under Manage.
            capture("\(theme)-labelEdit", when: app.navigationBars["Edit label"])
            capture("\(theme)-labelAppearance", when: app.switches["Hide from lists"])
            guard tap(button(containing: "Rename", in: app), scrolling: app) else { return }
            let name = app.textFields["New label name"]
            capture("\(theme)-labelRenameForm", when: name)
            // The return key puts the keyboard away so Review is reachable.
            guard type("projects-2026\n", into: name, in: app) else { return }
            guard tap(app.buttons["Review"].firstMatch, scrolling: app) else { return }
            capture("\(theme)-labelRename", when: element("will change", in: app))
        case .smartFolders:
            guard tap(button(containing: "Projects", in: app)) else { return }
            capture("\(theme)-smartFolderEditor", when: app.navigationBars["Edit smart folder"])
        case .contacts:
            guard tap(button(containing: "Camille Laurent", in: app)) else { return }
            capture("\(theme)-contactEditor", when: app.navigationBars["Edit contact"])
            guard tap(app.navigationBars["Edit contact"].buttons["Cancel"]),
                  tap(app.buttons["Add"]), tap(app.buttons["Add group"]) else { return }
            capture("\(theme)-contactGroupEditor", when: app.navigationBars["New group"])
            if tap(app.buttons["Add people from contacts"]) {
                capture("\(theme)-contactPicker", when: app.navigationBars["Add people"])
                _ = tap(app.navigationBars["Add people"].buttons.element(boundBy: 0))
            }
            guard tap(app.navigationBars["New group"].buttons["Cancel"]),
                  tap(app.buttons["Import"], scrolling: app) else { return }
            capture("\(theme)-contactImport", when: app.navigationBars["Import contacts"])
        case .accounts:
            guard tap(app.buttons["Add account"]) else { return }
            capture("\(theme)-accountCreate", when: app.navigationBars["New account"])
            guard tap(app.navigationBars["New account"].buttons["Cancel"]),
                  tap(button(containing: "alex@example.test", in: app)) else { return }
            capture("\(theme)-accountDetails", when: app.textFields["Folder"])
        case .details:
            // Rows below the fold are not created until scrolled into view.
            let header = element("List-Unsubscribe", in: app)
            for _ in 0..<6 where !header.exists { app.swipeUp() }
            XCTAssertTrue(header.waitForExistence(timeout: 5), "List-Unsubscribe header missing")
            let unsubscribe = element("Unsubscribe from Studio North updates", in: app)
            for _ in 0..<3 where !unsubscribe.exists { app.swipeUp() }
            XCTAssertTrue(unsubscribe.waitForExistence(timeout: 5), "Unsubscribe action missing")
            capture("\(theme)-detailsHeaders")
        default:
            break
        }
    }

    private func capture(_ name: String, when element: XCUIElement, needsHittable: Bool = true) {
        guard element.waitForExistence(timeout: 10), !needsHittable || element.isHittable else {
            XCTFail("Could not see the expected content for \(name): \(element)")
            capture("\(name)-unexpected")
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

        // A typed label prefix, and a label token after another term.
        let refined = [
            ("searchTagPrefix", "tag:pro", "LABELS · 1"),
            ("searchCombined", "from:camille@example.test tag:", "LABELS · 6"),
        ]
        for (screen, query, heading) in refined {
            resetSearch(in: app)
            guard type(query, into: field, in: app) else { continue }
            capture("\(theme)-\(screen)", when: app.staticTexts[heading])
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

        guard tap(app.buttons["Save as folder"]) else { return }
        capture("\(theme)-searchSaveFolder", when: app.alerts["Save as folder"].textFields.firstMatch)
    }

    /// Search states that need their own fixture: a typed sender prefix, no results, a server
    /// error and no connection.
    private func captureSearchVariant(_ screen: Screen, in app: XCUIApplication, theme: String) {
        app.tabBars.buttons["Search"].tap()
        let field = app.textFields["Notmuch query"]
        guard field.waitForExistence(timeout: 10) else {
            XCTFail("Search query field missing")
            return
        }
        let name = "\(theme)-\(screen.rawValue)"
        switch screen {
        case .searchFromPrefix:
            guard type("from:cam", into: field, in: app) else { return }
            guard app.staticTexts["CONTACTS · 1"].waitForExistence(timeout: 5) else {
                XCTFail("Address book match missing for from:cam")
                return
            }
            capture(name, when: app.staticTexts["RECEIVED FROM · 1"])
        case .searchEmpty:
            guard type("tag:archive-2019 \n", into: field, in: app) else { return }
            captureSettled(name, showing: "No messages", in: app)
        case .searchError:
            guard type("frm:camille \n", into: field, in: app) else { return }
            captureSettled(name, showing: "Did you mean", in: app)
        case .searchOffline:
            guard type("tag:project \n", into: field, in: app) else { return }
            // Results remembered from an earlier online search show under an offline banner;
            // without them the empty state says so. Both mention being offline.
            captureSettled(name, showing: "offline", in: app)
        default:
            XCTFail("\(screen) is not a search variant")
        }
    }

    /// The Mail tab shows the same empty, error or offline state from the same fixture, so its
    /// hidden copy may match first: wait for the text to exist, let the view settle, then capture.
    private func captureSettled(_ name: String, showing text: String, in app: XCUIApplication) {
        let match = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
        guard match.waitForExistence(timeout: 10) else {
            XCTFail("Could not see \"\(text)\" for \(name)")
            // Keep what did show, to diagnose the failed step.
            capture("\(name)-unexpected")
            return
        }
        Thread.sleep(forTimeInterval: 1)
        capture(name)
    }

    /// Compose confirmations and the Insert menu, from a new message.
    private func captureComposeDialogs(in app: XCUIApplication, theme: String) {
        guard tap(app.buttons["Compose"]), app.textViews["Message body"].waitForExistence(timeout: 10) else {
            XCTFail("Composer did not open")
            return
        }
        if tap(app.buttons["Review & Send"]) {
            capture("\(theme)-composeSendReview", when: app.buttons["Send now"])
            dismissDialog(in: app)
        }
        if tap(app.buttons["More"]), tap(app.buttons["Discard draft"]) {
            capture("\(theme)-composeDiscard", when: app.buttons["Discard Draft"])
            let keep = app.buttons["Keep editing"]
            if keep.waitForExistence(timeout: 2) { keep.tap() } else { dismissDialog(in: app) }
        }
        guard tap(app.buttons["Insert"], scrolling: app) else { return }
        capture("\(theme)-composeInsert", when: app.buttons["Meeting follow-up"])
    }

    /// Closes a confirmation dialog: with its Cancel button, or by tapping outside when it shows as a popover.
    private func dismissDialog(in app: XCUIApplication) {
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.waitForExistence(timeout: 2), cancel.isHittable {
            cancel.tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
        }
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

    private func fixtureText(for screen: Screen) throws -> String {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "mail", withExtension: "json"),
                                "UITests/Fixtures/mail.json is missing from the test bundle")
        let data = try Data(contentsOf: url)
        var fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var routes = try XCTUnwrap(fixture["routes"] as? [String: [String: Any]])
        switch screen {
        case .reader:
            // Keep the newsletter formatted while the reader walkthrough shows the plain-text view.
            var route = try XCTUnwrap(routes["GET /preferences"])
            var preferences = try XCTUnwrap(route["json"] as? [String: Any])
            var reader = try XCTUnwrap(preferences["reader"] as? [String: Any])
            reader["prefer_text"] = true
            preferences["reader"] = reader
            route["json"] = preferences
            routes["GET /preferences"] = route
        case .searchFromPrefix:
            // The server filters correspondents by the typed text; the fixture answers one list,
            // so keep what matches "cam" and add a sender that is not in the address book.
            let response = try XCTUnwrap(routes["POST /correspondents"]?["json"] as? [String: Any])
            let all = try XCTUnwrap(response["correspondents"] as? [[String: Any]])
            let matching = all.filter { row in
                ["name", "address"].contains { (row[$0] as? String)?.lowercased().contains("cam") == true }
            }
            let library: [String: Any] = [
                "name": "Campus Library", "address": "library@campus.example.test", "count": 3, "last": 1794800000,
            ]
            routes["POST /correspondents"] = ["json": ["correspondents": matching + [library]]]
        case .searchEmpty:
            var route = try XCTUnwrap(routes["GET /search"])
            var page = try XCTUnwrap(route["json"] as? [String: Any])
            page["total"] = 0
            page["matched"] = 0
            for key in ["slots", "messages", "thread_stats"] { page[key] = [Any]() }
            route["json"] = page
            routes["GET /search"] = route
        case .searchError:
            routes["GET /search"] = [
                "status": 400,
                "json": ["error": "Unable to run this search; check the query syntax."],
            ]
        case .searchOffline:
            routes["GET /search"] = ["unreachable": true]
        default:
            return String(decoding: data, as: UTF8.self)
        }
        fixture["routes"] = routes
        return String(decoding: try JSONSerialization.data(withJSONObject: fixture), as: UTF8.self)
    }
}
