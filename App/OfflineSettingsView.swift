import SwiftUI

struct OfflineSettingsView: View {
    let server: MailServer
    let tagColors: [String: String]
    let pageSize: Int
    let onSessionExpired: (MailError) -> Void

    private enum Choice: Hashable { case recent, week, month, threeMonths, custom }

    @State private var policy = OfflinePolicy()
    @State private var from = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    @State private var to = Date()
    @State private var usage = (count: 0, bytes: 0)
    @State private var error: String?
    @State private var confirmClear = false
    @ObservedObject private var sync = OfflineSync.shared

    var body: some View {
        Form {
            if let error { Text(error).foregroundStyle(Color.nmError).listRowBackground(Color.nmPanel) }
            Section {
                storageBlock
            } header: { SectionHeader("Storage") }
            .listRowBackground(Color.nmPanel)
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
                        .nmField()
                    DatePicker("To", selection: $to, displayedComponents: .date)
                        .datePickerStyle(.compact)
                        .nmField()
                }
                if let query = policy.query(now: Date()) {
                    Text(rangeText).font(.footnote).foregroundStyle(Color.nmMuted)
                    Text(query).font(.footnote.monospaced()).foregroundStyle(Color.nmMuted)
                    Text("New mail in this period downloads automatically. Your last 50 opened conversations stay too.")
                        .font(.footnote).foregroundStyle(Color.nmMuted)
                } else {
                    Text("Keeps the 50 conversations you opened most recently.")
                        .font(.footnote).foregroundStyle(Color.nmMuted)
                }
            } header: { SectionHeader("Keep on this iPhone") }
            .listRowBackground(Color.nmPanel)
            Section {
                Toggle("Include attachments", isOn: $policy.includeAttachments)
                    .disabled(policy.window == .recent)
                Text("Attachments up to 10 MB. Larger ones open only with a connection.")
                    .font(.footnote).foregroundStyle(Color.nmMuted)
                Toggle("Attachments on Wi-Fi only", isOn: $policy.attachmentsWifiOnly)
                    .disabled(policy.window == .recent || !policy.includeAttachments)
                Text("Mail syncs on Wi-Fi and cellular data. On cellular or a hotspot, attachments wait for Wi-Fi.")
                    .font(.footnote).foregroundStyle(Color.nmMuted)
                Picker("Storage limit", selection: $policy.limitMB) {
                    ForEach(OfflinePolicy.limitChoices, id: \.self) { value in
                        Text(value >= 1000 ? "\(value / 1000) GB" : "\(value) MB").tag(value)
                    }
                }
                .disabled(policy.window == .recent)
            } header: { SectionHeader("Options") }
            .listRowBackground(Color.nmPanel)
            Section {
                HStack(spacing: 8) {
                    Circle().fill(statusColor).frame(width: 8, height: 8)
                    Text(statusText).font(.footnote).foregroundStyle(Color.nmSecondary)
                }
                if sync.running {
                    ProgressView(value: Double(sync.done), total: Double(max(sync.total, 1)))
                } else {
                    Button("Sync now") { sync.start(manual: true) }
                        .buttonStyle(.borderedProminent)
                        .disabled(policy.window == .recent)
                }
                if let note = sync.message {
                    Text(note).font(.footnote).foregroundStyle(Color.nmMuted)
                }
                NavigationLink("Changes made offline") {
                    OfflineChangesView(server: server, tagColors: tagColors)
                }
                Button("Clear offline mail", role: .destructive) { confirmClear = true }
                    .buttonStyle(.bordered)
                Text("Saved mail shows in your mailboxes when the server can’t be reached. Only this iPhone; the server keeps every message.")
                    .font(.footnote).foregroundStyle(Color.nmMuted)
            }
            .listRowBackground(Color.nmPanel)
        }
        .nmScreenBackground()
        .listSectionSpacing(.compact)
        .environment(\.defaultMinListRowHeight, 36)
        .navigationTitle("Offline mail")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            policy = OfflinePolicy.load(origin: server.origin)
            if case .custom(let a, let b) = policy.window { from = a; to = b }
            await refreshUsage()
        }
        .onChange(of: policy) { _, newValue in
            // Loading the saved settings changes nothing; an edit saves and syncs again.
            guard newValue != OfflinePolicy.load(origin: server.origin) else { return }
            newValue.save(origin: server.origin)
            sync.restart()
        }
        .onChange(of: from) { _, _ in applyCustom() }
        .onChange(of: to) { _, _ in applyCustom() }
        .onChange(of: sync.running) { _, running in
            if !running { Task { await refreshUsage() } }
        }
        .confirmationDialog("Clear all offline mail from this iPhone?", isPresented: $confirmClear) {
            Button("Clear offline mail", role: .destructive) {
                Task {
                    do {
                        try await ConversationCache.shared.clear(session: server.token)
                        await refreshUsage()
                    } catch { self.error = error.localizedDescription }
                }
            }
        }
    }

    private var statusText: String {
        if policy.window == .recent { return "Keeps the conversations you open" }
        if sync.running { return sync.total > 0 ? "Syncing \(sync.done) of \(sync.total)" : "Checking for new mail\u{2026}" }
        if let failure = sync.error { return failure }
        if sync.waitingForWiFi { return "Mail up to date \u{00B7} attachments wait for Wi-Fi" }
        if let last = sync.lastSynced { return "Up to date \u{00B7} " + last.formatted(date: .omitted, time: .shortened) }
        return "Syncs automatically while the app is open"
    }

    private var statusColor: Color {
        if sync.running || sync.waitingForWiFi { return Color.nmWarn }
        if sync.error != nil { return Color.nmError }
        return Color.nmOK
    }

    private var storageBlock: some View {
        let limitBytes = Double(max(policy.maxBytes, 1))
        let fraction = min(1.0, max(0.0, Double(usage.bytes) / limitBytes))
        let limitText = ByteCountFormatter.string(fromByteCount: Int64(limitBytes), countStyle: .file)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(ByteCountFormatter.string(fromByteCount: Int64(usage.bytes), countStyle: .file))
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(Color.nmText)
                Text("of \(limitText) limit").font(.footnote).foregroundStyle(Color.nmMuted)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 5).fill(Color.nmRaised)
                    RoundedRectangle(cornerRadius: 5).fill(Color.accentColor)
                        .frame(width: geo.size.width * CGFloat(fraction))
                }
            }
            .frame(height: 10)
            HStack(spacing: 14) {
                legend(Color.accentColor, policy.includeAttachments ? "Mail and attachments" : "Mail")
                legend(Color.nmRaised, "Free")
            }
            Text(usage.count == 1 ? "1 conversation" : "\(usage.count) conversations").font(.footnote).foregroundStyle(Color.nmMuted)
        }
        .padding(.vertical, 4)
    }

    private func legend(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(label).font(.caption).foregroundStyle(Color.nmSecondary)
        }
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
        do { usage = try await ConversationCache.shared.usage(session: server.token) }
        catch { self.error = error.localizedDescription }
    }
}
