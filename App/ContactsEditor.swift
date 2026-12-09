import SwiftUI
import UniformTypeIdentifiers

// MARK: - Contract

/// Decoding/encoding uses plain coders on purpose: group names are dictionary keys and the
/// snake-case key strategies used elsewhere would rewrite names such as `team_a`.
private struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ value: String) { stringValue = value }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

extension ContactBook.Entry: Codable {
    enum CodingKeys: String, CodingKey {
        case name, email, phones, organization
        case additionalEmails = "additional_emails"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AnyKey.self)
        name = try container.decode(String.self, forKey: AnyKey("name"))
        email = try container.decode(String.self, forKey: AnyKey("email"))
        let extra = try container.decodeIfPresent([String].self, forKey: AnyKey("additional_emails"))
            ?? container.decodeIfPresent([String].self, forKey: AnyKey("additionalEmails"))
        additionalEmails = extra ?? []
        phones = try container.decodeIfPresent([String].self, forKey: AnyKey("phones")) ?? []
        organization = try container.decodeIfPresent([String].self, forKey: AnyKey("organization")) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(email, forKey: .email)
        try container.encode(additionalEmails ?? [], forKey: .additionalEmails)
        try container.encode(phones, forKey: .phones)
        try container.encode(organization, forKey: .organization)
    }
}

extension ContactBook {
    static func decode(_ data: Data) throws -> ContactBook {
        do { return try JSONDecoder().decode(ContactBook.self, from: data) }
        catch { throw MailError("The server returned a contact book this app could not read. Check server compatibility.") }
    }

    /// The exact `PUT /contacts/book` body.
    func requestBody() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}

struct ContactImportReport: Decodable, Equatable {
    var added = 0
    var merged = 0
    var preservedNames = 0
    var preservedOrganizations = 0
    var mergedGroups = 0

    enum CodingKeys: String, CodingKey {
        case added, merged
        case preservedNames = "preserved_names"
        case preservedOrganizations = "preserved_organizations"
        case mergedGroups = "merged_groups"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        added = try container.decodeIfPresent(Int.self, forKey: .added) ?? 0
        merged = try container.decodeIfPresent(Int.self, forKey: .merged) ?? 0
        preservedNames = try container.decodeIfPresent(Int.self, forKey: .preservedNames) ?? 0
        preservedOrganizations = try container.decodeIfPresent(Int.self, forKey: .preservedOrganizations) ?? 0
        mergedGroups = try container.decodeIfPresent(Int.self, forKey: .mergedGroups) ?? 0
    }

    init() {}
}

struct ContactImportPreview: Decodable {
    let token: String
    let expiresInSeconds: Int
    let report: ContactImportReport
    let book: ContactBook

    enum CodingKeys: String, CodingKey {
        case token, report, book
        case expiresInSeconds = "expires_in_seconds"
    }

    static func decode(_ data: Data) throws -> ContactImportPreview {
        do { return try JSONDecoder().decode(ContactImportPreview.self, from: data) }
        catch { throw MailError("The server returned an import preview this app could not read.") }
    }
}

/// `POST /contacts/book/import` body. `merge` is required by the server's struct although unused for contacts.
struct ContactImportConfirmation: Encodable {
    let token: String
    let confirm: Bool
    let merge: Bool
}

private struct ContactImportRequest: Encodable {
    let format: String
    let content: String
}

extension MailServer {
    /// Returns the book and its opaque version (the ETag, sent back verbatim in `If-Match`).
    func loadContactBook() async throws -> (book: ContactBook, version: String) {
        let (data, response) = try await request(["contacts", "book"])
        guard let version = response.value(forHTTPHeaderField: "ETag") else {
            throw MailError("The server did not send a contacts version. Refresh and try again.")
        }
        return (try ContactBook.decode(data), version)
    }

    func saveContactBook(_ book: ContactBook, version: String) async throws {
        _ = try await request(
            ["contacts", "book"], method: "PUT", body: book.requestBody(),
            headers: ["If-Match": version, "Idempotency-Key": UUID().uuidString.lowercased()]
        )
    }

