import QuickLook
import SwiftUI
import WebKit

struct FormattedMessageView: View {
    let server: MailServer
    let id: String
    let onSessionExpired: (MailError) -> Void
    var embedded = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var document: String?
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
        Group {
            if embedded {
                documentView
            } else {
                NavigationStack {
                    documentView
                        .navigationTitle("Formatted message")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("Done") { dismiss() } }
                }
            }
        }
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
                    html: document, scrolls: !embedded,
                    onHeight: { height in
                        if abs(height - contentHeight) > 1 { contentHeight = height }
                    },
                    onLoaded: { contentLoaded = true },
                    onLink: { url in
                        link = url
                        showLink = true
                    }
                )
                .id(document)
                .frame(height: embedded ? (contentLoaded ? max(44, contentHeight) : 80) : nil)
                .overlay { if !contentLoaded { ProgressView() } }
                .padding(.horizontal, embedded ? -columnPadding : 0)
            } else {
                ProgressView("Loading formatted message")
            }
        }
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
            let imageSources = response.value(forHTTPHeaderField: "X-Remote-Images-Client") == "allowed"
                ? "data: https: http:" : "data:"
            hiddenImages = Int(response.value(forHTTPHeaderField: "X-Remote-Images-Blocked") ?? "") ?? 0
            truncatedImages = Int(response.value(forHTTPHeaderField: "X-Inline-Images-Truncated") ?? "") ?? 0
            // The embedded view never zooms by itself; the full-screen sheet stays pinch-zoomable.
            let viewport = embedded
                ? "width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no"
                : "width=device-width, initial-scale=1"
            document = """
            <!doctype html><meta name="viewport" content="\(viewport)">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src \(imageSources); style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
            <meta name="referrer" content="no-referrer">
            <style>html,body{touch-action:auto!important}body{margin:0;padding:0 14px;overflow-wrap:anywhere}img{max-width:100%;height:auto}</style>
            \(html)
            """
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

private struct IsolatedMailWebView: UIViewRepresentable {
    static let handlerName = "mailLayout"
    /// Runs in the app's own content world, so it still executes while page scripts are disabled.
    /// A document wider than the view (newsletter tables) is zoomed down to fit with no side padding
    /// so its own backgrounds reach the edges; other mails keep the text margin.
    static let fitScript = """
    (function () {
      var viewWidth = 0;
      function fit() {
        var root = document.documentElement, body = document.body;
        if (!root || !body) { return; }
        root.style.removeProperty('zoom');
        body.style.setProperty('padding', '0', 'important');
        body.style.setProperty('margin', '0', 'important');
        var available = viewWidth || window.innerWidth, needed = root.scrollWidth;
        if (needed > available + 1) {
          root.style.setProperty('zoom', String(available / needed));
        } else {
          body.style.removeProperty('padding');
          body.style.removeProperty('margin');
        }
        window.webkit.messageHandlers.mailLayout.postMessage(needed);
      }
      // The app passes the web view's real width: WebKit may widen the layout viewport
      // to overflowing content, which would make innerWidth match the content.
      window.__notmuchFit = function (width) { viewWidth = width; fit(); };
      fit();
      window.addEventListener('load', fit);
      window.addEventListener('resize', fit);
    })();
    """

    let html: String
    /// The full-screen sheet scrolls and zooms itself; the embedded view sizes to its content.
    let scrolls: Bool
    let onHeight: (CGFloat) -> Void
    let onLoaded: () -> Void
    let onLink: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onHeight: onHeight, onLoaded: onLoaded, onLink: onLink)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(
            source: Self.fitScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient
        ))
        controller.add(WeakScriptHandler(context.coordinator), contentWorld: .defaultClient, name: Self.handlerName)
        config.userContentController = controller
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.isOpaque = true
        view.backgroundColor = .white
        view.underPageBackgroundColor = .white
        view.scrollView.backgroundColor = .white
        view.scrollView.contentInsetAdjustmentBehavior = scrolls ? .automatic : .never
        if !scrolls {
            view.scrollView.isScrollEnabled = false
            view.scrollView.bounces = false
            view.scrollView.showsVerticalScrollIndicator = false
            view.scrollView.showsHorizontalScrollIndicator = false
        }
        context.coordinator.observe(view)
        view.loadHTMLString(html, baseURL: nil)
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onHeight = onHeight
        context.coordinator.onLoaded = onLoaded
        context.coordinator.onLink = onLink
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        let controller = uiView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: handlerName, contentWorld: .defaultClient)
        controller.removeAllUserScripts()
        coordinator.stop()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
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
