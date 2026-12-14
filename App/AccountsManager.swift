import SwiftUI

// Accounts are sending/sync identities plus explicit folder/query filters inside ONE central
// notmuch database. Nothing here infers a scope from a name, switches databases or creates tags.
// Removal is configuration-only; the server never deletes mail.

struct ManagedAccountDependencies: Decodable, Equatable {
    let rules: Int
    let signature: Bool
    let identityTemplates: [String]
    let muted: Bool

    var isEmpty: Bool { rules == 0 && !signature && identityTemplates.isEmpty && !muted }

    /// Human-readable lines for the removal confirmation, taken only from what the server reports.
    var summary: [String] {
        var lines: [String] = []
        if rules > 0 { lines.append(rules == 1 ? "1 tag rule" : "\(rules) tag rules") }
        if signature { lines.append("A signature") }
        if !identityTemplates.isEmpty {
            lines.append("Identity templates: " + identityTemplates.joined(separator: ", "))
        }
        if muted { lines.append("Muted notifications") }
        return lines
    }
}

struct ManagedAccount: Decodable, Identifiable, Equatable {
    let name: String
    let folder: String?
    let query: String?
    let email: String?
    let displayName: String?
    let sendingProfile: String?
    let syncProfile: String?
    let offline: Bool
    let sendingAvailable: Bool
    let syncAvailable: Bool
    let dependencies: ManagedAccountDependencies?
    var id: String { name }

    /// The explicit filter exactly as configured; empty when the account has no filter.
    var filterDescription: String {
        var parts: [String] = []
        if let folder, !folder.isEmpty { parts.append("folder: \(folder)") }
        if let query, !query.isEmpty { parts.append("query: \(query)") }
        return parts.joined(separator: " | ")
    }
}

struct ManagedServiceProfile: Decodable, Identifiable, Equatable {
    let id: String
    let label: String
    let kind: String
    let version: String
    let available: Bool
    let permittedAddresses: [String]
}

/// `GET /account-statistics`. Decoded WITHOUT snake-case conversion because the per-account
/// keys are account names, which the conversion strategy would otherwise rewrite.
struct AccountStatisticsReport: Decodable, Equatable {
    struct Counts: Decodable, Equatable {
        let total: Int
        let unread: Int
        let inbox: Int
        let sent: Int
        let received: [Int]
    }

    struct Entry: Decodable, Equatable {
        let counts: Counts?
        let error: String?
    }

    let shared: Int
    let accounts: [String: Entry]

    static func decode(_ data: Data) throws -> AccountStatisticsReport {
        try JSONDecoder().decode(AccountStatisticsReport.self, from: data)
    }
}

/// Request body shared by create (`POST /accounts`) and update (`PUT /accounts/{account}`).
/// Mirrors the server allowlist: profile IDs and safe fields only, never credentials or paths.
struct AccountWriteBody: Encodable, Equatable {
    let name: String
    let folder: String?
    let query: String?
    let sendingProfile: String?
    let syncProfile: String?
    let displayName: String?
    let offline: Bool
}

struct AccountRemovalBody: Encodable, Equatable {
    let confirmCleanup: Bool
}

struct AccountDraft: Equatable {
    var name = ""
    var folder = ""
    var query = ""
    var displayName = ""
    var sendingProfile = ""
    var syncProfile = ""
    var offline = false

    init() {}

    init(_ account: ManagedAccount) {
        name = account.name
        folder = account.folder ?? ""
        query = account.query ?? ""
        displayName = account.displayName ?? ""
        sendingProfile = account.sendingProfile ?? ""
        syncProfile = account.syncProfile ?? ""
        offline = account.offline
    }

    private static func optional(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Same plain-address check the contact editor uses: one `@`, text on both sides, no spaces.
    static func looksLikeAddress(_ value: String) -> Bool {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".")
            && !text.contains(" ") && !parts[1].hasPrefix(".") && !parts[1].hasSuffix(".")
    }

