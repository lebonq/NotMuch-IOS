import QuickLook
import SwiftUI
import WebKit

struct FormattedMessageView: View {
    let server: MailServer
    let id: String
    let onSessionExpired: (MailError) -> Void
    /// The reader's find bar state; `findActive` is true only for the message being searched.
    @ObservedObject var find: ReaderFind
    let findActive: Bool

    @Environment(\.openURL) private var openURL
    @State private var document: String?
    @State private var findY: CGFloat = 0
    @State private var link: URL?
    @State private var showLink = false
    @State private var error: String?
    @State private var hiddenImages = 0
    @State private var truncatedImages = 0
    @State private var allowImages = false
    @State private var contentHeight: CGFloat = 44
    @State private var contentLoaded = false
    /// The reader column's horizontal padding, which the embedded web view cancels to run edge to edge.
    private let columnPadding: CGFloat = 12

    var body: some View {
        documentView
            .alert("Open link?", isPresented: $showLink) {
                Button("Cancel", role: .cancel) {}
                Button("Open") { if let link { openURL(link) } }
            } message: {
                Text(link?.absoluteString ?? "")
            }
            .task(id: allowImages) { await load() }
    }

    private var documentView: some View {
        VStack {
            if let error {
                Text(error).foregroundStyle(.red)
                Button("Retry") { Task { await load() } }
            } else if let document {
                if hiddenImages > 0 {
                    Button("Load remote images for this message") { allowImages = true }
                }
                if truncatedImages > 0 {
                    Text("Some embedded images exceed the server limit.").font(.footnote)
                }
                IsolatedMailWebView(
                    html: document,
                    onHeight: { height in
                        if abs(height - contentHeight) > 1 { contentHeight = height }
                    },
                    onLoaded: { contentLoaded = true },
                    onLink: { url in
                        link = url
                        showLink = true
                    },
                    findQuery: findActive ? find.query : "",
                    findIndex: findActive ? find.current : 0,
                    onFind: { count, y, current in
                        guard findActive else { return }
                        findY = y
                        if find.count != count { find.count = count }
                        if find.current != current { find.current = current }
                        if count > 0 { find.requestScroll(to: "find-web-\(id)") }
                    }
                )
                .id(document)
                .overlay(alignment: .top) {
                    // Anchor for the reader's scroll view: the current match's vertical position.
                    VStack(spacing: 0) {
                        Color.clear.frame(height: max(0, findY))
                        Color.clear.frame(height: 1).id("find-web-\(id)")
                    }
                    .allowsHitTesting(false)
                }
                .frame(height: contentLoaded ? max(44, contentHeight) : 80)
                .overlay { if !contentLoaded { ProgressView() } }
                .padding(.horizontal, -columnPadding)
            } else {
                ProgressView("Loading formatted message")
            }
        }
    }

    /// The `img-src` list of the page's CSP. Remote images load over HTTPS only: a plain
    /// `http:` image would be fetched unencrypted and can be swapped on the way.
    static func imageSources(remoteAllowed: Bool) -> String {
        remoteAllowed ? "data: https:" : "data:"
    }

    @MainActor private func load() async {
        document = nil
        error = nil
        contentLoaded = false
        contentHeight = 44
        do {
            let (data, response) = try await server.request(
                ["messages", id, "html"],
                query: [.init(name: "remote_images", value: allowImages ? "consent" : "policy")]
            )
            guard let html = String(data: data, encoding: .utf8) else {
                throw MailError("The formatted message could not be decoded.")
            }
            let imageSources = Self.imageSources(
                remoteAllowed: response.value(forHTTPHeaderField: "X-Remote-Images-Client") == "allowed"
            )
            hiddenImages = Int(response.value(forHTTPHeaderField: "X-Remote-Images-Blocked") ?? "") ?? 0
            truncatedImages = Int(response.value(forHTTPHeaderField: "X-Inline-Images-Truncated") ?? "") ?? 0
            document = MailLayout.document(html: html, imageSources: imageSources)
        } catch {
            guard !Task.isCancelled else { return }
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
            else { self.error = error.localizedDescription }
        }
    }
}

/// Forwards script messages to a weakly held target, so the web view's user content controller
/// does not retain the coordinator.
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

