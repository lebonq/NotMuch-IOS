import XCTest

/// Captures every main screen in light and dark appearance from the shared fixtures in
/// `UITests/Fixtures/mail.json`, the same data `scripts/capture-pwa.mjs` gives the PWA.
/// Attachments are named `<theme>-<screen>` like the PWA captures, for side-by-side review.
final class ScreenshotTests: XCTestCase {
    private enum Screen: String, CaseIterable {
        case inbox, mailboxes, reader, labels, compose, outbox, settings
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

    private func captureBothThemes(_ screen: Screen) throws {
        let fixtures = try fixtureText()
        for theme in ["light", "dark"] {
            do {
                try XCTContext.runActivity(named: "\(theme)-\(screen.rawValue)") { _ in
                    let app = XCUIApplication()
                    app.launchEnvironment["NOTMUCH_UI_FIXTURES"] = fixtures
                    app.launchArguments += ["-mail-appearance", theme]
                    app.launch()
                    defer { app.terminate() }
                    XCTAssertTrue(element("Studio North", in: app).waitForExistence(timeout: 15), "Inbox did not load")
                    try open(screen, in: app)
                    capture("\(theme)-\(screen.rawValue)")
                }
            }
        }
    }

    private func open(_ screen: Screen, in app: XCUIApplication) throws {
        switch screen {
        case .inbox:
            break
        case .mailboxes:
            app.buttons["Mailboxes"].tap()
            XCTAssertTrue(app.buttons["Projects"].waitForExistence(timeout: 5))
        case .reader:
            row("Studio North", in: app).tap()
            XCTAssertTrue(element("Thanks! I prefer the second option.", in: app).waitForExistence(timeout: 10))
        case .labels:
            app.buttons["Mail options"].tap()
            app.buttons["Select messages"].tap()
            row("Studio North", in: app).tap()
            app.buttons["1 selected"].tap()
            app.buttons["Labels"].tap()
            XCTAssertTrue(app.navigationBars["Labels"].waitForExistence(timeout: 10))
        case .compose:
            app.buttons["Compose"].tap()
            XCTAssertTrue(app.textViews["Message body"].waitForExistence(timeout: 10))
        case .outbox:
            app.buttons["Outbox"].tap()
            XCTAssertTrue(element("Minutes from Monday", in: app).waitForExistence(timeout: 10))
        case .settings:
            app.buttons["Mail options"].tap()
            app.buttons["Settings"].tap()
            XCTAssertTrue(app.navigationBars.element.waitForExistence(timeout: 10))
        }
        // Let sheets, menus and navigation transitions finish before capturing.
        Thread.sleep(forTimeInterval: 1.2)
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