    var isNameValid: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.contains("/")
    }

    /// The address a sending profile gives the account. Valid when no profile is chosen or the
    /// profile lists none (nothing to check); otherwise every permitted address must be valid.
    static func isAddressValid(_ permitted: [String]) -> Bool {
        permitted.allSatisfy(looksLikeAddress)
    }

    /// Create stays disabled until the name and (when a sending profile supplies one) the address are valid.
    func canCreate(permittedAddresses: [String]) -> Bool {
        isNameValid && Self.isAddressValid(permittedAddresses)
    }

    func body() -> AccountWriteBody {
        AccountWriteBody(
            name: name.trimmingCharacters(in: .whitespaces),
            folder: Self.optional(folder), query: Self.optional(query),
            sendingProfile: Self.optional(sendingProfile), syncProfile: Self.optional(syncProfile),
            displayName: Self.optional(displayName), offline: offline
        )
    }
}

private struct ProfileCatalog {
    var profiles: [ManagedServiceProfile] = []
    var sending: [ManagedServiceProfile] { profiles.filter { $0.kind == "sending" } }
    var sync: [ManagedServiceProfile] { profiles.filter { $0.kind == "sync" } }
}

private func newOperationKey() -> String { UUID().uuidString.lowercased() }

struct AccountsManager: View {
    let server: MailServer
    let capabilities: MailCapabilities?
    let onChange: () async -> Void
    let onSessionExpired: (MailError) -> Void

    @State private var accounts: [ManagedAccount] = []
    @State private var listVersion: String?
    @State private var statistics: AccountStatisticsReport?
    @State private var catalog = ProfileCatalog()
    @State private var syncStatus: SyncStatus?
    @State private var error: String?
    @State private var loaded = false
    @State private var creating = false

    private var isAdmin: Bool { capabilities?.permissions.contains("admin") == true }

    var body: some View {
        List {
            Section {
                if let error { Text(error).foregroundStyle(Color.nmError) }
                if !isAdmin {
                    Text("Only server administrators can create, change or remove accounts. You can view them here.")
                        .font(.footnote).foregroundStyle(Color.nmMuted)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.nmBackground)
                }
                if loaded && accounts.isEmpty {
                    Text("No accounts configured.").foregroundStyle(Color.nmMuted)
                        .listRowBackground(Color.nmBackground)
                }
                ForEach(accounts) { account in
                    NavigationLink {
                        AccountDetailView(
                            server: server, name: account.name, isAdmin: isAdmin, catalog: catalog,
                            reload: { await reload() }, onChange: onChange, onSessionExpired: onSessionExpired
                        )
                    } label: {
                        AccountRow(
                            account: account, entry: statistics?.accounts[account.name],
                            lastSync: syncStatus?.outcome(for: account.name)?.lastSuccess)
                    }
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.nmBackground)
                    .listRowInsets(EdgeInsets(top: 5, leading: 14, bottom: 5, trailing: 14))
                }
            }
            Text("One shared mailbox database. Removing an account never deletes mail.")
                .font(.system(size: 13)).foregroundStyle(Color.nmMuted)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.nmBackground)
        }
        .listStyle(.plain)
        .nmScreenBackground()
        .listSectionSpacing(.compact)
        .environment(\.defaultMinListRowHeight, 36)
        .navigationTitle("Accounts")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isAdmin {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text("Accounts").font(.system(size: 17, weight: .semibold)).foregroundStyle(Color.nmText)
                        Text("Admin").font(.system(size: 12)).foregroundStyle(Color.accentColor)
                    }
                    .accessibilityElement(children: .combine)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { creating = true } label: { Image(systemName: "plus").frame(minWidth: 44, minHeight: 44) }
                        .accessibilityLabel("Add account")
                        .disabled(listVersion == nil)
                }
            }
        }
        .sheet(isPresented: $creating) {
            NavigationStack {
                AccountCreateView(
                    server: server, catalog: catalog, version: listVersion,
                    reload: { await reload() }, onChange: onChange, onSessionExpired: onSessionExpired
                )
            }
            .nmSheetChrome()
        }
        .task { await reload() }
        .refreshable { await reload() }
    }

    @MainActor private func reload() async {
        error = nil
        do {
            let (data, response) = try await server.request(["accounts"])
            accounts = try MailServer.decode([ManagedAccount].self, from: data)
            listVersion = response.value(forHTTPHeaderField: "ETag")
            loaded = true
        } catch {
            present(error)
            return
        }
        // Statistics and profiles are optional extras; failures never block the list.
        do {
            let (data, _) = try await server.request(["account-statistics"])
            statistics = try AccountStatisticsReport.decode(data)
        } catch {
            statistics = nil
        }
        // Last sync is read-only context from the status; permission or network failures just hide it.
        syncStatus = try? await server.get(["sync", "status"])
        if isAdmin {
            do {
                let (data, _) = try await server.request(["service-profiles"])
                catalog.profiles = try MailServer.decode([ManagedServiceProfile].self, from: data)
            } catch let failure as MailError where failure.status == 403 {
                catalog.profiles = []
            } catch {
                present(error)
            }
        }
    }

    @MainActor private func present(_ failure: Error) {
        if let failure = failure as? MailError, failure.expired { onSessionExpired(failure) }
        else { error = failure.localizedDescription }
    }
}

