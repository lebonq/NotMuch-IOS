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
                        .font(.system(size: 14, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .nmListField()
                }
                if !book.groups.isEmpty {
                    Section { groupChips(book).listRowInsets(EdgeInsets()).listRowBackground(Color.nmBackground) }
                }
                peopleSection(book)
                groupsSection(book)
                Section { transferRows.listRowBackground(Color.nmBackground) }
            } else if error == nil { ProgressView() }
        }
        .navigationTitle("Contacts")
        .navigationBarTitleDisplayMode(.inline)
        .listStyle(.plain)
        .listSectionSpacing(.compact)
        .nmScreenBackground()
        .toolbar {
            if canEdit && book != nil {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Add contact") { entryTarget = EntryTarget(index: nil, entry: .init(name: "", email: "")) }
                        Button("Add group") { groupTarget = GroupTarget(name: nil, members: []) }
                    } label: { Image(systemName: "plus") }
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
            GroupEditor(target: target, existing: Set(book?.groups.keys.map { $0 } ?? [])) { name, members in
                apply(group: name, members: members, replacing: target.name)
            }
            .nmSheetChrome()
        }
        .sheet(isPresented: $showImport) {
            ContactImportView(server: server, version: version, onSessionExpired: onSessionExpired) { await load() }
                .nmSheetChrome()
        }
    }

    @ViewBuilder private var transferRows: some View {
        HStack(spacing: 14) {
            if canEdit {
                Button {
                    if dirty { error = "Save or discard your changes before importing." }
                    else { showImport = true }
                } label: { Text("Import").nmSecondaryButton() }
                .buttonStyle(.borderless)
            }
            Button { Task { await export("vcard") } } label: { Text("Export vCard").nmSecondaryButton() }
                .buttonStyle(.borderless)
            Button { Task { await export("toml") } } label: { Text("Export TOML").nmSecondaryButton() }
                .buttonStyle(.borderless)
            Spacer(minLength: 0)
        }
        .font(.system(size: 13))
        if let exportURL { ShareLink(item: exportURL) { Label("Share \(exportURL.lastPathComponent)", systemImage: "square.and.arrow.up").font(.system(size: 13)) } }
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
                    contactRow(item, book: book).listRowBackground(Color.nmBackground)
                }
            } header: { SectionHeader(key) }
        }
    }

    private func contactRow(_ item: EntryRow, book: ContactBook) -> some View {
        let entry = item.entry
        let memberships = groupNames(of: entry, in: book)
        return Button {
            if canEdit { entryTarget = EntryTarget(index: item.id, entry: entry) }
        } label: {
            HStack(spacing: 10) {
                InitialsAvatar(name: entry.name.isEmpty ? entry.email : entry.name, size: 28)
                VStack(alignment: .leading, spacing: 0) {
                    Text(entry.name.isEmpty ? entry.email : entry.name)
                        .font(.system(size: 14))
                        .foregroundStyle(Color.nmText)
                        .lineLimit(1)
                    if !entry.name.isEmpty {
                        Text(entry.email)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Color.nmMuted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if let first = memberships.first {
                    Text(memberships.count > 1 ? "\(first) +\(memberships.count - 1)" : first)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.nmSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.nmRaised, in: Capsule())
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.nmFaint)
            }
            .frame(minHeight: 36)
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 2, leading: 14, bottom: 2, trailing: 14))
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
                .foregroundStyle(selected ? Color.white : Color.nmSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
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
                    VStack(alignment: .leading, spacing: 0) {
                        Text(name).font(.system(size: 14)).foregroundStyle(Color.nmText)
                        Text((book.groups[name] ?? []).joined(separator: ", "))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Color.nmMuted)
                            .lineLimit(2)
                    }
                    .frame(minHeight: 36, alignment: .leading)
                }
                .listRowInsets(EdgeInsets(top: 2, leading: 14, bottom: 2, trailing: 14))
                .listRowBackground(Color.nmBackground)
                .swipeActions {
                    if canEdit { Button("Delete", role: .destructive) { self.book?.groups[name] = nil } }
                }
            }
        } header: { SectionHeader("Groups (\(book.groups.count))") }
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

private struct EntryEditor: View {
    let target: EntryTarget
    let onSave: (ContactBook.Entry) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var email: String
    @State private var additional: String

    init(target: EntryTarget, onSave: @escaping (ContactBook.Entry) -> Void) {
        self.target = target
        self.onSave = onSave
        _name = State(initialValue: target.entry.name)
        _email = State(initialValue: target.entry.email)
        _additional = State(initialValue: (target.entry.additionalEmails ?? []).joined(separator: "\n"))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Contact") {
                    TextField("Name", text: $name).nmListField()
                    TextField("Email", text: $email)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        .autocorrectionDisabled()
                        .nmListField()
                }
                Section {
                    TextEditor(text: $additional)
                        .frame(minHeight: 80)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: { Text("Additional emails") } footer: { Text("One address per line.") }
            }
            .nmScreenBackground()
            .navigationTitle(target.index == nil ? "New contact" : "Edit contact")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        var entry = target.entry
                        entry.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        entry.email = email.trimmingCharacters(in: .whitespacesAndNewlines)
                        entry.additionalEmails = lines(additional)
                        onSave(entry)
                        dismiss()
                    }
                    .disabled(!email.contains("@"))
                }
            }
        }
    }
}

private struct GroupEditor: View {
    let target: GroupTarget
    let existing: Set<String>
    let onSave: (String, [String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var members: String

    init(target: GroupTarget, existing: Set<String>, onSave: @escaping (String, [String]) -> Void) {
        self.target = target
        self.existing = existing
        self.onSave = onSave
        _name = State(initialValue: target.name ?? "")
        _members = State(initialValue: target.members.joined(separator: "\n"))
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var duplicate: Bool { trimmed != target.name && existing.contains(trimmed) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Group name", text: $name).nmListField()
                    if duplicate { Text("A group with this name already exists.").foregroundStyle(.red) }
                }
                Section {
                    TextEditor(text: $members)
                        .frame(minHeight: 120)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: { Text("Member emails") } footer: { Text("One address per line.") }
            }
            .nmScreenBackground()
            .navigationTitle(target.name == nil ? "New group" : "Edit group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        onSave(trimmed, lines(members))
                        dismiss()
                    }
                    .disabled(trimmed.isEmpty || duplicate)
                }
            }
        }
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

    private var sourceSection: some View {
        Group {
            Section("Format") {
                Picker("Format", selection: $format) {
                    Text("vCard").tag("vcard")
                    Text("TOML").tag("toml")
                }
                .pickerStyle(.segmented)
            }
            Section {
                Button("Choose file") { choosing = true }
                TextEditor(text: $content)
                    .frame(minHeight: 160)
                    .font(.footnote.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: { Text("Content") } footer: { Text("UTF-8 text up to 1 MiB. Nothing changes until you review and confirm.") }
            Section {
                Button("Preview import") { Task { await runPreview() } }
                    .disabled(content.isEmpty || version == nil)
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
