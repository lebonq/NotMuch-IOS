import SwiftUI

struct OfflineSettingsView: View {
    let server: MailServer
    let tagColors: [String: String]
    let onSessionExpired: (MailError) -> Void

    @ObservedObject private var sync = OfflineSync.shared
    @ObservedObject private var content = OfflineContent.shared
    @ObservedObject private var journal = OfflineJournal.shared
    private enum Choice: Hashable { case recent, week, month, threeMonths, custom }

    @State private var policy = OfflinePolicy()
    @State private var from = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    @State private var to = Date()
    @State private var usage = ConversationCache.Usage()
    @State private var storageError: String?
    @State private var confirmClearContent = false
    @State private var confirmClear = false
    @State private var changing = false

    private var status: MailIndexStatus { sync.status }
    private func mb(_ bytes: Double) -> String {
        (bytes / 1_000_000).formatted(.number.precision(.fractionLength(2))) + " MB"
    }

    var body: some View {
        List {
            Section("Storage") {
                storageBlock
                if let storageError { Text(storageError).foregroundStyle(Color.nmError) }
                Button("Clear downloaded conversations", role: .destructive) { confirmClearContent = true }
                    .disabled(changing)
            }
            Section {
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
                Text("Browse Inbox, All Mail, unread and labels without a connection. Opening a message works offline for the period chosen below; others need a connection.")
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
                Picker("Keep on this iPhone", selection: choice) {
                    Text("Recent conversations").tag(Choice.recent)
                    Text("Last week").tag(Choice.week)
                    Text("Last month").tag(Choice.month)
                    Text("Last 3 months").tag(Choice.threeMonths)
                    Text("Custom dates").tag(Choice.custom)
                }
                .pickerStyle(.menu)
                .frame(minHeight: 44)
                if choice.wrappedValue == .custom {
                    DatePicker("From", selection: $from, displayedComponents: .date)
                        .datePickerStyle(.compact)
                    DatePicker("To", selection: $to, displayedComponents: .date)
                        .datePickerStyle(.compact)
                }
                if policy.query(now: Date()) != nil {
                    Text(rangeText).font(.footnote).foregroundStyle(Color.nmMuted)
                    Text("New mail in this period downloads automatically. Your last 50 opened conversations stay too.")
                        .font(.footnote).foregroundStyle(Color.nmMuted)
                } else {
                    Text("Keeps the 50 conversations you opened most recently.")
                        .font(.footnote).foregroundStyle(Color.nmMuted)
                }
                Toggle("Include attachments", isOn: $policy.includeAttachments)
                    .disabled(policy.window == .recent)
                Toggle("Attachments on Wi-Fi only", isOn: $policy.attachmentsWifiOnly)
                    .disabled(policy.window == .recent || !policy.includeAttachments)
                Picker("Storage limit", selection: $policy.limitMB) {
                    ForEach(OfflinePolicy.limitChoices, id: \.self) { value in
                        Text(value >= 1000 ? "\(value / 1000) GB" : "\(value) MB").tag(value)
                    }
                }
                .disabled(policy.window == .recent)
                Text(statusText).font(.footnote).foregroundStyle(content.error == nil ? Color.nmMuted : Color.red)
                if content.running {
                    ProgressView(value: Double(content.done), total: Double(max(content.total, 1)))
                } else {
                    Button("Download now") { sync.restartContent(force: true) }
                        .disabled(policy.window == .recent)
                }
                if let note = content.message {
                    Text(note).font(.footnote).foregroundStyle(Color.nmMuted)
                }
            } header: {
                Text("Content")
            } footer: {
                Text("Attachments up to 10 MB. Larger ones open only with a connection. Mail syncs on any network; on cellular or a hotspot, attachments wait for Wi-Fi.")
            }
            Section {
                LabeledContent("Pending edits", value: journal.waiting.count.formatted())
                LabeledContent("Edits needing review", value: journal.needsAttention.count.formatted())
                NavigationLink("Changes made offline") { OfflineChangesView(server: server, tagColors: tagColors) }
            }
        }
        .navigationTitle("Offline mail")
        .task {
            policy = OfflinePolicy.load(origin: server.origin)
            if case .custom(let a, let b) = policy.window { from = a; to = b }
            await refreshUsage()
            sync.configure(server: server, onSessionExpired: onSessionExpired)
            sync.start()
        }
        .onChange(of: policy) { _, newValue in
            // Loading the saved settings changes nothing; an edit saves and syncs again.
            guard newValue != OfflinePolicy.load(origin: server.origin) else { return }
            newValue.save(origin: server.origin)
            sync.restartContent()
        }
        .onChange(of: from) { _, _ in applyCustom() }
        .onChange(of: to) { _, _ in applyCustom() }
        .onChange(of: content.running) { _, running in
            if !running { Task { await refreshUsage() } }
        }
        .confirmationDialog("Clear downloaded conversations?", isPresented: $confirmClearContent) {
            Button("Clear downloaded conversations", role: .destructive) { clearContent() }
        } message: {
            Text("The download window will switch to Recent conversations. Your mail list and pending edits stay on this iPhone.")
        }
        .confirmationDialog("Clear the offline mail list?", isPresented: $confirmClear) {
            Button("Turn Off and Clear List", role: .destructive) { set(.off) }
        } message: {
            Text("Pending edits are kept on this iPhone.")
        }
    }