    func previewContactImport(format: String, content: String, version: String) async throws -> ContactImportPreview {
        let body = try JSONEncoder().encode(ContactImportRequest(format: format, content: content))
        let (data, _) = try await request(
            ["contacts", "book", "import", "preview"], method: "POST", body: body, headers: ["If-Match": version]
        )
        return try ContactImportPreview.decode(data)
    }

    func applyContactImport(token: String, version: String) async throws {
        let body = try JSONEncoder().encode(ContactImportConfirmation(token: token, confirm: true, merge: false))
        _ = try await request(
            ["contacts", "book", "import"], method: "POST", body: body,
            headers: ["If-Match": version, "Idempotency-Key": UUID().uuidString.lowercased()]
        )
    }

    func exportContactBook(format: String) async throws -> Data {
        let (data, _) = try await request(
            ["contacts", "book", "export"], query: [URLQueryItem(name: "format", value: format)]
        )
        return data
    }
}

// MARK: - Editing helpers

private func lines(_ text: String) -> [String] {
    text.components(separatedBy: CharacterSet(charactersIn: "\n,;"))
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
}

/// Pure editing rules shared by the contact and group editors (unit-tested).
enum ContactEditing {
    /// The additional-emails model stays one newline-joined string; these are its two directions.
    static func splitEmails(_ text: String) -> [String] { lines(text) }
    static func joinEmails(_ list: [String]) -> String { list.joined(separator: "\n") }

    static func isValidAddress(_ value: String) -> Bool { AccountDraft.looksLikeAddress(value) }

    struct Addition: Equatable {
        var members: [String]
        var invalid: [String]
        var duplicates: [String]
    }

    /// Adds every address found in `raw` (separated by newlines, commas or semicolons).
    /// Invalid and already-present (case-insensitive) entries are reported, never silently dropped.
    static func add(_ raw: String, to members: [String]) -> Addition {
        var result = Addition(members: members, invalid: [], duplicates: [])
        for candidate in lines(raw) {
            guard isValidAddress(candidate) else { result.invalid.append(candidate); continue }
            if result.members.contains(where: { $0.caseInsensitiveCompare(candidate) == .orderedSame }) {
                result.duplicates.append(candidate)
            } else {
                result.members.append(candidate)
            }
        }
        return result
    }

    static func message(for addition: Addition) -> String? {
        if let bad = addition.invalid.first {
            return addition.invalid.count > 1 ? "\(addition.invalid.count) entries are not valid email addresses." : "\u{201C}\(bad)\u{201D} is not a valid email address."
        }
        if let same = addition.duplicates.first { return "\(same) is already in the list." }
        return nil
    }

    static func addressCount(_ count: Int) -> String { count == 1 ? "1 address" : "\(count) addresses" }
}

private struct EntryTarget: Identifiable {
    let id = UUID()
    let index: Int?
    let entry: ContactBook.Entry
}

private struct EntryRow: Identifiable {
    let id: Int
    let entry: ContactBook.Entry
}

private struct GroupTarget: Identifiable {
    let id = UUID()
    let name: String?
    let members: [String]
}

// MARK: - Screen

struct ContactsEditor: View {
    let server: MailServer
    let canEdit: Bool
    let onSessionExpired: (MailError) -> Void

    @State private var book: ContactBook?
    @State private var savedBook: ContactBook?
    @State private var version: String?
    @State private var serverBook: ContactBook?
    @State private var serverVersion: String?
    @State private var filter = ""
    @State private var groupFilter: String?
    @State private var error: String?
    @State private var notice: String?
    @State private var busy = false
    @State private var entryTarget: EntryTarget?
    @State private var groupTarget: GroupTarget?
    @State private var showImport = false
    @State private var exportURL: URL?

