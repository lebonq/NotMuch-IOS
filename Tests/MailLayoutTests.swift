import WebKit
import XCTest
@testable import NotMuchRustIOS

final class MailLayoutTests: XCTestCase {
    @MainActor
    private final class Listener: NSObject, WKScriptMessageHandler {
        var ready: XCTestExpectation?

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            ready?.fulfill()
            ready = nil
        }
    }

    @MainActor
    func testWideNewsletterReflowsWithoutShrinkingTextOrStackingPrices() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let listener = Listener()
        let ready = expectation(description: "Reader measured the message")
        listener.ready = ready
        config.userContentController.add(listener, contentWorld: .defaultClient, name: "mailLayout")
        config.userContentController.addUserScript(WKUserScript(
            source: MailLayout.fitScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient
        ))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 375, height: 600), configuration: config)
        let html = """
        <body style="font:16px sans-serif">
        <table width="640" style="width:640px"><tr><td>Order</td><td>€48</td></tr></table>
        <p>Thank you</p></body>
        """
        view.loadHTMLString(MailLayout.document(html: html, imageSources: "data:"), baseURL: nil)
        await fulfillment(of: [ready], timeout: 10)
        let result = try await view.evaluateJavaScript("""
        (function() {
          const table = document.querySelector('table');
          const cells = table.rows[0].cells;
          window.__notmuchFit(375);
          const width = table.getBoundingClientRect().width;
          const scale = Number(document.documentElement.style.zoom);
          const sameRow = cells[0].offsetTop === cells[1].offsetTop;
          window.__notmuchUserZoom(1.5);
          const zoomed = Number(document.documentElement.style.zoom);
          window.__notmuchUserZoom(1);
          window.__notmuchFit(800);
          return width <= 375 && scale === 1 && sameRow && zoomed === 1.5 &&
                 table.getBoundingClientRect().width === 640;
        })()
        """, in: nil, in: .defaultClient)
        XCTAssertEqual(result as? Bool, true)
    }
}