    private var storageBlock: some View {
        let list = Double(status.bytes)
        let messages = Double(usage.messageBytes)
        let attachments = Double(usage.attachmentBytes)
        let limit = Double(policy.maxBytes)
        let barTotal = max(limit, messages + attachments, 1)
        func size(_ bytes: Double) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(size(messages + attachments)).font(.system(size: 32, weight: .semibold))
                Text("of \(size(limit)) limit").font(.footnote).foregroundStyle(Color.nmMuted)
            }
            GeometryReader { geo in
                HStack(spacing: 0) {
                    Rectangle().fill(Color.accentColor).frame(width: geo.size.width * CGFloat(messages / barTotal))
                    Rectangle().fill(Color.orange).frame(width: geo.size.width * CGFloat(attachments / barTotal))
                    Spacer(minLength: 0)
                }
                .background(Color.nmRaised)
                .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .frame(height: 10)
            HStack(spacing: 14) {
                legend(Color.accentColor, "Messages " + size(messages))
                legend(Color.orange, "Attachments " + size(attachments))
            }
            Text("\(usage.conversations) conversations · \(usage.messages) messages · \(usage.attachments) attachments")
                .font(.footnote).foregroundStyle(Color.nmMuted)
            Text("Mail list " + size(list))
                .font(.footnote).foregroundStyle(Color.nmMuted)
        }
        .padding(.vertical, 4)
    }

    private func legend(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(label).font(.caption).foregroundStyle(Color.nmSecondary)
        }
    }

    private var statusText: String {
        if policy.window == .recent { return "Keeps the conversations you open" }
        if content.running { return content.total > 0 ? "Saving \(content.done) of \(content.total)" : "Checking for new mail\u{2026}" }
        if let failure = content.error { return failure }
        if content.waitingForWiFi { return "Mail up to date \u{00B7} attachments wait for Wi-Fi" }
        if let last = content.lastSynced { return "Up to date \u{00B7} " + last.formatted(date: .omitted, time: .shortened) }
        return "Syncs automatically while the app is open"
    }

    private var choice: Binding<Choice> {
        Binding(
            get: {
                switch policy.window {
                case .recent: return .recent
                case .week: return .week
                case .month: return .month
                case .threeMonths: return .threeMonths
                case .custom: return .custom
                }
            },
            set: { value in
                switch value {
                case .recent: policy.window = .recent
                case .week: policy.window = .week
                case .month: policy.window = .month
                case .threeMonths: policy.window = .threeMonths
                case .custom: policy.window = .custom(from: from, to: to)
                }
            }
        )
    }

    private func applyCustom() {
        if case .custom = policy.window { policy.window = .custom(from: from, to: to) }
    }

    private var rangeText: String {
        let calendar = Calendar.current
        let start: String
        let end: String
        switch policy.window {
        case .custom(let a, let b):
            start = OfflinePolicy.day(min(a, b), calendar)
            end = OfflinePolicy.day(max(a, b), calendar)
        default:
            let query = policy.query(now: Date()) ?? ""
            start = String(query.dropFirst(5).prefix(10))
            end = OfflinePolicy.day(Date(), calendar)
        }
        return "From \(start) to \(end)"
    }

    @MainActor private func refreshUsage() async {
        do {
            usage = try await ConversationCache.shared.usage(session: server.token)
            storageError = nil
        } catch { storageError = error.localizedDescription }
    }

    private func clearContent() {
        changing = true
        var next = policy
        next.window = .recent
        next.save(origin: server.origin)
        policy = next
        Task {
            await sync.stopAndWait()
            defer { changing = false }
            do {
                try await ConversationCache.shared.clearContent(session: server.token)
                await refreshUsage()
            } catch { storageError = error.localizedDescription }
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