    private var dirty: Bool { book != nil && book != savedBook }
    private var conflicted: Bool { serverBook != nil }

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            if let notice { Text(notice).foregroundStyle(.secondary) }
            if !canEdit {
                Text("Only an administrator can change contacts. The book is read-only here.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let serverBook { conflictSection(serverBook) }
            if let book {
                if dirty && !conflicted {
                    Section {
                        Button("Save contacts") { Task { await save() } }.disabled(busy)
                        Button("Discard changes", role: .destructive) {
                            self.book = savedBook
                            error = nil
                        }
                    } footer: { Text("Changes are saved together as one complete book.") }
                }
                Section {
                    TextField("Search contacts", text: $filter)
                        .font(.system(size: 16))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .nmListField()
                }
                if !book.groups.isEmpty {
                    Section { groupChips(book).listRowInsets(EdgeInsets()).listRowBackground(Color.nmBackground) }
                }
                peopleSection(book)
                groupsSection(book)
                manageSection
            } else if error == nil { ProgressView() }
        }
        .navigationTitle("Contacts")
        .navigationBarTitleDisplayMode(.inline)
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .nmScreenBackground()
        .toolbar {
            if canEdit && book != nil {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Add contact") { entryTarget = EntryTarget(index: nil, entry: .init(name: "", email: "")) }
                        Button("Add group") { groupTarget = GroupTarget(name: nil, members: []) }
                    } label: { Image(systemName: "plus").frame(minWidth: 44, minHeight: 44) }
                        .accessibilityLabel("Add")
                }
            }
        }
        .disabled(busy)
        .refreshable { if !dirty { await load() } }
        .task { await load() }
        .sheet(item: $entryTarget) { target in
            EntryEditor(target: target) { entry in apply(entry, at: target.index) }
                .nmSheetChrome()
        }
        .sheet(item: $groupTarget) { target in
            GroupEditor(target: target, existing: Set(book?.groups.keys.map { $0 } ?? []), contacts: book?.entries ?? []) { name, members in
                apply(group: name, members: members, replacing: target.name)
            }
            .nmSheetChrome()
        }
        .sheet(isPresented: $showImport) {
            ContactImportView(server: server, version: version, onSessionExpired: onSessionExpired) { await load() }
                .nmSheetChrome()
        }
    }

    private var manageSection: some View {
        Section {
            if canEdit {
                manageRow("Import", detail: "vCard or TOML file", icon: "square.and.arrow.down") {
                    if dirty { error = "Save or discard your changes before importing." }
                    else { showImport = true }
                }
            }
            manageRow("Export vCard", detail: ".vcf", icon: "square.and.arrow.up") { Task { await export("vcard") } }
            manageRow("Export TOML", detail: ".toml", icon: "square.and.arrow.up") { Task { await export("toml") } }
            if let exportURL {
                ShareLink(item: exportURL) {
                    Label("Share \(exportURL.lastPathComponent)", systemImage: "square.and.arrow.up")
                        .font(.system(size: 16)).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .listRowBackground(Color.nmPanel)
            }
        } header: {
            SectionHeader("Manage")
        }
    }

    private func manageRow(_ title: String, detail: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(Color.accentColor).frame(width: 24)
                Text(title).font(.system(size: 16)).foregroundStyle(Color.nmText)
                Spacer(minLength: 8)
                Text(detail).font(.system(size: 13)).foregroundStyle(Color.nmSecondary)
            }
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .listRowBackground(Color.nmPanel)
    }

    private func firstLetter(_ entry: ContactBook.Entry) -> String {
        let text = (entry.name.isEmpty ? entry.email : entry.name).trimmingCharacters(in: .whitespaces)
        guard let first = text.first else { return "#" }
        let upper = String(first).uppercased()
        return (upper.first?.isLetter == true) ? upper : "#"
    }

    private func peopleSection(_ book: ContactBook) -> some View {
        var visible: [EntryRow] = []
        for (position, entry) in book.entries.enumerated() {
            let text = ([entry.name, entry.email] + (entry.additionalEmails ?? [])).joined(separator: " ")
            let inGroup = groupFilter == nil || (book.groups[groupFilter ?? ""] ?? []).contains(entry.email)
            if inGroup && (filter.isEmpty || text.localizedCaseInsensitiveContains(filter)) {
                visible.append(EntryRow(id: position, entry: entry))
            }
        }
        visible.sort { left, right in
            let l = left.entry.name.isEmpty ? left.entry.email : left.entry.name
            let r = right.entry.name.isEmpty ? right.entry.email : right.entry.name
            return l.localizedCaseInsensitiveCompare(r) == .orderedAscending
        }
        var letters: [String] = []
        for item in visible {
            let key = firstLetter(item.entry)
            if !letters.contains(key) { letters.append(key) }
        }
        return ForEach(letters, id: \.self) { key in
            Section {
                ForEach(visible.filter { firstLetter($0.entry) == key }) { item in
                    contactRow(item, book: book).listRowBackground(Color.nmPanel)
                }
            } header: {
                Text(key).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.accentColor)
                    .textCase(nil)
            }
        }
    }

    private func contactRow(_ item: EntryRow, book: ContactBook) -> some View {
        let entry = item.entry
        let memberships = groupNames(of: entry, in: book)
        return Button {
            if canEdit { entryTarget = EntryTarget(index: item.id, entry: entry) }
        } label: {
            HStack(spacing: 12) {
                InitialsAvatar(name: entry.name.isEmpty ? entry.email : entry.name, size: 36)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.name.isEmpty ? entry.email : entry.name)
                        .font(.system(size: 16))
                        .foregroundStyle(Color.nmText)
                        .lineLimit(1)
                    if !entry.name.isEmpty {
                        Text(entry.email)
                            .font(.system(size: 13))
                            .foregroundStyle(Color.nmSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if let first = memberships.first {
                    Text(memberships.count > 1 ? "\(first) +\(memberships.count - 1)" : first)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.nmSecondary)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(Color.nmRaised, in: Capsule())
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.nmFaint)
            }
            .frame(height: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .swipeActions {
            if canEdit {
                Button("Delete", role: .destructive) { self.book?.entries.remove(at: item.id) }
            }
        }
    }

    private func groupNames(of entry: ContactBook.Entry, in book: ContactBook) -> [String] {
        book.groups.keys.sorted().filter { (book.groups[$0] ?? []).contains(entry.email) }
    }

    private func groupChips(_ book: ContactBook) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("All \u{00B7} \(book.entries.count)", selected: groupFilter == nil) { groupFilter = nil }
                ForEach(book.groups.keys.sorted(), id: \.self) { name in
                    chip("\(name) \u{00B7} \(book.groups[name]?.count ?? 0)", selected: groupFilter == name) {
                        groupFilter = name
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(selected ? Color.nmBackground : Color.nmSecondary)
                .padding(.horizontal, 12)
                .frame(minHeight: 32)
                .background(selected ? Color.accentColor : Color.nmRaised, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func groupsSection(_ book: ContactBook) -> some View {
        let names = book.groups.keys.sorted().filter {
            filter.isEmpty || $0.localizedCaseInsensitiveContains(filter)
        }
        return Section {
            ForEach(names, id: \.self) { name in
                Button {
                    if canEdit { groupTarget = GroupTarget(name: name, members: book.groups[name] ?? []) }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "person.2.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 36, height: 36)
                            .background(Color.nmAccentSoft, in: Circle())
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(name).font(.system(size: 16)).foregroundStyle(Color.nmText).lineLimit(1)
                            Text(ContactEditing.addressCount(book.groups[name]?.count ?? 0))
                                .font(.system(size: 13)).foregroundStyle(Color.nmSecondary)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.nmFaint)
                    }
                    .frame(height: 60)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                .listRowBackground(Color.nmPanel)
                .swipeActions {
                    if canEdit { Button("Delete", role: .destructive) { self.book?.groups[name] = nil } }
                }
            }
        } header: { SectionHeader("Groups \u{00B7} \(book.groups.count)") }
    }

    private func conflictSection(_ server: ContactBook) -> some View {
        Section {
            Text("The contact book changed on the server. Yours: \(book?.entries.count ?? 0) people, \(book?.groups.count ?? 0) groups. Server: \(server.entries.count) people, \(server.groups.count) groups.")
            Button("Use the server's book") {
                book = server
                savedBook = server
                version = serverVersion
                serverBook = nil
                serverVersion = nil
                error = nil
            }
            Button("Keep my edits and save over it") {
                version = serverVersion
                savedBook = server
                serverBook = nil
                serverVersion = nil
                Task { await save() }
            }
        } header: { Text("Conflict") }
    }

    // MARK: Actions

    private func apply(_ entry: ContactBook.Entry, at index: Int?) {
        if let index, book?.entries.indices.contains(index) == true { book?.entries[index] = entry }
        else { book?.entries.append(entry) }
    }

    private func apply(group name: String, members: [String], replacing old: String?) {
        if let old { book?.groups[old] = nil }
        book?.groups[name] = members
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

    @MainActor private func load() async {
        await perform {
            let result = try await server.loadContactBook()
            book = result.book
            savedBook = result.book
            version = result.version
            serverBook = nil
            serverVersion = nil
        }
    }

    @MainActor private func save() async {
        guard let book, let version else { return }
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await server.saveContactBook(book, version: version)
            let fresh = try await server.loadContactBook()
            self.book = fresh.book
            savedBook = fresh.book
            self.version = fresh.version
            notice = "Contacts saved."
        } catch let failure as MailError where failure.isConflict {
            // Keep local edits; show the server's current book so the user can choose.
            error = failure.localizedDescription
            do {
                let fresh = try await server.loadContactBook()
                serverBook = fresh.book
                serverVersion = fresh.version
            } catch { present(error) }
        } catch {
            // Local edits stay in place so nothing is lost.
            present(error)
        }
    }

    @MainActor private func export(_ format: String) async {
        await perform {
            let data = try await server.exportContactBook(format: format)
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(format == "vcard" ? "contacts.vcf" : "contacts.toml")
            try data.write(to: url, options: .atomic)
            exportURL = url
        }
    }
}

// MARK: - Entry and group editors

/// Done/Create-style toolbar text that stays readable while inert.
private struct ToolbarDone: View {
    let enabled: Bool
    let hint: String
    let action: () -> Void
    /// Called when tapped while inert, so the editor can say what is missing.
    var onBlocked: () -> Void = {}

    var body: some View {
        Button("Done") { if enabled { action() } else { onBlocked() } }
            .fontWeight(.semibold)
            .foregroundStyle(enabled ? Color.accentColor : Color.nmSecondary)
            .accessibilityHint(enabled ? "" : hint)
    }
}

/// Inline reason shown under an editor after Done was tapped while inert.
private struct BlockedMessage: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Color.nmError)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Color.nmBackground)
            .accessibilityIdentifier("editor-invalid-message")
    }
}

