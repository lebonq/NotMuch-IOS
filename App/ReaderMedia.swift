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
                IsolatedMailWebView(html: document) { url in
                    link = url
                    showLink = true
                }
                .id(document)
            } else {
                ProgressView("Loading formatted message")
            }
        }
    }

    @MainActor private func load() async {
        document = nil
        error = nil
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
            document = """
            <!doctype html><meta name="viewport" content="width=device-width, initial-scale=1">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src \(imageSources); style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
            <meta name="referrer" content="no-referrer">
            <style>body{overflow-wrap:anywhere;margin:12px}img{max-width:100%;height:auto}</style>
            \(html)
            """
        } catch {
            guard !Task.isCancelled else { return }
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
            else { self.error = error.localizedDescription }
        }
    }
}

private struct IsolatedMailWebView: UIViewRepresentable {
    let html: String
    let onLink: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onLink: onLink) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.loadHTMLString(html, baseURL: nil)
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onLink: (URL) -> Void
        private var loadedDocument = false

        init(onLink: @escaping (URL) -> Void) { self.onLink = onLink }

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
