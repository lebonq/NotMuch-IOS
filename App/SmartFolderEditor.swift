import SwiftUI

struct SmartFolderEntry: Codable, Equatable {
    var name: String
    var query: String
}

/// `GET /smart-folders` response, also the `current` document of a 409.
struct SmartFolderList: Decodable {
    let version: String
    let folders: [SmartFolderEntry]
}

/// Body of `PUT /smart-folders`.
struct SmartFolderWrite: Encodable {
    let version: String
    let folders: [SmartFolderEntry]
}

enum SmartFolderRules {
    static let maxFolders = 200

    /// First problem with the list, in the server's wording, or nil when it may be saved.
    static func problem(_ folders: [SmartFolderEntry]) -> String? {
        if folders.count > maxFolders { return "At most \(maxFolders) smart folders are allowed." }
        var seen = Set<String>()
        for folder in folders {
            let name = folder.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { return "Every smart folder needs a name." }
            if folder.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Smart folder \"\(name)\" needs a nonempty query."
            }
            if !seen.insert(folder.name).inserted {
                return "A smart folder named \"\(name)\" already exists. Choose another name."
            }
        }
        return nil
    }

    /// Reads the server list of a 409 conflict.
    static func conflictList(_ failure: MailError) -> SmartFolderList? {
        guard failure.isConflict, let data = failure.current else { return nil }
        return try? MailServer.decode(SmartFolderList.self, from: data)
    }

    /// Re-applies the user's edits (base -> mine) on top of the server list: removals,
    /// additions and changed queries by name; the server order is kept, new names are appended.
    static func rebase(base: [SmartFolderEntry], mine: [SmartFolderEntry], server: [SmartFolderEntry])
        -> [SmartFolderEntry] {
        let mineNames = Set(mine.map(\.name))
        var result = server.filter { entry in
            !(base.contains { $0.name == entry.name } && !mineNames.contains(entry.name))
        }
        for entry in mine where !base.contains(entry) {
            if let index = result.firstIndex(where: { $0.name == entry.name }) {
                result[index] = entry
            } else {
                result.append(entry)
            }
        }
        return result
    }
}

/// Search operators offered as chips under the query field.
enum SmartFolderOperators {
    static let all = ["from:", "to:", "tag:", "date:", "is:unread"]

    /// Appends `token` to `query`, separated by one space when the query does not already end in whitespace.
    static func insert(_ token: String, into query: String) -> String {
        if query.isEmpty { return token }
        if query.last?.isWhitespace == true { return query + token }
        return query + " " + token
    }
}

/// Live "N messages match" line of the folder editor.
enum SmartFolderPreview {
    static let debounce = Duration.milliseconds(600)