enum MailLayout {
    static func document(html: String, imageSources: String) -> String {
        // The page never zooms natively (that would grow the page sideways inside the reader column):
        // the web view's own pinch gesture drives `__notmuchUserZoom`, which the fit script combines
        // with its scale-to-fit factor.
        let viewport = "width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no"
        return """
        <!doctype html><meta name="viewport" content="\(viewport)">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src \(imageSources); style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <meta name="referrer" content="no-referrer">
        <style>html,body{touch-action:auto!important}body{box-sizing:border-box!important;min-width:0!important;margin:0;padding:0 14px;overflow-wrap:anywhere}img{max-width:100%;height:auto}pre{white-space:pre-wrap;overflow-wrap:anywhere}</style>
        \(html)
        """
    }

    /// Measure at the real column width, before applying the user's pinch.
    /// Restore the sender's styles before measuring again after rotation.
    static let fitScript = """
    (function () {
      const root = document.documentElement, body = document.body;
      if (!body) return;
      let viewWidth = 0, userZoom = 1, fitZoom = 1, pending = false;
      const originals = new Map();
      function zoom() {
        root.style.setProperty('zoom', String(fitZoom * userZoom), 'important');
      }
      function fit() {
        pending = false;
        const available = viewWidth || window.innerWidth;
        if (!available) return;
        originals.forEach((css, el) => { el.style.cssText = css; });
        originals.clear();
        root.style.setProperty('zoom', '1', 'important');
        body.style.setProperty('margin', '0', 'important');
        body.style.setProperty('padding', '0 14px', 'important');
        body.style.setProperty('width', available + 'px', 'important');
        if (root.scrollWidth > available + 1) {
          body.style.setProperty('padding', '0', 'important');
          // Batch geometry reads. Leave rows, cells, small icons and hidden
          // alternatives alone. A table may still need its intrinsic width.
          const wide = Array.from(body.querySelectorAll('table,div,section,article,main,img'))
            .filter(el => el.getBoundingClientRect().width > available + 1);
          for (const el of wide) {
            originals.set(el, el.style.cssText);
            el.style.setProperty('box-sizing', 'border-box', 'important');
            el.style.setProperty('min-width', '0', 'important');
            el.style.setProperty('width', '100%', 'important');
            if (el.tagName === 'IMG') el.style.setProperty('height', 'auto', 'important');
          }
        }
        const needed = Math.max(body.scrollWidth, root.scrollWidth);
        fitZoom = needed > available + 1 ? available / needed : 1;
        zoom();
        window.webkit.messageHandlers.mailLayout.postMessage(needed);
      }
      function schedule() {
        if (!pending) { pending = true; requestAnimationFrame(fit); }
      }
      window.__notmuchFit = function (width) { viewWidth = width; fit(); };
      window.__notmuchUserZoom = function (value) { userZoom = value; zoom(); };
      fit();
      window.addEventListener('load', schedule, true);
      window.addEventListener('error', schedule, true);
      window.addEventListener('resize', schedule);
    })();
    """
}

private struct IsolatedMailWebView: UIViewRepresentable {
    static let handlerName = "mailLayout"
    /// Highlights matches of a query in the app's own content world (page scripts stay disabled).
    /// Returns [count, y of the current match, its index]; an empty query clears the highlights.
    static let findScript = """
    (function () {
      var marks = [];
      function clear() {
        marks.forEach(function (m) {
          var p = m.parentNode;
          if (!p) { return; }
          p.replaceChild(document.createTextNode(m.textContent), m);
          p.normalize();
        });
        marks = [];
      }
      window.__notmuchFind = function (query, index) {
        clear();
        if (!query || !document.body) { return [0, 0, 0]; }
        var needle = query.toLowerCase();
        var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
          acceptNode: function (n) {
            var t = n.parentNode ? n.parentNode.nodeName : '';
            return (t === 'SCRIPT' || t === 'STYLE' || t === 'NOSCRIPT') ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT;
          }
        });
        var nodes = [];
        while (walker.nextNode()) { nodes.push(walker.currentNode); }
        nodes.forEach(function (node) {
          var text = node.nodeValue, lower = text.toLowerCase(), from = 0, at, frag = null;
          while ((at = lower.indexOf(needle, from)) >= 0) {
            if (!frag) { frag = document.createDocumentFragment(); }
            if (at > from) { frag.appendChild(document.createTextNode(text.slice(from, at))); }
            var m = document.createElement('mark');
            m.style.cssText = 'background:rgba(0,103,96,.28);color:inherit;border-radius:2px;padding:0';
            m.textContent = text.slice(at, at + needle.length);
            frag.appendChild(m);
            marks.push(m);
            from = at + needle.length;
          }
          if (frag) {
            if (from < text.length) { frag.appendChild(document.createTextNode(text.slice(from))); }
            node.parentNode.replaceChild(frag, node);
          }
        });
        if (!marks.length) { return [0, 0, 0]; }
        var cur = ((index % marks.length) + marks.length) % marks.length;
        marks[cur].style.cssText = 'background:#F2B35B;color:#000;border-radius:2px;padding:0';
        var rect = marks[cur].getBoundingClientRect();
        return [marks.length, rect.top + (window.scrollY || 0), cur];
      };
    })();
    """

