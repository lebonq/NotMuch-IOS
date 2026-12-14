import SwiftUI
import UniformTypeIdentifiers
import CoreImage
import CoreImage.CIFilterBuiltins

/// `POST /pairing`: a short-lived code and URL that pair another device.
struct PairingGrant: Decodable, Equatable {
    let code: String
    let url: String
    let expiresAt: String
    var qrSvg: String?

    var expires: Date? { SyncTime.parse(expiresAt) }
    /// The QR carries exactly the URL the server returned.
    var qrPayload: String { url }
}

enum PairingFormat {
    /// `ABCDEFGH` shown as `ABCD-EFGH`; other lengths pass through.
    static func displayCode(_ code: String) -> String {
        guard code.count == 8 else { return code }
        return String(code.prefix(4)) + "-" + String(code.suffix(4))
    }

    static func remaining(until expiry: Date, now: Date = Date()) -> String {
        let seconds = Int(expiry.timeIntervalSince(now).rounded(.up))
        if seconds <= 0 { return "Expired" }
        return "Expires in \(seconds / 60):" + String(format: "%02d", seconds % 60)
    }

    /// Copies the code for this iPhone only (no Universal Clipboard to other devices), and
    /// removes it from the pasteboard when the code expires.
    static func copy(_ grant: PairingGrant, now: Date = Date()) {
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: grant.code]],
            options: pasteboardOptions(expiry: grant.expires, now: now)
        )
    }

    static func pasteboardOptions(expiry: Date?, now: Date = Date()) -> [UIPasteboard.OptionsKey: Any] {
        // The server's codes last ten minutes: assume that if the time can't be read.
        [.localOnly: true, .expirationDate: expiry ?? now.addingTimeInterval(600)]
    }

    static func isExpired(_ expiry: Date, now: Date = Date()) -> Bool { expiry.timeIntervalSince(now) <= 0 }
}

enum QRCode {
    static func image(for text: String, scale: CGFloat = 8) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: scale, y: scale)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

struct PairDeviceView: View {
    let server: MailServer
    let onSessionExpired: (MailError) -> Void

    @State private var grant: PairingGrant?
    @State private var error: String?
    @State private var busy = false
    @State private var copied = false

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(Color.nmError).listRowBackground(Color.nmPanel) }
            if let grant {
                Section {
                    VStack(spacing: 14) {
                        Text(PairingFormat.displayCode(grant.code))
                            .font(.system(size: 34, weight: .semibold, design: .monospaced))
                            .textSelection(.enabled)
                            .accessibilityLabel("Pairing code " + grant.code.map(String.init).joined(separator: " "))
                        if let image = QRCode.image(for: grant.qrPayload) {
                            Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
                                .frame(width: 200, height: 200)
                                .padding(10).background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                                .accessibilityLabel("QR code for pairing")
                        }
                        countdown(grant)
                        Button {
                            PairingFormat.copy(grant)
                            copied = true
                        } label: {
                            Label(copied ? "Copied" : "Copy code", systemImage: "doc.on.doc").frame(minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .listRowBackground(Color.nmPanel)
            }
            Section {
                Button { Task { await create() } } label: {
                    Text(grant == nil ? "Show pairing code" : "New code").frame(maxWidth: .infinity, minHeight: 44)
                }
                .disabled(busy)
            } footer: {
                Text("On the other device choose Pair, then enter the code or scan the QR code. The code works once and expires quickly.")
            }
            .listRowBackground(Color.nmPanel)
        }
        .nmScreenBackground()
        .navigationTitle("Pair another device")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func countdown(_ grant: PairingGrant) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let expiry = grant.expires
            let text = expiry.map { PairingFormat.remaining(until: $0, now: context.date) } ?? ""
            Text(text)
                .font(.system(size: 14).monospacedDigit())
                .foregroundStyle(expiry.map { PairingFormat.isExpired($0, now: context.date) } == true ? Color.nmError : Color.nmMuted)
        }
    }

    @MainActor private func create() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let (data, _) = try await server.request(
                ["pairing"], method: "POST", headers: ["Idempotency-Key": UUID().uuidString.lowercased()])
            grant = try MailServer.decode(PairingGrant.self, from: data)
            copied = false
            error = nil
        } catch let failure as MailError {
            if failure.expired { onSessionExpired(failure) }
            else if failure.status == 403 { error = "This login is not allowed to pair another device." }
            else { error = failure.localizedDescription }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
