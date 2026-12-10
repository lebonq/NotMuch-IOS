import AVFoundation
import SwiftUI
import VisionKit

enum PairingCode {
    static let alphabet = "23456789ABCDEFGHJKMNPQRSTVWXYZ"

    /// Eight characters from the server alphabet, or nil. Spaces, dashes and case are ignored.
    static func normalize(_ s: String) -> String? {
        let compact = s.filter { !$0.isWhitespace && $0 != "-" }.uppercased()
        guard compact.count == 8, compact.allSatisfy({ alphabet.contains($0) }) else { return nil }
        return compact
    }

    /// Live formatting while typing: uppercase letters and digits only, at most 8, grouped XXXX-XXXX.
    static func display(_ s: String) -> String {
        let letters = Array(s.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(8))
        if letters.count <= 4 { return String(letters) }
        return String(letters[0..<4]) + "-" + String(letters[4...])
    }
}

private enum Reach { case unknown, checking, reachable, unreachable }

struct ConnectView: View {
    let initialAddress: String
    let notice: String?
    let onOpen: (MailServer) -> Void

    @State private var address: String
    @State private var code = ""
    @State private var error: String?
    @State private var busy = false
    @State private var scanning = false
    @State private var reach = Reach.unknown
    @State private var paired: MailServer?
    @State private var serverOK = false
    @State private var accountCount: Int?
    @State private var mailboxesOK = false