/// One address row with a 44pt remove button.
private struct AddressRow: View {
    let address: String
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(address).font(.system(size: 16)).foregroundStyle(Color.nmText).lineLimit(1)
            Spacer(minLength: 4)
            Button(action: onRemove) {
                Image(systemName: "minus.circle.fill").foregroundStyle(Color.nmSecondary)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(address)")
        }
        .frame(minHeight: 44)
        .listRowBackground(Color.nmPanel)
    }
}

/// Text field plus a 44pt add button; reports problems instead of dropping input.
private struct AddAddressRow: View {
    let title: String
    let prompt: String
    @Binding var text: String
    let message: String?
    let onAdd: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle.fill").foregroundStyle(Color.accentColor)
                TextField(title, text: $text, prompt: Text(prompt).foregroundStyle(Color.nmMuted))
                    .font(.system(size: 16))
                    .foregroundStyle(Color.nmText)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit(onAdd)
                    .accessibilityLabel(title)
                if !text.trimmingCharacters(in: .whitespaces).isEmpty {
                    Button("Add", action: onAdd).fontWeight(.semibold).frame(minWidth: 44, minHeight: 44)
                }
            }
            .frame(minHeight: 44)
            if let message {
                Text(message).font(.system(size: 13)).foregroundStyle(Color.nmError)
            }
        }
        .listRowBackground(Color.nmPanel)
    }
}

