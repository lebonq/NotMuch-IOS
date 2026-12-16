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
        let script = """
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
          return [width, scale, sameRow, zoomed, table.getBoundingClientRect().width];
        })()
        """
        let evaluated = expectation(description: "Reader returned layout measurements")
        view.evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
            defer { evaluated.fulfill() }
            do {
                let measurements = try XCTUnwrap(try result.get() as? [NSNumber])
                guard measurements.count == 5 else {
                    return XCTFail("Expected five layout measurements, got \(measurements)")
                }
                XCTAssertLessThanOrEqual(measurements[0].doubleValue, 375)
                XCTAssertEqual(measurements[1].doubleValue, 1)
                XCTAssertTrue(measurements[2].boolValue)
                XCTAssertEqual(measurements[3].doubleValue, 1.5)
                XCTAssertEqual(measurements[4].doubleValue, 640)
            } catch {
                XCTFail("Could not read layout measurements: \(error)")
            }
        }
        await fulfillment(of: [evaluated], timeout: 10)
    }
}