    /// The view sizes to its content; the reader's scroll view scrolls it.
    let html: String
    let onHeight: (CGFloat) -> Void
    let onLoaded: () -> Void
    let onLink: (URL) -> Void
    var findQuery = ""
    var findIndex = 0
    var onFind: (Int, CGFloat, Int) -> Void = { _, _, _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(onHeight: onHeight, onLoaded: onLoaded, onLink: onLink)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(
            source: MailLayout.fitScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient
        ))
        controller.addUserScript(WKUserScript(
            source: Self.findScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient
        ))
        controller.add(WeakScriptHandler(context.coordinator), contentWorld: .defaultClient, name: Self.handlerName)
        config.userContentController = controller
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.isOpaque = true
        view.backgroundColor = .white
        view.underPageBackgroundColor = .white
        view.scrollView.backgroundColor = .white
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.scrollView.isScrollEnabled = false
        view.scrollView.bounces = false
        view.scrollView.showsVerticalScrollIndicator = false
        view.scrollView.showsHorizontalScrollIndicator = false
        context.coordinator.observe(view)
        context.coordinator.installZoomGestures(on: view)
        view.loadHTMLString(html, baseURL: nil)
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onHeight = onHeight
        context.coordinator.onLoaded = onLoaded
        context.coordinator.onLink = onLink
        context.coordinator.onFind = onFind
        context.coordinator.applyFind(query: findQuery, index: findIndex)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        let controller = uiView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: handlerName, contentWorld: .defaultClient)
        controller.removeAllUserScripts()
        coordinator.stop()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler, UIGestureRecognizerDelegate {
        var onFind: (Int, CGFloat, Int) -> Void = { _, _, _ in }
        private var userZoom: CGFloat = 1
        private var pinchStart: CGFloat = 1
        private var documentReady = false
        private var wantedFind: (query: String, index: Int) = ("", 0)
        private var appliedFind: (query: String, index: Int)?
        var onHeight: (CGFloat) -> Void
        var onLoaded: () -> Void
        var onLink: (URL) -> Void
        private var loadedDocument = false
        private weak var webView: WKWebView?
        private var observation: NSKeyValueObservation?
        private var fittedWidth: CGFloat = 0

        init(onHeight: @escaping (CGFloat) -> Void, onLoaded: @escaping () -> Void, onLink: @escaping (URL) -> Void) {
            self.onHeight = onHeight
            self.onLoaded = onLoaded
            self.onLink = onLink
        }

        func observe(_ view: WKWebView) {
            webView = view
            observation = view.scrollView.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
                self?.measure()
            }
        }

        func installZoomGestures(on view: WKWebView) {
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
            pinch.delegate = self
            view.addGestureRecognizer(pinch)
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
            doubleTap.numberOfTapsRequired = 2
            doubleTap.delegate = self
            view.addGestureRecognizer(doubleTap)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }

        @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
            if gesture.state == .began { pinchStart = userZoom }
            guard gesture.state == .began || gesture.state == .changed || gesture.state == .ended else { return }
            setZoom(ReaderZoom.clamped(pinchStart * gesture.scale))
        }

        @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
            if userZoom != 1 { setZoom(1) }
        }

        private func setZoom(_ value: CGFloat) {
            guard abs(value - userZoom) > 0.005 else { return }
            userZoom = value
            guard let view = webView else { return }
            // Zoomed in, a wide page needs sideways panning inside the reader column.
            view.scrollView.isScrollEnabled = value > 1.001
            view.scrollView.alwaysBounceVertical = false
            view.scrollView.isDirectionalLockEnabled = true
            view.evaluateJavaScript(
                "window.__notmuchUserZoom && window.__notmuchUserZoom(\(Double(value)))",
                in: nil, in: .defaultClient, completionHandler: nil
            )
        }

        /// Runs the find script when the wanted query or index changed and the page is ready.
        func applyFind(query: String, index: Int) {
            wantedFind = (query, index)
            guard documentReady, let view = webView else { return }
            if let applied = appliedFind, applied.query == query, applied.index == index { return }
            if appliedFind == nil, query.isEmpty { return }
            appliedFind = (query, index)
            guard let data = try? JSONSerialization.data(withJSONObject: [query]),
                  let array = String(data: data, encoding: .utf8) else { return }
            view.evaluateJavaScript(
                "window.__notmuchFind && window.__notmuchFind(\(array)[0], \(index))",
                in: nil, in: .defaultClient
            ) { [weak self] result in
                guard let self, case .success(let value) = result, let numbers = value as? [NSNumber],
                      numbers.count == 3 else { return }
                let current = numbers[2].intValue
                self.appliedFind = (query, current)
                DispatchQueue.main.async { self.onFind(numbers[0].intValue, CGFloat(numbers[1].doubleValue), current) }
            }
        }

        func stop() {
            observation?.invalidate()
            observation = nil
        }

        /// The native content height is the source of truth; it follows image loads and width changes.
        func measure() {
            if let view = webView, view.bounds.width > 0, abs(view.bounds.width - fittedWidth) > 0.5 {
                fittedWidth = view.bounds.width
                view.evaluateJavaScript(
                    "window.__notmuchFit && window.__notmuchFit(\(Double(fittedWidth)))",
                    in: nil, in: .defaultClient, completionHandler: nil
                )
            }
            guard let height = webView?.scrollView.contentSize.height, height > 0 else { return }
            DispatchQueue.main.async { [weak self] in self?.onHeight(height) }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            measure()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // Measurements before this point may have run before the fit script existed.
            fittedWidth = 0
            measure()
            documentReady = true
            appliedFind = nil
            applyFind(query: wantedFind.query, index: wantedFind.index)
            DispatchQueue.main.async { [weak self] in self?.onLoaded() }
        }

        func webView(
            _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = action.request.url else { decisionHandler(.cancel); return }
            if !loadedDocument && url.absoluteString == "about:blank" {
                loadedDocument = true
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated, let scheme = url.scheme?.lowercased(),
               ["https", "http", "mailto"].contains(scheme) {
                onLink(url)
            }
        }
    }
}

/// Pinch zoom of the formatted reader, the same 50 to 200 percent as the desktop reader.
enum ReaderZoom {
    static let minimum: CGFloat = 0.5
    static let maximum: CGFloat = 2

    static func clamped(_ value: CGFloat) -> CGFloat { min(max(value, minimum), maximum) }
}

final class DownloadedAttachment: Identifiable, Sendable {
    let url: URL

    init(data: Data, name: String) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let filename = name.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init)
        let safeName = filename.flatMap { [".", ".."].contains($0) ? nil : $0 } ?? "Attachment"
        url = directory.appending(path: safeName)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtection])
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

struct AttachmentPreview: View {
    let file: DownloadedAttachment
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            QuickLookPreview(file: file)
                .navigationTitle(file.url.lastPathComponent)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                    ToolbarItem(placement: .topBarTrailing) { ShareLink(item: file.url) }
                }
        }
    }
}

private struct QuickLookPreview: UIViewControllerRepresentable {
    let file: DownloadedAttachment

    func makeCoordinator() -> Coordinator { Coordinator(file: file) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let file: DownloadedAttachment

        init(file: DownloadedAttachment) { self.file = file }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            file.url as NSURL
        }
    }
}