private struct EntryEditor: View {
    let target: EntryTarget
    let onSave: (ContactBook.Entry) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var email: String
    @State private var additional: String
    @State private var newEmail = ""
    @State private var problem: String?
    @State private var triedInvalid = false

    init(target: EntryTarget, onSave: @escaping (ContactBook.Entry) -> Void) {
        self.target = target
        self.onSave = onSave
        _name = State(initialValue: target.entry.name)
        _email = State(initialValue: target.entry.email)
        _additional = State(initialValue: ContactEditing.joinEmails(target.entry.additionalEmails ?? []))
    }

    private var extras: [String] { ContactEditing.splitEmails(additional) }
    private var isValid: Bool { ContactEditing.isValidAddress(email) }

    private func addExtra() {
        let result = ContactEditing.add(newEmail, to: extras)
        problem = ContactEditing.message(for: result)
        additional = ContactEditing.joinEmails(result.members)
        if problem == nil { newEmail = "" }
    }

    private func finish() {
        // A typed but not yet added address is kept, not lost.
        if !newEmail.trimmingCharacters(in: .whitespaces).isEmpty {
            addExtra()
            if problem != nil { return }
        }
        var entry = target.entry
        entry.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.additionalEmails = extras
        onSave(entry)
        dismiss()
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 6) {
                        InitialsAvatar(name: name.isEmpty ? email : name, size: 72)
                        Text(name.isEmpty ? (email.isEmpty ? "New contact" : email) : name)
                            .font(.system(size: 17, weight: .semibold)).foregroundStyle(Color.nmText)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
                Section("Contact") {
                    NMFormFieldRow(title: "Name", prompt: "Optional", text: $name)
                    NMFormFieldRow(title: "Email", prompt: "Required", text: $email, keyboard: .emailAddress)
                }
                Section {
                    ForEach(extras, id: \.self) { address in
                        AddressRow(address: address) {
                            additional = ContactEditing.joinEmails(extras.filter { $0 != address })
                        }
                    }
                    AddAddressRow(
                        title: "Add email address", prompt: "Add email address", text: $newEmail,
                        message: problem, onAdd: addExtra)
                } header: { Text("Additional emails") }
            }
            .nmScreenBackground()
            .safeAreaInset(edge: .bottom) {
                if triedInvalid && !isValid { BlockedMessage(text: "Enter a valid email address") }
            }
            .navigationTitle(target.index == nil ? "New contact" : "Edit contact")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    ToolbarDone(enabled: isValid, hint: "Enter a valid email address first", action: finish,
                                onBlocked: { triedInvalid = true })
                }
            }
        }
    }
}