    init(initialAddress: String, notice: String?, onOpen: @escaping (MailServer) -> Void) {
        self.initialAddress = initialAddress
        self.notice = notice
        self.onOpen = onOpen
        _address = State(initialValue: initialAddress)
        _error = State(initialValue: notice)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let paired { ready(paired) } else { pairStep }
            }
            .nmScreenBackground()
            .scrollDismissesKeyboard(.interactively)
            .navigationBarTitleDisplayMode(.inline)
        }
        .onChange(of: notice) { _, value in if let value { error = value } }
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
            .nmSheetChrome()
        }
    }

    // MARK: Step 1

    private var pairStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "envelope.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Color.nmBackground)
                    .frame(width: 22, height: 22)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityHidden(true)
                Text("NotMuch").font(.system(size: 15, weight: .bold)).foregroundStyle(Color.nmText)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Connect to your mail server")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(Color.nmText)
                Text("Pair this phone with your NotMuch server over Tailscale.")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.nmMuted)
            }
            Button {
                Task { await openScanner() }
            } label: {
                Label("Scan pairing QR code", systemImage: "qrcode.viewfinder")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .foregroundStyle(Color.nmBackground)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 10))
            }
            HStack(spacing: 10) {
                Rectangle().fill(Color.nmLine).frame(height: 1)
                Text("or enter manually").font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.nmFaint)
                Rectangle().fill(Color.nmLine).frame(height: 1)
            }
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader("Server address")
                TextField("https://mail.example.com", text: $address)
                    .accessibilityLabel("Server address")
                    .font(.system(size: 16))
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .modifier(FieldBox())
                reachLine
            }
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader("Pairing code")
                TextField("XXXX-XXXX", text: $code)
                    .accessibilityLabel("Pairing code")
                    .font(.system(size: 24, weight: .medium, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .modifier(FieldBox())
                    .onChange(of: code) { _, value in
                        let formatted = PairingCode.display(value)
                        if formatted != value { code = formatted }
                    }
            }
            if let error {
                Text(error).font(.system(size: 13)).foregroundStyle(Color.nmError)
            }
            Button {
                Task { await connect() }
            } label: {
                Group {
                    if busy { ProgressView() } else { Text("Open your mail") }
                }
                .font(.system(size: 15, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 48)
                .foregroundStyle(canConnect ? Color.nmBackground : Color.nmMuted)
                .background(canConnect ? Color.accentColor : Color.nmRaised, in: RoundedRectangle(cornerRadius: 10))
            }
            .accessibilityLabel("Pair and show mail")
            .disabled(!canConnect || busy)
            VStack(alignment: .leading, spacing: 6) {
                Text("Open Settings \u{203A} Server \u{203A} Pair a phone on your computer. Use the same Tailscale login. The code is valid for 10 minutes and works once.")
            }
            .font(.system(size: 15))
            .foregroundStyle(Color.nmSecondary)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.nmPanel, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.nmLine))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .disabled(busy)
        .task(id: address) { await checkHealth() }
    }

    private var canConnect: Bool { !address.isEmpty && PairingCode.normalize(code) != nil }

    @ViewBuilder private var reachLine: some View {
        switch reach {
        case .reachable:
            Label("Reachable", systemImage: "checkmark").font(.system(size: 12)).foregroundStyle(Color.nmOK)
        case .unreachable:
            Label("Not reachable", systemImage: "exclamationmark.triangle")
                .font(.system(size: 12)).foregroundStyle(Color.nmWarn)
        case .checking:
            Text("Checking…").font(.system(size: 12)).foregroundStyle(Color.nmMuted)
        case .unknown:
            EmptyView()
        }
    }

    // MARK: Step 2

    private func ready(_ server: MailServer) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Almost ready").font(.system(size: 24, weight: .bold)).foregroundStyle(Color.nmText)
                Text("Checking your server before opening mail.")
                    .font(.system(size: 13)).foregroundStyle(Color.nmMuted)
            }
            VStack(spacing: 0) {
                checkRow("Server reachable", server.origin.host ?? server.origin.absoluteString, done: serverOK, mono: true)
                Divider().overlay(Color.nmDivider)
                checkRow("Paired", "Signed in for 90 days", done: true, mono: false)
                Divider().overlay(Color.nmDivider)
                checkRow(
                    "Mail database",
                    accountCount.map { "\($0) account\($0 == 1 ? "" : "s")" } ?? "In progress",
                    done: accountCount != nil, mono: false)
                Divider().overlay(Color.nmDivider)
                checkRow("Mailboxes loaded", mailboxesOK ? "Done" : "In progress", done: mailboxesOK, mono: false)
            }
            .background(Color.nmPanel, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.nmLine))
            Button {
                onOpen(server)
            } label: {
                Text("Open Inbox")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .foregroundStyle(Color.nmBackground)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .task { await runChecks(server) }
    }

    private func checkRow(_ title: String, _ detail: String, done: Bool, mono: Bool) -> some View {
        HStack(spacing: 10) {
            Circle().fill(done ? Color.nmOK : Color.nmLine).frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.nmText)
                Text(detail)
                    .font(.system(size: 12, design: mono ? .monospaced : .default))
                    .foregroundStyle(Color.nmMuted)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }

    @MainActor private func runChecks(_ server: MailServer) async {
        let health = try? await URLSession.shared.data(from: server.origin.appending(path: "api/v1/health"))
        if let response = health?.1, (response as? HTTPURLResponse)?.statusCode == 200 {
            serverOK = true
        }
        let accountReply = try? await server.request(["accounts"])
        if let data = accountReply?.0,
           let accounts = try? MailServer.decode([ManagedAccount].self, from: data) {
            accountCount = accounts.count
        } else {
            accountCount = 0
        }
        if (try? await server.request(["preferences"])) != nil { mailboxesOK = true }
    }

    // MARK: Logic

    @MainActor private func checkHealth() async {
        reach = .unknown
        guard let origin = try? MailServer.address(address) else { return }
        reach = .checking
        try? await Task.sleep(for: .milliseconds(600))
        if Task.isCancelled { return }
        var request = URLRequest(url: origin.appending(path: "api/v1/health"))
        request.timeoutInterval = 8
        let ok = (try? await URLSession.shared.data(for: request))
            .map { ($0.1 as? HTTPURLResponse)?.statusCode == 200 } ?? false
        if Task.isCancelled { return }
        reach = ok ? .reachable : .unreachable
    }

    @MainActor private func connect() async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let origin = try MailServer.address(address)
            let normalizedCode = try MailServer.pairingCode(code)
            let result = try await MailServer.pair(origin: origin, code: normalizedCode)
            code = ""
            do {
                try SessionStore.save(result)
            } catch {
                // The single-use code is spent; do not leave the new session orphaned on the server.
                _ = try? await result.request(["session"], method: "DELETE")
                self.error = "The pairing code was used, but this iPhone could not save the session (\(error.localizedDescription)). Generate a new pairing code and try again."
                return
            }
            paired = result
        } catch {
            self.error = error.localizedDescription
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
            code = PairingCode.display(scannedCode)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct FieldBox: ViewModifier {
    func body(content: Content) -> some View {
        content.nmField().frame(minHeight: 52)
    }
}
