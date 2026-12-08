import SwiftUI

/// Full-width message shown in place of a list when the server cannot be reached and no
/// saved mail fits the view.
struct OfflineStateView: View {
    let title: String
    let message: String
    var retryTitle = "Try again"
    let onRetry: () -> Void
    var settingsTitle: String?
    var onSettings: (() -> Void)?

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle().fill(Color.nmRaised).frame(width: 72, height: 72)
                Circle().stroke(Color.nmLine, lineWidth: 1).frame(width: 72, height: 72)
                Image(systemName: "wifi.slash")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(Color.nmMuted)
            }
            .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color.nmText)
                Text(message)
                    .font(.system(size: 14))
                    .foregroundStyle(Color.nmSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 8) {
                Button(action: onRetry) {
                    Label(retryTitle, systemImage: "arrow.clockwise")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(maxWidth: 240)
                }
                .buttonStyle(.borderedProminent)
                if let settingsTitle, let onSettings {
                    Button(action: onSettings) {
                        Text(settingsTitle).font(.system(size: 14, weight: .medium))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.top, 4)
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 48)
        .frame(maxWidth: .infinity)
    }
}

/// Thin line above a list of saved mail, saying that it comes from this iPhone.
struct OfflineBanner: View {
    let text: String
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.slash").font(.system(size: 12, weight: .semibold))
            Text(text).font(.system(size: 13)).lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 4)
            Button(action: onRetry) {
                Text("Retry").font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Color.accentColor)
            .frame(minWidth: 44, minHeight: 44)
        }
        .foregroundStyle(Color.nmSecondary)
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(Color.nmRaised, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.nmLine, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

enum OfflineText {
    /// Explains an empty offline view: nothing saved at all, or nothing saved for this view.
    static func emptyMessage(savedAnything: Bool, place: String) -> String {
        savedAnything
            ? "No mail saved on this iPhone belongs to \(place). It will show here once the server is reachable."
            : "Nothing is saved on this iPhone yet. Choose a period in Offline mail to read your mail without a connection."
    }
}