/// Wrapping row layout for member chips.
private struct ChipFlow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? 320, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arranged = arrange(width: bounds.width, subviews: subviews)
        for (index, point) in arranged.points.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, points: [CGPoint]) {
        var points: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowHeight), points)
    }
}

private struct GroupEditor: View {
    let target: GroupTarget
    let existing: Set<String>
    let contacts: [ContactBook.Entry]
    let onSave: (String, [String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var members: [String]
    @State private var newMember = ""
    @State private var problem: String?
    @State private var triedInvalid = false

    init(target: GroupTarget, existing: Set<String>, contacts: [ContactBook.Entry], onSave: @escaping (String, [String]) -> Void) {
        self.target = target
        self.existing = existing
        self.contacts = contacts
        self.onSave = onSave
        _name = State(initialValue: target.name ?? "")
        _members = State(initialValue: target.members)
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var duplicate: Bool { trimmed != target.name && existing.contains(trimmed) }

    private func addMember() {
        let result = ContactEditing.add(newMember, to: members)
        problem = ContactEditing.message(for: result)
        members = result.members
        if problem == nil { newMember = "" }
    }

    private func finish() {
        if !newMember.trimmingCharacters(in: .whitespaces).isEmpty {
            addMember()
            if problem != nil { return }
        }
        onSave(trimmed, members)
        dismiss()
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NMFormFieldRow(title: "Group name", prompt: "Required", text: $name)
                    if duplicate {
                        Text("A group with this name already exists.").foregroundStyle(Color.nmError)
                            .listRowBackground(Color.nmPanel)
                    }
                }
                Section {
                    if !members.isEmpty {
                        ChipFlow {
                            ForEach(members, id: \.self) { address in
                                HStack(spacing: 4) {
                                    Text(address).font(.system(size: 13)).foregroundStyle(Color.nmText).lineLimit(1)
                                    Button { members.removeAll { $0 == address } } label: {
                                        Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(Color.nmSecondary)
                                            .frame(width: 28, height: 28).contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Remove \(address)")
                                }
                                .padding(.leading, 10)
                                .frame(minHeight: 32)
                                .background(Color.nmAccentSoft, in: Capsule())
                            }
                        }
                        .padding(.vertical, 6)
                        .listRowBackground(Color.nmPanel)
                    }
                    AddAddressRow(
                        title: "Add member", prompt: "Add member", text: $newMember,
                        message: problem, onAdd: addMember)
                    if !contacts.isEmpty {
                        NavigationLink {
                            ContactPickerView(contacts: contacts, members: $members)
                        } label: {
                            Label("Add people from contacts", systemImage: "person.crop.circle.badge.plus")
                                .font(.system(size: 16)).foregroundStyle(Color.accentColor)
                                .frame(minHeight: 44)
                        }
                        .listRowBackground(Color.nmPanel)
                    }
                } header: {
                    Text("Members \u{00B7} \(members.count)")
                } footer: {
                    Text("Add one address at a time, or paste several separated by commas.")
                }
            }
            .nmScreenBackground()
            .safeAreaInset(edge: .bottom) {
                if triedInvalid && (trimmed.isEmpty || duplicate) {
                    BlockedMessage(text: trimmed.isEmpty ? "Enter a group name" : "Another group already has this name")
                }
            }
            .navigationTitle(target.name == nil ? "New group" : "Edit group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    ToolbarDone(enabled: !trimmed.isEmpty && !duplicate, hint: "Enter a unique group name first", action: finish,
                                onBlocked: { triedInvalid = true })
                }
            }
        }
    }
}

