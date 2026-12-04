import SwiftUI

struct ReaderPreferences: Codable, Equatable {
    var preferText = true
    var foldQuotes = false
    var markRead = "never"
    var remoteImages = "blocked"

    /// Server `mark_read` values that mark an opened message read: on display or after two seconds.
    static let automaticReadPolicies: Set<String> = ["opened", "after_delay"]
}

struct ComposeContent: Decodable {
    let signatures: [String: String]
    let templates: [String: String]
    let identityTemplates: [String: [String: String]]
}

struct MailPreferences: Decodable {
    let reader: ReaderPreferences
    let composition: ComposeContent?
}

private struct SyncStatus: Decodable {
    struct Outcome: Decodable {
        let account: String
        let error: String?
    }
    let enabled: Bool
    let running: Bool
    let error: String?
    let outcomes: [Outcome]
    let configurationVersion: String?
}

private struct SyncRequest: Encodable {
    let account: String?
    let expectedConfigVersion: String?
}

struct MailSettings: View {
    let server: MailServer
    let capabilities: MailCapabilities?
    let accounts: [AccountSummary]
    let onChange: () async -> Void
    let onSessionExpired: (MailError) -> Void

    @AppStorage("mail-appearance") private var theme = "system"
    @State private var reader: ReaderPreferences?
    @State private var savedReader: ReaderPreferences?
    @State private var version: String?
    @State private var sync: SyncStatus?
    @State private var syncAccount: String?
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        Form {
            if let error { Text(error).foregroundStyle(.red) }
            Section("Appearance") {
                Picker("Theme", selection: $theme) {
                    Text("System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
            }
            if let reader = Binding($reader) {
                Section("Reading defaults") {
                    Picker("Message format", selection: reader.preferText) {
                        Text("Plain text").tag(true)
                        Text("Formatted").tag(false)
                    }
                    Toggle("Fold quoted text", isOn: reader.foldQuotes)
                    Picker("Mark as read", selection: reader.markRead) {
                        Text("When opened").tag("opened")
                        Text("After a delay").tag("after_delay")
                        Text("Manually").tag("never")
                    }
                    Picker("Remote images", selection: reader.remoteImages) {
                        Text("Blocked").tag("blocked")
                        Text("Contacts").tag("contacts")
                        Text("Automatic").tag("automatic")
                    }
                    if isAdmin {
                        Button("Save reading defaults") { Task { await saveReader() } }
                            .disabled(self.reader == savedReader)
                    }
                }
                .disabled(!isAdmin)
            }
            if capabilities?.permissions.contains("sync") == true {
                Section("Sync") {
                    Picker("Account", selection: $syncAccount) {
                        Text("All accounts").tag(nil as String?)
                        ForEach(accounts) { account in
                            Text(account.name).tag(Optional(account.name))
                        }
                    }
                    if let sync {
                        if sync.running { ProgressView("Synchronizing") }
                        if let failure = sync.error { Text(failure).foregroundStyle(.red) }
                        ForEach(Array(sync.outcomes.enumerated()), id: \.offset) { _, outcome in
                            if let failure = outcome.error {
                                Text("\(outcome.account): \(failure)").foregroundStyle(.red)
                            }
                        }
                    }
                    Button("Sync now") { Task { await startSync() } }.disabled(sync?.running == true)
                }
            }
            if capabilities?.features.contains("contact_book") == true {
                NavigationLink("Contacts") { ContactsView(server: server, onSessionExpired: onSessionExpired) }
            }
        }
        .navigationTitle("Settings")
        .disabled(busy)
        .refreshable { await load() }
        .task { await load() }
        .task(id: sync?.running) {
            guard sync?.running == true else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(2))
                    sync = try await server.get(["sync", "status"])
                    if sync?.running != true { return }
                } catch {
                    if !Task.isCancelled { present(error) }
                    return
                }
            }
        }
    }

    private var isAdmin: Bool { capabilities?.permissions.contains("admin") == true }

    @MainActor private func load() async {
        await perform {
            try await loadReader()
            if capabilities?.permissions.contains("sync") == true {
                sync = try await server.get(["sync", "status"])
            }
        }
    }

    @MainActor private func loadReader() async throws {
        let (data, response) = try await server.request(["preferences"])
        let preferences = try MailServer.decode(MailPreferences.self, from: data)
        version = response.value(forHTTPHeaderField: "ETag")
        reader = preferences.reader
        savedReader = preferences.reader
    }

    @MainActor private func saveReader() async {
        await perform {
            guard let reader, let version else { throw MailError("Refresh reading defaults before editing.") }
            let (data, _) = try await server.request(
                ["preferences"], method: "PUT", body: MailServer.json(["reader": reader]),
                headers: ["If-Match": version, "Idempotency-Key": UUID().uuidString.lowercased()]
            )
            let result = try MailServer.decode(OperationStatus.self, from: data)
            guard result.state == "succeeded" else {
                throw MailError(result.error ?? "Reading defaults could not be saved.")
            }
            try await loadReader()
            await onChange()
        }
    }

    @MainActor private func startSync() async {
        await perform {
            let input = SyncRequest(account: syncAccount, expectedConfigVersion: sync?.configurationVersion)
            let (data, _) = try await server.request(
                ["sync"], method: "POST", body: MailServer.json(input),
                headers: ["Idempotency-Key": UUID().uuidString.lowercased()]
            )
            sync = try MailServer.decode(SyncStatus.self, from: data)
        }
    }

    @MainActor private func perform(_ action: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { try await action() } catch { present(error) }
    }

    @MainActor private func present(_ failure: Error) {
        if let failure = failure as? MailError, failure.expired { onSessionExpired(failure) }
        else { error = failure.localizedDescription }
    }
}

struct ContactBook: Decodable {
    struct Entry: Decodable, Hashable {
        let name: String
        let email: String
        let additionalEmails: [String]?
    }

    let entries: [Entry]
    let groups: [String: [String]]
}

private struct ContactsView: View {
    let server: MailServer
    let onSessionExpired: (MailError) -> Void
    @State private var book: ContactBook?
    @State private var error: String?
    @State private var filter = ""

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            if let book {
                Section("People") {
                    ForEach(book.entries.filter {
                        filter.isEmpty || ("\($0.name) \($0.email)").localizedCaseInsensitiveContains(filter)
                    }, id: \.self) { contact in
                        VStack(alignment: .leading) {
                            Text(contact.name.isEmpty ? contact.email : contact.name)
                            if !contact.name.isEmpty { Text(contact.email).foregroundStyle(.secondary) }
                            ForEach(contact.additionalEmails ?? [], id: \.self) {
                                Text($0).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("Groups") {
                    ForEach(book.groups.keys.sorted().filter {
                        filter.isEmpty || $0.localizedCaseInsensitiveContains(filter)
                    }, id: \.self) { name in
                        DisclosureGroup(name) {
                            ForEach(book.groups[name] ?? [], id: \.self) { Text($0) }
                        }
                    }
                }
            } else if error == nil { ProgressView() }
        }
        .navigationTitle("Contacts")
        .searchable(text: $filter)
        .refreshable { await load() }
        .task { await load() }
    }

    @MainActor private func load() async {
        error = nil
        do { book = try await server.get(["contacts", "book"]) }
        catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
            else { self.error = error.localizedDescription }
        }
    }
}