private struct AccountRow: View {
    let account: ManagedAccount
    let entry: AccountStatisticsReport.Entry?
    var lastSync: Date?

    private func badge(_ text: String, ok: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: ok ? "checkmark" : "exclamationmark.triangle.fill")
                .font(.system(size: 10, weight: .bold))
            Text(text).font(.system(size: 12)).lineLimit(1)
        }
        .foregroundStyle(ok ? Color.accentColor : Color.nmWarn)
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(ok ? Color.nmAccentSoft : Color.nmWarnSoft, in: Capsule())
        .fixedSize()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            InitialsAvatar(name: account.displayName ?? account.name, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(account.name).font(.system(size: 17, weight: .semibold)).foregroundStyle(Color.nmText)
                if let email = account.email, !email.isEmpty {
                    Text(email).font(.system(size: 14)).foregroundStyle(Color.nmSecondary)
                }
                filterLine
                if let counts = entry?.counts {
                    Text("\(counts.total) messages \u{00B7} \(counts.unread) unread")
                        .font(.system(size: 13)).foregroundStyle(Color.nmSecondary)
                } else if let failure = entry?.error {
                    Text(failure).font(.system(size: 13)).foregroundStyle(Color.nmWarn)
                }
                HStack(spacing: 6) {
                    if account.sendingProfile != nil {
                        badge(account.sendingAvailable ? "Sending OK" : "Sending unavailable", ok: account.sendingAvailable)
                    }
                    if account.syncProfile != nil {
                        badge(account.syncAvailable ? "Sync OK" : "Sync unavailable", ok: account.syncAvailable)
                    }
                    if account.offline { badge("Offline", ok: false) }
                }
                .padding(.top, 3)
                if let profile = account.syncProfile, !profile.isEmpty {
                    Text("Syncs with \(profile)" + (lastSync.map { " \u{00B7} " + SyncText.lastSynced($0).lowercased() } ?? ""))
                        .font(.system(size: 13)).foregroundStyle(Color.nmSecondary)
                }
                if let profile = account.sendingProfile, !profile.isEmpty {
                    Text("Sends as \(account.displayName ?? profile)")
                        .font(.system(size: 13)).foregroundStyle(Color.nmSecondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.nmPanel, in: RoundedRectangle(cornerRadius: 12))
    }

    /// Mono only for the notmuch query syntax; the "No filter" and folder text stay sans.
    @ViewBuilder private var filterLine: some View {
        if let query = account.query, !query.isEmpty {
            HStack(spacing: 0) {
                if let folder = account.folder, !folder.isEmpty {
                    Text("folder: \(folder) | query: ").font(.system(size: 13)).foregroundStyle(Color.nmSecondary)
                } else {
                    Text("query: ").font(.system(size: 13)).foregroundStyle(Color.nmSecondary)
                }
                Text(query).font(.system(size: 13, design: .monospaced)).foregroundStyle(Color.nmSecondary)
            }
        } else {
            Text(account.filterDescription.isEmpty ? "No filter" : account.filterDescription)
                .font(.system(size: 13)).foregroundStyle(Color.nmSecondary)
        }
    }
}