/// Multi-select list of the address book's contacts; toggling edits the group's members live.
private struct ContactPickerView: View {
    let contacts: [ContactBook.Entry]
    @Binding var members: [String]
    @State private var filter = ""

    private var visible: [ContactBook.Entry] {
        let sorted = contacts.sorted {
            ($0.name.isEmpty ? $0.email : $0.name).localizedCaseInsensitiveCompare($1.name.isEmpty ? $1.email : $1.name) == .orderedAscending
        }
        guard !filter.isEmpty else { return sorted }
        return sorted.filter { ([$0.name, $0.email]).joined(separator: " ").localizedCaseInsensitiveContains(filter) }
    }

    private func isMember(_ entry: ContactBook.Entry) -> Bool {
        members.contains { $0.caseInsensitiveCompare(entry.email) == .orderedSame }
    }

    private func toggle(_ entry: ContactBook.Entry) {
        if isMember(entry) { members.removeAll { $0.caseInsensitiveCompare(entry.email) == .orderedSame } }
        else { members.append(entry.email) }
    }

    var body: some View {
        List {
            Section {
                TextField("Search contacts", text: $filter)
                    .font(.system(size: 16)).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .frame(minHeight: 44)
                    .listRowBackground(Color.nmPanel)
            }
            Section {
                ForEach(visible, id: \.email) { entry in
                    Button { toggle(entry) } label: {
                        HStack(spacing: 12) {
                            InitialsAvatar(name: entry.name.isEmpty ? entry.email : entry.name, size: 36)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.name.isEmpty ? entry.email : entry.name)
                                    .font(.system(size: 16)).foregroundStyle(Color.nmText).lineLimit(1)
                                if !entry.name.isEmpty {
                                    Text(entry.email).font(.system(size: 13)).foregroundStyle(Color.nmSecondary).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 4)
                            Image(systemName: isMember(entry) ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 22))
                                .foregroundStyle(isMember(entry) ? Color.accentColor : Color.nmSecondary)
                        }
                        .frame(minHeight: 60)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isMember(entry) ? .isSelected : [])
                    .listRowBackground(Color.nmPanel)
                }
            } header: { SectionHeader("\(members.count) selected") }
        }
        .listStyle(.insetGrouped)
        .nmScreenBackground()
        .navigationTitle("Add people")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Import

private struct ContactImportView: View {
    let server: MailServer
    let version: String?
    let onSessionExpired: (MailError) -> Void
    let onApplied: () async -> Void

    static let maxBytes = 1024 * 1024

