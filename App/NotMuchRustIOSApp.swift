import AVFoundation
import SwiftUI
import VisionKit

@main
struct NotMuchRustIOSApp: App {
    @AppStorage("mail-appearance") private var theme = "system"

    var body: some Scene {
        WindowGroup {
            InboxView()
                .preferredColorScheme(theme == "light" ? .light : theme == "dark" ? .dark : nil)
        }
    }
}

private struct InboxView: View {
    @State private var address = ""
    @State private var code = ""
    @State private var server: MailServer?
    @State private var error: String?
    @State private var busy = false
    @State private var restored = false
    @State private var scanning = false

    var body: some View {
        Group {
            if let server {
                MailboxView(server: server, onDisconnect: disconnect, onSessionExpired: expireSession)
                    .id(server.token)
            } else {
                NavigationStack { connectionForm }
            }
        }
        .task {
            guard !restored else { return }
            restored = true
            #if DEBUG
            if UIFixtureMode.isActive {
                server = UIFixtureMode.server
                return
            }
            #endif
            do {
                if let saved = try SessionStore.load() {
                    address = saved.origin.absoluteString
                    server = saved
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
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func disconnect() async throws {
        guard let server else { return }
        var notice: String?
        do { _ = try await server.request(["session"], method: "DELETE") }
        catch let failure as MailError where failure.expired {}
        catch { notice = "Server sign-out could not be confirmed. This iPhone was disconnected. \(error.localizedDescription)" }
        try SessionStore.clear()
        self.server = nil
        self.error = notice
        do { try await ConversationCache.shared.invalidate(session: server.token) }
        catch { self.error = [notice, "Offline copies could not be cleared."].compactMap { $0 }.joined(separator: " ") }
    }

    private func expireSession(_ failure: MailError) {
        guard let expiredSession = server?.token else { return }
        server = nil
        do {
            try SessionStore.clear()
            error = failure.localizedDescription
        } catch {
            self.error = "\(failure.localizedDescription) \(error.localizedDescription)"
        }
        Task {
            do { try await ConversationCache.shared.invalidate(session: expiredSession) }
            catch { self.error = "\(failure.localizedDescription) Offline copies could not be cleared." }
        }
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
