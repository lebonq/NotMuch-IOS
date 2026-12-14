import SwiftUI

/// Changes made offline: conflicts found when they were sent, changes the server did
/// not apply, and changes still waiting.
struct OfflineChangesView: View {
    let server: MailServer
    let tagColors: [String: String]

    @ObservedObject private var journal = OfflineJournal.shared
    @State private var error: String?

    /// What the user did, for the list ("Archive", "Labels"…).
    static func label(_ path: [String]) -> String {
        if path.first == "actions", path.count == 2, let action = MailAction(rawValue: path[1]) { return action.title }
        return "Labels"
    }

    var body: some View {
        List {
            if let problem = journal.storageProblem { Text(problem).foregroundStyle(Color.nmError).listRowBackground(Color.nmPanel) }
            if let error { Text(error).foregroundStyle(Color.nmError).listRowBackground(Color.nmPanel) }
            if let mismatch = journal.identityConflict {
                Section {
                    Text("These changes were made while this iPhone was paired as \(mismatch.recorded). It is now paired as \(mismatch.current), so nothing has been sent. Keep them to send them as \(mismatch.current), or discard them.")
                        .font(.footnote).foregroundStyle(Color.nmMuted)
                    ForEach(journal.entries) { entry in
                        Text(summaryText(entry)).font(.system(size: 14)).foregroundStyle(Color.nmText).lineLimit(2)
                    }
                    Button("Keep and send as \(mismatch.current)") {
                        journal.adoptForCurrentLogin()
                        Task { await journal.replay(server: server, force: true) }
                    }
                    Button("Discard all", role: .destructive) { journal.discardAll() }
                } header: { SectionHeader("Made as another login") }
                .listRowBackground(Color.nmPanel)
            } else if journal.conflicts.isEmpty && journal.entries.isEmpty {
                ContentUnavailableView(
                    "Everything is in sync", systemImage: "checkmark.circle",
                    description: Text("Label changes made offline are sent as soon as the server is reachable.")
                )
                .listRowBackground(Color.nmBackground)
            }
            if journal.identityConflict == nil, !journal.conflicts.isEmpty {
                Section {
                    Text("The server changed these labels while this iPhone was offline. The more recent change was kept; when the server can’t tell when it changed a label, yours is. Switch to the other version where you prefer it.")
                        .font(.footnote).foregroundStyle(Color.nmMuted)
                    ForEach(journal.conflicts) { conflict in conflictRow(conflict) }
                    Button("Dismiss all") { journal.dismissAllConflicts() }
                } header: { SectionHeader("Conflicts") }
                .listRowBackground(Color.nmPanel)
            }
            if journal.identityConflict == nil, !journal.needsAttention.isEmpty {
                Section {
                    ForEach(journal.needsAttention) { entry in attentionRow(entry) }
                } header: { SectionHeader("Not applied") }
                .listRowBackground(Color.nmPanel)
            }
            if journal.identityConflict == nil, !journal.waiting.isEmpty {
                Section {
                    ForEach(journal.waiting) { entry in waitingRow(entry) }
                    Button("Send now") { Task { await journal.replay(server: server, force: true) } }
                        .disabled(journal.replaying)
                } header: { SectionHeader("Waiting to send") }
                .listRowBackground(Color.nmPanel)
            }
        }
        .nmScreenBackground()
        .listSectionSpacing(.compact)
        .navigationTitle("Offline changes")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func subject(_ text: String) -> String { text.isEmpty ? "(No subject)" : text }

    private func conflictRow(_ conflict: JournalConflict) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.nmWarn).font(.system(size: 12))
                Text(subject(conflict.subject)).font(.system(size: 15, weight: .medium)).foregroundStyle(Color.nmText).lineLimit(1)
            }
            HStack(spacing: 6) {
                TagBadge(name: conflict.tag, override: tagColors[conflict.tag])
                Text(Self.conflictText(conflict))
                    .font(.system(size: 13)).foregroundStyle(Color.nmSecondary)
            }
            Text(Self.timesText(conflict))
                .font(.system(size: 12)).foregroundStyle(Color.nmMuted)
            HStack(spacing: 10) {
                Button { journal.dismiss(conflict) } label: { Text("OK").nmSecondaryButton() }
                    .buttonStyle(.borderless)
                Button {
                    do {
                        try journal.switchVersion(conflict)
                        Task { await journal.replay(server: server, force: true) }
                    } catch { self.error = error.localizedDescription }
                } label: {
                    Text(conflict.keptServer ? "Apply my change" : "Restore server version").nmSecondaryButton()
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 4)
    }

    static func conflictText(_ conflict: JournalConflict) -> String {
        switch (conflict.keptServer, conflict.iPhoneAdded) {
        case (false, true): return "Added on this iPhone; the server had removed it. Your change was kept."
        case (false, false): return "Removed on this iPhone; the server had added it. Your change was kept."
        case (true, true): return "Added on this iPhone, but the server removed it later. The server\u{2019}s change was kept."
        case (true, false): return "Removed on this iPhone, but the server added it later. The server\u{2019}s change was kept."
        }
    }

    static func timesText(_ conflict: JournalConflict) -> String {
        var text = "Your change: " + conflict.changedAt.formatted(date: .abbreviated, time: .shortened)
        if let server = conflict.serverChangedAt {
            text += " \u{00B7} Server: " + server.formatted(date: .abbreviated, time: .shortened)
        }
        return text
    }

    private func summaryText(_ entry: JournalEntry) -> String {
        var parts: [String] = []
        if !entry.isAction {
            if !entry.add.isEmpty { parts.append("+" + entry.add.joined(separator: ", +")) }
            if !entry.remove.isEmpty { parts.append("\u{2212}" + entry.remove.joined(separator: ", \u{2212}")) }
        }
        let first = entry.ids.first.flatMap { entry.subjects[$0] } ?? ""
        let what = entry.ids.count == 1 ? subject(first) : "\(entry.ids.count) messages"
        return ([entry.label, what] + parts).joined(separator: " \u{00B7} ")
    }

    private func waitingRow(_ entry: JournalEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(summaryText(entry)).font(.system(size: 14)).foregroundStyle(Color.nmText).lineLimit(2)
            Text(entry.createdAt.formatted(date: .abbreviated, time: .shortened))
                .font(.system(size: 12)).foregroundStyle(Color.nmMuted)
            if let error = entry.error, entry.attempts > 0 {
                Text("Last try: " + error).font(.system(size: 12)).foregroundStyle(Color.nmMuted).lineLimit(2)
            }
        }
        .swipeActions {
            // Only a change never sent can be dropped: one that was sent may have been applied.
            if entry.attempts == 0 {
                Button("Discard", role: .destructive) { journal.discard(entry) }
            }
        }
    }

    private func attentionRow(_ entry: JournalEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(summaryText(entry)).font(.system(size: 14)).foregroundStyle(Color.nmText).lineLimit(2)
            if let error = entry.error {
                Text(error).font(.system(size: 12)).foregroundStyle(Color.nmError)
            }
            HStack(spacing: 10) {
                Button {
                    journal.retry(entry)
                    Task { await journal.replay(server: server, force: true) }
                } label: { Text("Retry").nmSecondaryButton() }
                    .buttonStyle(.borderless)
                Button { journal.discard(entry) } label: { Text("Dismiss").nmSecondaryButton() }
                    .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 4)
    }
}
