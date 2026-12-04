import AVFoundation
import SwiftUI
import VisionKit

@main
struct NotMuchRustIOSApp: App {
    var body: some Scene {
        WindowGroup {
            InboxView()
        }
    }
}

private struct InboxView: View {
    @State private var address = ""
    @State private var code = ""
    @State private var server: MailServer?
    @State private var page: MailPage?
    @State private var tagColors: [String: String] = [:]
    @State private var tagColorWarning = false
    @State private var error: String?
    @State private var busy = false
    @State private var restored = false
    @State private var scanning = false

    var body: some View {
        NavigationStack {
            if let server {
                inbox(server)
            } else {
                connectionForm
            }
        }
        .task {
            guard !restored else { return }
            restored = true
            do {
                if let saved = try SessionStore.load() {
                    address = saved.origin.absoluteString
                    server = saved
                    await refresh(saved)
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
        .sheet(isPresented: $scanning) {
            NavigationStack {
                QRScanner(onCode: acceptQR, onError: { message in
                    error = message
                    scanning = false
                })
                .navigationTitle("Scan pairing QR code")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Cancel") { scanning = false } }
            }
        }
    }

    private var connectionForm: some View {
        Form {
            Section {
                TextField("https://mail.example.com", text: $address)
                    .accessibilityLabel("Server address")
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Pairing code", text: $code)
                    .autocorrectionDisabled()
                Button("Scan pairing QR code", systemImage: "qrcode.viewfinder") {
                    Task { await openScanner() }
                }
            } header: {
                Text("Server")
            } footer: {
                Text("Use the pairing code from your NotMuch Rust server. Connect this iPhone to the same Tailscale login.")
            }
            Button("Pair and show mail") { Task { await connect() } }
                .disabled(address.isEmpty || code.isEmpty)
            if let error { Text(error).foregroundStyle(.red) }
            if busy { ProgressView() }
        }
        .disabled(busy)
        .navigationTitle("Connect to mail")
    }

    private func inbox(_ server: MailServer) -> some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            if tagColorWarning {
                Text("Couldn’t load custom tag colors. Pull down to retry.")
                    .foregroundStyle(.secondary)
            }
            if let page {
                if page.skipped > 0 {
                    Text("Unreadable messages in this page: \(page.skipped)")
                        .foregroundStyle(.secondary)
                }
                if page.messages.isEmpty && page.skipped == 0 {
                    Text("No messages").foregroundStyle(.secondary)
                }
                ForEach(page.messages) { message in
                    VStack(alignment: .leading, spacing: 4) {
                        NavigationLink {
                            ConversationReader(server: server, selected: message, tagColors: tagColors)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(message.senderName.isEmpty ? message.sender : message.senderName)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Text(message.subject.isEmpty ? "(No subject)" : message.subject)
                                    .fontWeight(message.tags.contains("unread") ? .semibold : .regular)
                                if let date = message.date {
                                    Text(date).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        if !message.tags.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 5) {
                                    ForEach(message.tags, id: \.self) { tag in
                                        TagBadge(name: tag, override: tagColors[tag])
                                    }
                                }
                            }
                        }
                    }
                }
            } else if busy {
                ProgressView("Loading mail")
            } else {
                Button("Retry") { Task { await refresh(server) } }
            }
        }
        .navigationTitle("Recent mail")
        .refreshable { await refresh(server) }
        .toolbar {
            Button("Disconnect") {
                do { try disconnect() } catch { self.error = error.localizedDescription }
            }
            .disabled(busy)
        }
    }

    @MainActor private func connect() async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let origin = try MailServer.address(address)
            let normalizedCode = try MailServer.pairingCode(code)
            let paired = try await MailServer.pair(origin: origin, code: normalizedCode)
            code = ""
            try SessionStore.save(paired)
            server = paired
            await loadMessages(paired)
        } catch {
            self.error = error.localizedDescription
        }
    }

    @MainActor private func refresh(_ server: MailServer) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        await loadMessages(server)
    }

    @MainActor private func loadMessages(_ server: MailServer) async {
        error = nil
        do {
            page = try await server.recentMessages()
            do {
                tagColors = try await server.tagColors()
                tagColorWarning = false
            } catch {
                tagColorWarning = true
            }
        } catch let failure as MailError where failure.expired {
            // Clear the inbox even if deleting the local credential fails.
            self.server = nil
            clearInbox()
            do {
                try SessionStore.clear()
                error = failure.localizedDescription
            } catch {
                self.error = "\(failure.localizedDescription) \(error.localizedDescription)"
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func disconnect() throws {
        try SessionStore.clear()
        server = nil
        clearInbox()
        error = nil
    }

    private func clearInbox() {
        page = nil
        tagColors = [:]
        tagColorWarning = false
    }

    @MainActor private func openScanner() async {
        error = nil
        guard DataScannerViewController.isSupported else {
            error = "QR scanning is unavailable on this device. Enter the code manually."
            return
        }
        let allowed: Bool
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: allowed = true
        case .notDetermined: allowed = await AVCaptureDevice.requestAccess(for: .video)
        default: allowed = false
        }
        guard allowed, DataScannerViewController.isAvailable else {
            error = "Allow camera access in Settings or enter the code manually."
            return
        }
        scanning = true
    }

    private func acceptQR(_ payload: String) {
        scanning = false
        do {
            guard let fragment = URLComponents(string: payload)?.fragment,
                  fragment.hasPrefix("pair=") else {
                throw MailError("This QR code is not a NotMuch Rust pairing link.")
            }
            let origin = try MailServer.address(payload, scanning: true)
            let scannedCode = try MailServer.pairingCode(String(fragment.dropFirst(5)))
            address = origin.absoluteString
            code = scannedCode
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
