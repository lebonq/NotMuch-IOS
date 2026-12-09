import SwiftUI

struct OfflineSettingsView: View {
    let server: MailServer
    let tagColors: [String: String]
    let onSessionExpired: (MailError) -> Void

    @ObservedObject private var sync = OfflineSync.shared
    @ObservedObject private var journal = OfflineJournal.shared
    @State private var confirmClear = false
    @State private var changing = false

    private var status: MailIndexStatus { sync.status }
    private func mb(_ bytes: Double) -> String {
        (bytes / 1_000_000).formatted(.number.precision(.fractionLength(2))) + " MB"
    }

    var body: some View {
        List {
            Section {
                LabeledContent("List storage", value: mb(Double(status.bytes)))
                LabeledContent("Messages saved", value: status.saved.formatted())
                if status.rebuilding {
                    ProgressView(value: Double(status.downloaded), total: Double(max(1, status.total))) {
                        Text("\(status.downloaded.formatted()) of \(status.total.formatted()) downloaded")
                    }
                    if status.downloaded > 0 {
                        let estimate = Double(status.bytes) * Double(status.total) / Double(status.saved + status.downloaded)
                        LabeledContent("Estimated list size", value: mb(estimate))
                    }
                } else if sync.running && status.mode == .enabled {
                    ProgressView("Checking for mail")
                }
                if let date = status.synced {
                    LabeledContent("Last synced", value: date.formatted(date: .abbreviated, time: .shortened))
                }
            } footer: {
                Text("Browse Inbox, All Mail, unread and labels without a connection. Opening messages or attachments requires a connection.")
            }
            Section {
                if sync.supported == false {
                    Text("Upgrade the server to download the full offline mail list.")
                }
                if let error = sync.error {
                    Text(error).foregroundStyle(.red)
                    Button("Retry") { sync.start() }
                        .disabled(status.mode != .enabled || sync.running)
                }
                if status.mode == .off {
                    Button("Turn On") { set(.enabled) }.disabled(sync.supported == false || changing)
                } else {
                    Button(status.mode == .paused ? "Resume" : "Pause") {
                        set(status.mode == .paused ? .enabled : .paused)
                    }
                    .disabled(changing || sync.supported == false)
                    Button("Turn Off and Clear List", role: .destructive) { confirmClear = true }
                        .disabled(changing)
                }
            }
            Section {
                LabeledContent("Pending edits", value: journal.waiting.count.formatted())
                LabeledContent("Edits needing review", value: journal.needsAttention.count.formatted())
                NavigationLink("Changes made offline") { OfflineChangesView(server: server, tagColors: tagColors) }
            }
        }
        .navigationTitle("Offline mail")
        .task {
            sync.configure(server: server, onSessionExpired: onSessionExpired)
            sync.start()
        }
        .confirmationDialog("Clear the offline mail list?", isPresented: $confirmClear) {
            Button("Turn Off and Clear List", role: .destructive) { set(.off) }
        } message: {
            Text("Pending edits are kept on this iPhone.")
        }
    }

    private func set(_ mode: MailIndexMode) {
        changing = true
        Task {
            await sync.setMode(mode)
            changing = false
        }
    }
}