/// Shared look of the account forms: one panel row per field, label left, value right.
struct NMFormFieldRow: View {
    let title: String
    let prompt: String
    @Binding var text: String
    var mono = false
    var keyboard: UIKeyboardType = .default

    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(.system(size: 16)).foregroundStyle(Color.nmText)
            TextField(title, text: $text, prompt: Text(prompt).foregroundStyle(Color.nmMuted))
                .font(.system(size: 16, design: mono ? .monospaced : .default))
                .multilineTextAlignment(.trailing)
                .foregroundStyle(Color.nmSecondary)
                .keyboardType(keyboard)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel(title)
        }
        .frame(minHeight: 44)
        .listRowBackground(Color.nmPanel)
    }
}

private struct AccountFormSections: View {
    @Binding var draft: AccountDraft
    let catalog: ProfileCatalog
    let isNew: Bool
    let editable: Bool

    var body: some View {
        Section("Account") {
            if isNew {
                NMFormFieldRow(title: "Name", prompt: "Required", text: $draft.name)
            } else {
                LabeledContent("Name", value: draft.name).listRowBackground(Color.nmPanel)
            }
        }
        Section {
            NMFormFieldRow(title: "Folder", prompt: "Optional", text: $draft.folder)
            NMFormFieldRow(title: "Query", prompt: "Optional", text: $draft.query, mono: true)
        } header: {
            Text("Filter")
        } footer: {
            Text("An explicit folder and/or notmuch query that scopes this account. It is never guessed from the name.")
        }
        Section("Sending") {
            Picker("Sending profile", selection: $draft.sendingProfile) {
                Text("None").tag("")
                ForEach(catalog.sending) { profile in
                    Text(profile.available ? profile.label : profile.label + " (unavailable)").tag(profile.id)
                }
                if !draft.sendingProfile.isEmpty, !catalog.sending.contains(where: { $0.id == draft.sendingProfile }) {
                    Text(draft.sendingProfile).tag(draft.sendingProfile)
                }
            }
            .frame(minHeight: 44).listRowBackground(Color.nmPanel)
            if let profile = catalog.sending.first(where: { $0.id == draft.sendingProfile }),
               !profile.permittedAddresses.isEmpty {
                LabeledContent("Address", value: profile.permittedAddresses.joined(separator: ", "))
                    .frame(minHeight: 44).listRowBackground(Color.nmPanel)
            }
            NMFormFieldRow(title: "Display name", prompt: "Optional", text: $draft.displayName)
        }
        Section("Synchronization") {
            Picker("Sync profile", selection: $draft.syncProfile) {
                Text("None").tag("")
                ForEach(catalog.sync) { profile in
                    Text(profile.available ? profile.label : profile.label + " (unavailable)").tag(profile.id)
                }
                if !draft.syncProfile.isEmpty, !catalog.sync.contains(where: { $0.id == draft.syncProfile }) {
                    Text(draft.syncProfile).tag(draft.syncProfile)
                }
            }
            .frame(minHeight: 44).listRowBackground(Color.nmPanel)
            Toggle("Offline account", isOn: $draft.offline)
                .toggleStyle(SwitchToggleStyle(tint: Color.accentColor))
                .frame(minHeight: 44).listRowBackground(Color.nmPanel)
        }
    }
}

private struct AccountCreateView: View {
    let server: MailServer
    let catalog: ProfileCatalog
    let version: String?
    let reload: () async -> Void
    let onChange: () async -> Void
    let onSessionExpired: (MailError) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft = AccountDraft()
    @State private var error: String?
    @State private var busy = false
    @State private var triedInvalid = false