    @Environment(\.dismiss) private var dismiss
    @State private var format = "vcard"
    @State private var content = ""
    @State private var choosing = false
    @State private var preview: ContactImportPreview?
    @State private var previewVersion: String?
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                if let error { Text(error).foregroundStyle(.red) }
                if let preview { reviewSection(preview) } else { sourceSection }
            }
            .nmScreenBackground()
            .navigationTitle("Import contacts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .disabled(busy)
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
                load(result)
            }
        }
    }

    private var hasContent: Bool { !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var sourceSection: some View {
        Group {
            Section {
                Button { choosing = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "doc.badge.plus").foregroundStyle(Color.accentColor).frame(width: 24)
                        Text("Choose file\u{2026}").font(.system(size: 16)).foregroundStyle(Color.accentColor)
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Choose file")
                .listRowBackground(Color.nmPanel)
            } footer: {
                Text(".vcf, .toml; UTF-8 text up to 1 MiB. Nothing changes until you review and confirm.")
            }
            Section("Format") {
                Picker("Format", selection: $format) {
                    Text("vCard").tag("vcard")
                    Text("TOML").tag("toml")
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.nmPanel)
            }
            Section {
                TextEditor(text: $content)
                    .frame(minHeight: 140)
                    .font(.footnote.monospaced())
                    .scrollContentBackground(.hidden)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .listRowBackground(Color.nmPanel)
            } header: { Text("Or paste the content") }
            Section {
                Button { Task { await runPreview() } } label: {
                    Text("Preview import").frame(maxWidth: .infinity)
                }
                .buttonStyle(ImportPreviewButtonStyle())
                .disabled(!hasContent || version == nil)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
        }
    }

    private func reviewSection(_ preview: ContactImportPreview) -> some View {
        Group {
            Section("Merge report") {
                row("Added", preview.report.added)
                row("Merged into existing", preview.report.merged)
                row("Existing names kept", preview.report.preservedNames)
                row("Existing organizations kept", preview.report.preservedOrganizations)
                row("Groups merged", preview.report.mergedGroups)
                row("Resulting people", preview.book.entries.count)
                row("Resulting groups", preview.book.groups.count)
            }
            Section {
                Button("Apply import") { Task { await apply(preview) } }
                Button("Back", role: .cancel) { self.preview = nil; previewVersion = nil }
            } footer: { Text("The preview expires after \(preview.expiresInSeconds / 60) minutes.") }
        }
    }

    private func row(_ title: String, _ value: Int) -> some View {
        HStack { Text(title); Spacer(); Text("\(value)").foregroundStyle(.secondary) }
    }

    private func load(_ result: Result<URL, Error>) {
        error = nil
        do {
            let url = try result.get()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > Self.maxBytes {
                error = "That file is larger than the 1 MiB import limit."
                return
            }
            let data = try Data(contentsOf: url)
            guard data.count <= Self.maxBytes else {
                error = "That file is larger than the 1 MiB import limit."
                return
            }
            guard let text = String(data: data, encoding: .utf8) else {
                error = "That file is not UTF-8 text."
                return
            }
            content = text
            let ext = url.pathExtension.lowercased()
            format = (ext == "vcf" || ext == "vcard") ? "vcard" : "toml"
        } catch {
            self.error = error.localizedDescription
        }
    }

    @MainActor private func runPreview() async {
        guard let version else { return }
        guard content.utf8.count <= Self.maxBytes else {
            error = "The content is larger than the 1 MiB import limit."
            return
        }
        await perform {
            preview = try await server.previewContactImport(format: format, content: content, version: version)
            previewVersion = version
        }
    }

    @MainActor private func apply(_ preview: ContactImportPreview) async {
        guard let previewVersion else { return }
        await perform {
            try await server.applyContactImport(token: preview.token, version: previewVersion)
            await onApplied()
            dismiss()
        }
    }

    @MainActor private func perform(_ action: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { try await action() }
        catch let failure as MailError where failure.expired { onSessionExpired(failure) }
        catch let failure as MailError where failure.isConflict {
            preview = nil
            previewVersion = nil
            error = "\(failure.localizedDescription) Close this screen, let the book reload, and preview again."
            await onApplied()
        }
        catch { self.error = error.localizedDescription }
    }
}

/// Full-width 52pt primary button whose disabled state stays legible on the navy background.
private struct ImportPreviewButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(isEnabled ? Color.nmBackground : Color.nmSecondary)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(isEnabled ? Color.accentColor : Color.nmRaised, in: RoundedRectangle(cornerRadius: 14))
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}