    /// Body of `POST /search/metadata` counting `query`.
    static func countBody(query: String) throws -> Data {
        let body: [String: Any] = [
            "account": NSNull(), "labels": [String](),
            "queries": [["name": "preview", "query": query]],
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    static func summary(count: Int) -> String {
        count == 1 ? "1 message matches" : "\(count) messages match"
    }
}

struct SmartFolderDraft: Identifiable, Equatable {
    let id = UUID()
    var name: String
    var query: String
    var entry: SmartFolderEntry { SmartFolderEntry(name: name, query: query) }
}

private struct SmartFolderConflict: Identifiable {
    let id = UUID()
    let message: String
    let current: SmartFolderList
}

struct SmartFolderEditorView: View {
    let server: MailServer
    let onChange: () async -> Void
    let onSessionExpired: (MailError) -> Void

    @State private var version: String?
    @State private var base: [SmartFolderEntry] = []
    @State private var folders: [SmartFolderDraft] = []
    @State private var editing: SmartFolderDraft?
    @State private var conflict: SmartFolderConflict?
    @State private var error: String?
    @State private var notice: String?
    @State private var busy = false

    private var entries: [SmartFolderEntry] { folders.map(\.entry) }
    private var dirty: Bool { version != nil && entries != base }

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            if let notice { Text(notice).foregroundStyle(.secondary) }
            if let problem = SmartFolderRules.problem(entries) {
                Text(problem).font(.footnote).foregroundStyle(.orange)
            }
            Section {
                ForEach(folders) { folder in
                    Button { editing = folder } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "bookmark")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 32, height: 32)
                                .background(Color.nmAccentSoft, in: RoundedRectangle(cornerRadius: 8))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(folder.name).font(.system(size: 16)).foregroundStyle(Color.nmText)
                                Text(folder.query)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(Color.nmMuted).lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Color.nmFaint)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .listRowBackground(Color.nmPanel)
                    .listRowSeparatorTint(Color.nmDivider)
                }
                .onDelete { folders.remove(atOffsets: $0) }
                .onMove { folders.move(fromOffsets: $0, toOffset: $1) }
                if version != nil && folders.isEmpty {
                    Text("No smart folders yet.").font(.system(size: 13)).foregroundStyle(Color.nmSecondary)
                }
            } header: {
                SectionHeader("Folders appear in this order").listRowInsets(EdgeInsets())
            } footer: {
                Text("Create one from any search with \u{201C}Save as folder\u{201D}.")
                    .font(.system(size: 12)).foregroundStyle(Color.nmMuted)
            }
        }
        .listSectionSpacing(.compact)
        .environment(\.defaultMinListHeaderHeight, 0)
        .nmScreenBackground()
        .navigationTitle("Smart folders")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(busy)
        .refreshable { await load() }
        .task { await load() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { EditButton() }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add", systemImage: "plus") {
                    editing = SmartFolderDraft(name: "", query: "")
                }
                .disabled(version == nil || folders.count >= SmartFolderRules.maxFolders)
            }
            ToolbarItem(placement: .bottomBar) {
                Button("Save changes") { Task { await save() } }
                    .disabled(!dirty || SmartFolderRules.problem(entries) != nil || busy)
            }
        }
        .sheet(item: $editing) { draft in
            SmartFolderForm(
                server: server,
                draft: draft,
                otherNames: folders.filter { $0.id != draft.id }.map(\.name)
            ) { saved in
                if let index = folders.firstIndex(where: { $0.id == saved.id }) {
                    folders[index] = saved
                } else {
                    folders.append(saved)
                }
            }
            .nmSheetChrome()
        }
        .sheet(item: $conflict) { conflict in
            SmartFolderConflictView(
                message: conflict.message, server: conflict.current.folders, mine: entries,
                onAdopt: { adopt(conflict.current, keepingEdits: false) },
                onReapply: { adopt(conflict.current, keepingEdits: true) }
            )
            .nmSheetChrome()
        }
    }

    private func adopt(_ current: SmartFolderList, keepingEdits: Bool) {
        let merged = keepingEdits
            ? SmartFolderRules.rebase(base: base, mine: entries, server: current.folders)
            : current.folders
        version = current.version
        base = current.folders
        folders = merged.map { SmartFolderDraft(name: $0.name, query: $0.query) }
        conflict = nil
        notice = keepingEdits
            ? "Your edits were applied on top of the server list. Review them, then save."
            : "Showing the server list."
    }

    @MainActor private func load() async {
        guard !busy else { return }
        if dirty { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            let list: SmartFolderList = try await server.get(["smart-folders"])
            version = list.version
            base = list.folders
            folders = list.folders.map { SmartFolderDraft(name: $0.name, query: $0.query) }
        } catch { present(error) }
    }

    @MainActor private func save() async {
        guard !busy, let version else { return }
        let trimmed = entries.map {
            SmartFolderEntry(
                name: $0.name.trimmingCharacters(in: .whitespacesAndNewlines),
                query: $0.query.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        if let problem = SmartFolderRules.problem(trimmed) {
            error = problem
            return
        }
        busy = true
        defer { busy = false }
        error = nil
        notice = nil
        do {
            let (data, _) = try await server.request(
                ["smart-folders"], method: "PUT",
                body: MailServer.json(SmartFolderWrite(version: version, folders: trimmed))
            )
            let saved = try MailServer.decode(SmartFolderList.self, from: data)
            self.version = saved.version
            base = saved.folders
            folders = saved.folders.map { SmartFolderDraft(name: $0.name, query: $0.query) }
            notice = "Smart folders saved."
            await onChange()
        } catch {
            if let failure = error as? MailError, let current = SmartFolderRules.conflictList(failure) {
                conflict = SmartFolderConflict(message: failure.message, current: current)
            } else {
                present(error)
            }
        }
    }

    @MainActor private func present(_ failure: Error) {
        if let failure = failure as? MailError, failure.expired { onSessionExpired(failure) }
        else { error = failure.localizedDescription }
    }
}

private struct SmartFolderForm: View {
    let server: MailServer
    let draft: SmartFolderDraft
    let otherNames: [String]
    let onSave: (SmartFolderDraft) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var query = ""
    @State private var matchText: String?
    @State private var matchFailed = false

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var problem: String? {
        if trimmedName.isEmpty { return "Enter a name." }
        if trimmedQuery.isEmpty { return "Enter a notmuch query." }
        if otherNames.contains(trimmedName) { return "A smart folder with this name already exists." }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Name", text: $name).nmListField()
                }
                Section("Notmuch query") {
                    TextField("tag:inbox and tag:unread", text: $query, axis: .vertical)
                        .font(.system(size: 15, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(2...6)
                        .nmListField()
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(SmartFolderOperators.all, id: \.self) { token in
                                Button { query = SmartFolderOperators.insert(token, into: query) } label: {
                                    Text(token)
                                        .font(.system(size: 13, design: .monospaced))
                                        .foregroundStyle(Color.nmText)
                                        .padding(.horizontal, 12)
                                        .frame(minHeight: 44)
                                        .background(Color.nmRaised, in: Capsule())
                                        .overlay(Capsule().stroke(Color.nmLine))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Insert \(token)")
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.nmBackground)
                    HStack {
                        Text(matchText ?? (trimmedQuery.isEmpty ? "Type a query to count matches" : "Counting…"))
                            .font(.system(size: 13))
                            .foregroundStyle(matchFailed ? Color.nmWarn : Color.nmMuted)
                        Spacer()
                        Button("Preview results") {
                            let text = trimmedQuery
                            dismiss()
                            SearchRouter.shared.open(text)
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .frame(minHeight: 44)
                        .buttonStyle(.borderless)
                        .disabled(trimmedQuery.isEmpty)
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14))
                    .listRowBackground(Color.nmBackground)
                }
                if let problem { Text(problem).foregroundStyle(.orange) }
            }
            .nmScreenBackground()
            .navigationTitle(draft.name.isEmpty ? "New smart folder" : "Edit smart folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        var saved = draft
                        saved.name = trimmedName
                        saved.query = trimmedQuery
                        onSave(saved)
                        dismiss()
                    }
                    .disabled(problem != nil)
                }
            }
        }
        .onAppear {
            name = draft.name
            query = draft.query
        }
        .task(id: query) { await countMatches() }
    }

    /// Counts the query through the existing metadata endpoint. A failure is shown, never hidden.
    @MainActor private func countMatches() async {
        let text = trimmedQuery
        matchFailed = false
        guard !text.isEmpty else { matchText = nil; return }
        matchText = nil
        try? await Task.sleep(for: SmartFolderPreview.debounce)
        if Task.isCancelled { return }
        do {
            let (data, _) = try await server.request(
                ["search", "metadata"], method: "POST", body: SmartFolderPreview.countBody(query: text))
            let metadata = try MailServer.decode(LabelContract.Metadata.self, from: data)
            if Task.isCancelled { return }
            if let total = metadata.queries.first?.total {
                matchText = SmartFolderPreview.summary(count: total)
            } else {
                matchFailed = true
                matchText = "This query could not be counted."
            }
        } catch {
            if Task.isCancelled { return }
            matchFailed = true
            matchText = "Match count unavailable: \(error.localizedDescription)"
        }
    }
}

private struct SmartFolderConflictView: View {
    let message: String
    let server: [SmartFolderEntry]
    let mine: [SmartFolderEntry]
    let onAdopt: () -> Void
    let onReapply: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Text(message).foregroundStyle(.orange)
                Section("Server list (\(server.count))") {
                    ForEach(Array(server.enumerated()), id: \.offset) { _, folder in
                        VStack(alignment: .leading) {
                            Text(folder.name)
                            Text(folder.query).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Your list (\(mine.count))") {
                    ForEach(Array(mine.enumerated()), id: \.offset) { _, folder in
                        VStack(alignment: .leading) {
                            Text(folder.name)
                            Text(folder.query).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    Button("Use the server list and drop my edits") { onAdopt() }
                    Button("Apply my edits on top of the server list") { onReapply() }
                    Button("Keep editing", role: .cancel) { dismiss() }
                }
            }
            .nmScreenBackground()
            .navigationTitle("Smart folders changed")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