    /// Create stays inert (but readable) until the name and address are valid.
    private var canCreate: Bool {
        let permitted = catalog.sending.first(where: { $0.id == draft.sendingProfile })?.permittedAddresses ?? []
        return !busy && version != nil && draft.canCreate(permittedAddresses: permitted)
    }

    var body: some View {
        Form {
            if let error { Text(error).foregroundStyle(Color.nmError).listRowBackground(Color.nmPanel) }
            AccountFormSections(draft: $draft, catalog: catalog, isNew: true, editable: true)
        }
        .nmScreenBackground()
        .safeAreaInset(edge: .bottom) {
            if triedInvalid && !canCreate {
                Text("Enter a name and a valid address")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.nmError)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(Color.nmBackground)
                    .accessibilityIdentifier("account-invalid-message")
            }
        }
        .navigationTitle("New account")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create") {
                    if canCreate { Task { await create() } } else { triedInvalid = true }
                }
                    .fontWeight(.semibold)
                    .foregroundStyle(canCreate ? Color.accentColor : Color.nmSecondary)
                    .accessibilityHint(canCreate ? "" : "Enter a valid name and address first")
            }
        }
    }

    @MainActor private func create() async {
        guard let version, !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            _ = try await server.request(
                ["accounts"], method: "POST", body: MailServer.json(draft.body()),
                headers: ["If-Match": version, "Idempotency-Key": newOperationKey()]
            )
            await reload()
            await onChange()
            dismiss()
        } catch let failure as MailError {
            if failure.expired { onSessionExpired(failure); return }
            if failure.isStale { await reload() }
            error = failure.isStale
                ? failure.localizedDescription + " The account list was refreshed; review it and try again."
                : failure.localizedDescription
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct AccountDetailView: View {
    let server: MailServer
    let name: String
    let isAdmin: Bool
    let catalog: ProfileCatalog
    let reload: () async -> Void
    let onChange: () async -> Void
    let onSessionExpired: (MailError) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var account: ManagedAccount?
    @State private var version: String?
    @State private var draft = AccountDraft()
    @State private var conflict: ManagedAccount?
    @State private var error: String?
    @State private var confirmRemoval = false
    @State private var busy = false

    private var dirty: Bool {
        guard let account else { return false }
        return draft != AccountDraft(account)
    }

    var body: some View {
        Form {
            if let error { Text(error).foregroundStyle(.red) }
            if let conflict {
                Section("Changed on the server") {
                    Text("Another change landed first. The server now has:")
                    Text(summary(of: conflict)).font(.footnote)
                    Button("Use server values") {
                        account = conflict
                        draft = AccountDraft(conflict)
                        self.conflict = nil
                    }
                    Button("Keep my edits") { self.conflict = nil }
                }
            }
            if account != nil {
                if isAdmin {
                    AccountFormSections(draft: $draft, catalog: catalog, isNew: false, editable: true)
                } else {
                    readOnlySections
                }
                if let dependencies = account?.dependencies {
                    Section("Dependent settings") {
                        if dependencies.isEmpty { Text("None").foregroundStyle(.secondary) }
                        ForEach(dependencies.summary, id: \.self) { Text($0) }
                    }
                }
                if isAdmin {
                    Section {
                        Button("Save changes") { Task { await save() } }.disabled(!dirty || busy)
                        Button("Remove account", role: .destructive) { confirmRemoval = true }.disabled(busy)
                    }
                } else {
                    Section { Text("Read-only: administrator access is required to change accounts.").font(.footnote) }
                }
            }
        }
        .nmScreenBackground()
        .toolbar(.hidden, for: .tabBar)
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Remove \(name)?", isPresented: $confirmRemoval, titleVisibility: .visible) {
            Button("Remove configuration", role: .destructive) { Task { await remove() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(removalMessage)
        }
        .task { await load() }
    }

    @ViewBuilder private var readOnlySections: some View {
        if let account {
            Section("Account") {
                LabeledContent("Name", value: account.name)
                if let email = account.email, !email.isEmpty { LabeledContent("Address", value: email) }
                if let display = account.displayName, !display.isEmpty { LabeledContent("Display name", value: display) }
            }
            Section("Filter") {
                Text(account.filterDescription.isEmpty ? "No filter" : account.filterDescription)
            }
            Section("Profiles") {
                LabeledContent("Sending", value: account.sendingProfile ?? "None")
                LabeledContent("Sync", value: account.syncProfile ?? "None")
                LabeledContent("Offline", value: account.offline ? "Yes" : "No")
            }
        }
    }

    private var removalMessage: String {
        var text = "This removes only the account configuration. Mail is never deleted."
        if let lines = account?.dependencies?.summary, !lines.isEmpty {
            text += " These dependent settings are removed too: " + lines.joined(separator: "; ") + "."
        }
        return text
    }

    private func summary(of account: ManagedAccount) -> String {
        var lines = [account.filterDescription.isEmpty ? "No filter" : account.filterDescription]
        if let profile = account.sendingProfile { lines.append("Sending: \(profile)") }
        if let profile = account.syncProfile { lines.append("Sync: \(profile)") }
        lines.append(account.offline ? "Offline" : "Online")
        return lines.joined(separator: "\n")
    }

    private func path() -> [String] { ["accounts", name] }

    @MainActor private func fetch() async throws -> (ManagedAccount, String?) {
        let (data, response) = try await server.request(path())
        return (try MailServer.decode(ManagedAccount.self, from: data), response.value(forHTTPHeaderField: "ETag"))
    }

    @MainActor private func load() async {
        do {
            let (fresh, tag) = try await fetch()
            account = fresh
            version = tag
            draft = AccountDraft(fresh)
        } catch { present(error) }
    }

    @MainActor private func save() async {
        guard let version, !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        var body = draft
        body.name = name
        do {
            _ = try await server.request(
                path(), method: "PUT", body: MailServer.json(body.body()),
                headers: ["If-Match": version, "Idempotency-Key": newOperationKey()]
            )
        } catch {
            await handleWrite(error)
            return
        }
        // Saved. Reading it back may fail, but that never makes the save a failure.
        var readBack: MailError?
        do {
            let (fresh, tag) = try await fetch()
            account = fresh
            self.version = tag
            draft = AccountDraft(fresh)
            conflict = nil
        } catch {
            let failure = (error as? MailError) ?? MailError(error.localizedDescription)
            if failure.expired { onSessionExpired(failure); return }
            // The old version tag no longer matches the server: no more edits until reopened.
            self.version = nil
            readBack = failure
        }
        await reload()
        await onChange()
        if let readBack {
            error = "Changes saved, but the account could not be read back (\(readBack.message)). Reopen it before editing again."
        }
    }

    @MainActor private func remove() async {
        guard let version, !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            _ = try await server.request(
                path(), method: "DELETE", body: MailServer.json(AccountRemovalBody(confirmCleanup: true)),
                headers: ["If-Match": version, "Idempotency-Key": newOperationKey()]
            )
            await reload()
            await onChange()
            dismiss()
        } catch { await handleWrite(error) }
    }

    /// A 409 or 412 means the account changed elsewhere: fetch the authoritative state and let the
    /// user choose between it and their edits. Other failures (including 422) show the server text.
    @MainActor private func handleWrite(_ failure: Error) async {
        guard let failure = failure as? MailError else { error = failure.localizedDescription; return }
        if failure.expired { onSessionExpired(failure); return }
        error = failure.localizedDescription
        if failure.isStale {
            do {
                let (fresh, tag) = try await fetch()
                version = tag
                conflict = fresh
            } catch let lookup as MailError where lookup.status == 404 {
                error = "This account no longer exists on the server."
            } catch { }
        }
    }

    @MainActor private func present(_ failure: Error) {
        if let failure = failure as? MailError, failure.expired { onSessionExpired(failure) }
        else { error = failure.localizedDescription }
    }
}
