import SwiftUI
import UniformTypeIdentifiers

struct ComposeView: View {
    private enum Recipient: String {
        case to = "To", cc = "Cc", bcc = "Bcc"

        var path: WritableKeyPath<DraftFields, String> {
            switch self {
            case .to: \.to
            case .cc: \.cc
            case .bcc: \.bcc
            }
        }
    }

    let server: MailServer
    let target: ComposeTarget
    let accounts: [AccountSummary]
    let onSessionExpired: (MailError) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var activeRecipient: Recipient?
    @State private var contacts: ContactBook?
    @State private var contactError: String?
    @State private var content: ComposeContent?
    @State private var draft: Draft?
    @State private var savedFields: DraftFields?
    @State private var error: String?
    @State private var notice: String?
    @State private var busy = false
    @State private var ready: Preflight?
    @State private var showReview = false
    @State private var importFile = false
    @State private var discard = false
    @State private var conflict: DraftConflict?

    var body: some View {
        NavigationStack {
            Form {
                if let error { Text(error).foregroundStyle(.red) }
                if let notice { Text(notice).foregroundStyle(.secondary) }
                if let conflict { conflictSection(conflict) }
                if let draft, draft.cancellable {
                    Section {
                        Button("Undo send", systemImage: "arrow.uturn.backward", role: .destructive) {
                            Task { await undoSend() }
                        }
                        .disabled(busy)
                    } footer: {
                        Text("The server waits briefly before sending. Undo returns the message to your drafts.")
                    }
                }
                if let draft {
                    editor(draft)
                } else if busy {
                    ProgressView("Opening draft")
                } else {
                    Button("Open draft") { Task { await prepare() } }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Compose")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { Task { await saveAndClose() } }.disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") { Task { await review() } }
                        .buttonStyle(.borderedProminent)
                        .accessibilityLabel("Review & Send")
                        .disabled(busy || conflict != nil || draft?.editable != true)
                }
            }
            .confirmationDialog("Send this message?", isPresented: $showReview, titleVisibility: .visible) {
                Button("Send") { Task { await send() } }
                Button("Cancel", role: .cancel) { ready = nil }
            } message: {
                if let ready {
                    Text(([ready.identity?.email, draft?.fields.to].compactMap { $0 }
                        + ready.questions.map(\.message)).joined(separator: "\n"))
                }
            }
            .confirmationDialog("Discard this draft?", isPresented: $discard, titleVisibility: .visible) {
                Button("Discard Draft", role: .destructive) {
                    Task {
                        await perform {
                            guard let draft else { return }
                            try await server.discardDraft(draft)
                            dismiss()
                        }
                    }
                }
            }
            .fileImporter(isPresented: $importFile, allowedContentTypes: [.data]) { result in
                Task {
                    await perform {
                        let url = try result.get()
                        guard let draft = try await save() else { return }
                        setDraft(try await server.attach(url, to: draft))
                    }
                }
            }
            .task { await prepare() }
            .task(id: activeRecipient != nil) {
                guard activeRecipient != nil, contacts == nil else { return }
                await loadContacts()
            }
            .task {
                do {
                    let preferences: MailPreferences = try await server.get(["preferences"])
                    content = preferences.composition
                } catch {
                    if !Task.isCancelled {
                        if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
                        else { contactError = error.localizedDescription }
                    }
                }
            }
        }
        .interactiveDismissDisabled(busy || draft?.fields != savedFields)
    }

    @ViewBuilder private func editor(_ draft: Draft) -> some View {
        Group {
            Group {
                Picker("From account", selection: field(\.account, fallback: nil)) {
                    Text("Choose an account").tag(nil as String?)
                    ForEach(accounts) { account in
                        Text(account.name).tag(Optional(account.name))
                    }
                }
                .pickerStyle(.menu)
                recipient(.to)
                recipient(.cc)
                recipient(.bcc)
                if let contactError {
                    Text(contactError).font(.footnote).foregroundStyle(.secondary)
                }
                TextField("Subject", text: field(\.subject, fallback: ""))
                    .font(.headline)
            }
            Section {
                Picker("Format", selection: field(\.bodyFormat, fallback: "plain")) {
                    Text("Plain text").tag("plain")
                    Text("Markdown").tag("markdown")
                }
                .pickerStyle(.menu)
                TextEditor(text: field(\.body, fallback: ""))
                    .accessibilityLabel("Message body")
                    .frame(minHeight: 280)
                if let content { insertMenu(content, account: draft.fields.account) }
            }
            Section("Attachments") {
                ForEach(draft.attachments) { item in
                    HStack {
                        Text(item.name)
                        Spacer()
                        Button("Remove", systemImage: "xmark.circle") {
                            Task {
                                await perform {
                                    guard let current = try await save() else { return }
                                    setDraft(try await server.removeAttachment(item.index, from: current))
                                }
                            }
                        }
                        .labelStyle(.iconOnly)
                    }
                }
                Button("Attach file", systemImage: "paperclip") { importFile = true }
            }
            Section {
                Button("Save draft") { Task { await perform { _ = try await save() } } }
                Button("Discard draft", role: .destructive) { discard = true }
            }
            if !draft.editable {
                Text("Delivery status: \(draft.status)")
            }
        }
        .disabled(busy || conflict != nil || !draft.editable)
        if !draft.editable {
            Button("Refresh delivery status") { Task { await refreshStatus() } }.disabled(busy)
        }
    }

    private func conflictSection(_ conflict: DraftConflict) -> some View {
        Section {
            let changed = conflict.changedFields
            Text(changed.isEmpty
                 ? "The server has a newer version of this draft with the same text."
                 : "Changed on the server: \(changed.joined(separator: ", ")).")
            Button("Use the server version") {
                setDraft(conflict.server)
                self.conflict = nil
                error = nil
                ready = nil
            }
            if conflict.server.editable {
                Button("Keep my edits and replace the server version", role: .destructive) {
                    Task { await keepLocalEdits(conflict) }
                }
            }
        } header: {
            Text("This draft changed elsewhere")
        } footer: {
            Text("Nothing is sent or overwritten until you choose.")
        }
        .disabled(busy)
    }

    @ViewBuilder private func recipient(_ recipient: Recipient) -> some View {
        let binding = field(recipient.path, fallback: "")
        HStack(spacing: 8) {
            Text(recipient.rawValue)
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .leading)
                .accessibilityHidden(true)
            TextField(recipient.rawValue, text: binding, prompt: Text(""))
                .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($activeRecipient, equals: recipient)
        }
        if activeRecipient == recipient, let contacts {
            let input = RecipientInput(binding.wrappedValue)
            ForEach(input.matches(contacts), id: \.address) { match in
                Button {
                    binding.wrappedValue = input.inserting(match.address)
                    activeRecipient = nil
                } label: {
                    VStack(alignment: .leading) {
                        Text(match.name)
                        if match.name != match.address { Text(match.address).font(.caption) }
                    }
                }
            }
        }
    }

    private func insertMenu(_ content: ComposeContent, account: String?) -> some View {
        let templates = content.templates.merging(account.flatMap { content.identityTemplates[$0] } ?? [:]) { _, account in account }
        return Menu("Insert", systemImage: "plus.circle") {
            if !content.signatures.isEmpty {
                Section("Signatures") {
                    ForEach(content.signatures.keys.sorted(), id: \.self) { key in
                        Button(key) { appendText(content.signatures[key] ?? "") }
                    }
                }
            }
            if !templates.isEmpty {
                Section("Templates") {
                    ForEach(templates.keys.sorted(), id: \.self) { key in
                        Button(key) { appendText(templates[key] ?? "") }
                    }
                }
            }
        }
        .disabled(content.signatures.isEmpty && templates.isEmpty)
    }

    private func appendText(_ text: String) {
        guard let draft else { return }
        self.draft?.fields.body += draft.fields.body.isEmpty ? text : "\n\n" + text
        ready = nil
    }

    @MainActor private func loadContacts() async {
        contactError = nil
        do {
            contacts = try await server.loadContactBook().book
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
            else if !Task.isCancelled { contactError = error.localizedDescription }
        }
    }

    private func field<Value>(_ path: WritableKeyPath<DraftFields, Value>, fallback: Value) -> Binding<Value> {
        Binding {
            draft?.fields[keyPath: path] ?? fallback
        } set: { value in
            draft?.fields[keyPath: path] = value
            ready = nil
        }
    }

    @MainActor private func prepare() async {
        guard draft == nil else { return }
        await perform {
            let prepared = try await server.prepare(target)
            setDraft(prepared.draft)
            notice = prepared.warning
        }
    }

    private func setDraft(_ draft: Draft) {
        self.draft = draft
        savedFields = draft.fields
        notice = draft.error
    }

    @MainActor private func save() async throws -> Draft? {
        guard let draft else { return nil }
        if draft.fields != savedFields {
            setDraft(try await server.saveDraft(draft))
            if notice == nil { notice = "Draft saved." }
        }
        return self.draft
    }

    @MainActor private func saveAndClose() async {
        await perform {
            _ = try await save()
            dismiss()
        }
    }

    @MainActor private func review() async {
        await perform {
            guard let draft = try await save() else { return }
            let checked = try await server.preflight(draft)
            let blocked = checked.questions.filter { $0.blocking ?? !$0.confirmation }
            guard blocked.isEmpty else { throw MailError(blocked.map(\.message).joined(separator: "\n")) }
            ready = checked
            showReview = true
        }
    }

    @MainActor private func send() async {
        await perform {
            guard let draft, let ready, draft.fields == savedFields, draft.fields.version == ready.version else {
                throw MailError("The draft changed. Review it again before sending.")
            }
            let submitted = try await server.sendDraft(draft, preflight: ready)
            setDraft(submitted)
            self.ready = nil
            notice = submitted.error ?? "Delivery status: \(submitted.status)."
        }
    }

    @MainActor private func keepLocalEdits(_ conflict: DraftConflict) async {
        var rebased = conflict.server
        rebased.fields = conflict.keepingLocal
        draft = rebased
        savedFields = conflict.server.fields
        self.conflict = nil
        ready = nil
        await perform { _ = try await save() }
    }

    @MainActor private func undoSend() async {
        await perform {
            guard let draft, draft.cancellable else { return }
            setDraft(try await server.cancelQueued(draft))
            notice = "Sending cancelled. The message is back in your drafts."
        }
    }

    @MainActor private func refreshStatus() async {
        await perform {
            guard let draft else { return }
            setDraft(try await server.get(["drafts", draft.id]))
        }
    }

    @MainActor private func perform(_ action: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { try await action() }
        catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure); return }
            self.error = error.localizedDescription
            guard let newer = Draft.conflict(error), let local = draft?.fields else { return }
            ready = nil
            let candidate = DraftConflict(server: newer, local: local)
            if newer.editable && draft?.editable == true && !candidate.changedFields.isEmpty {
                // Keep the local edits visible until the user chooses which version wins.
                conflict = candidate
            } else {
                // Same text or no longer editable: adopt the server state without losing edits.
                setDraft(newer)
                if newer.editable { self.error = "The draft was refreshed from the server. Try again." }
            }
        }
    }
}

struct OutboxView: View {
    let server: MailServer
    let onEdit: (ComposeTarget) -> Void
    let onSessionExpired: (MailError) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var items: [OutboxItem] = []
    @State private var drafts: [OutboxItem] = []
    @State private var error: String?
    @State private var busy = false
    @State private var receipt: DeliveryReceipt?
    @State private var receiptStatus: String?
    @State private var retryItem: OutboxItem?
    @State private var retryPreflight: Preflight?
    @State private var confirmRetry = false
    @State private var pendingCancellation: OutboxItem?
    @State private var confirmCancel = false
    /// Queued deliveries still inside the server's undo-send delay.
    @State private var cancellable: Set<String> = []

    var body: some View {
        NavigationStack {
            List {
                if let error { Text(error).foregroundStyle(.red) }
                if busy { ProgressView() }
                if let receipt {
                    Section("Delivery to review") {
                        Text(receiptStatus ?? receipt.operationID)
                        Button("Check server status") {
                            Task { await perform { receiptStatus = try await server.reconcile(receipt) } }
                        }
                        if receiptStatus != nil {
                            Button("Mark reviewed") {
                                Task {
                                    await perform {
                                        let review = try await server.deliveryReview()
                                        review.clear()
                                        try await load()
                                    }
                                }
                            }
                        }
                    }
                }
                let decisions = items.filter { $0.state == "uncertain" }
                let others = items.filter { $0.state != "uncertain" }
                if !decisions.isEmpty {
                    Section {
                        ForEach(decisions) { item in
                            decisionCard(item)
                        }
                    } header: {
                        Text("Needs your decision")
                    }
                }
                Section("Drafts") {
                    ForEach(drafts) { item in
                        Button {
                            dismiss()
                            onEdit(ComposeTarget(mode: "reopen", draftID: item.id))
                        } label: { title(item) }
                    }
                }
                Section("Deliveries") {
                    ForEach(others) { item in
                        VStack(alignment: .leading) {
                            title(item)
                            Text(item.state.capitalized).foregroundStyle(.secondary)
                            if let failure = item.error { Text(failure).foregroundStyle(.secondary) }
                            if item.state == "failed" {
                                Button("Review retry") { Task { await reviewRetry(item) } }
                                    .disabled(receipt != nil)
                            }
                            if item.state == "queued" {
                                if cancellable.contains(item.id) {
                                    Button("Undo send", role: .destructive) {
                                        pendingCancellation = item
                                        confirmCancel = true
                                    }
                                } else {
                                    Text("Waiting to send. It will leave when its account is online; it can no longer be cancelled here.")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .disabled(busy)
            .navigationTitle("Outbox")
            .refreshable { await perform { try await load() } }
            .task { await perform { try await load() } }
            .alert(retryTitle, isPresented: $confirmRetry, presenting: retryItem) { item in
                if item.state == "uncertain" {
                    Button("I checked Sent: send again", role: .destructive) { Task { await retry() } }
                } else {
                    Button("Retry delivery") { Task { await retry() } }
                }
                Button("Cancel", role: .cancel) { clearRetry() }
            } message: { item in
                Text(retryMessage(item))
            }
            .confirmationDialog("Undo this send?", isPresented: $confirmCancel, titleVisibility: .visible) {
                Button("Undo send", role: .destructive) { Task { await cancel() } }
            } message: {
                Text("If the server has not started sending, the message returns to your drafts.")
            }
        }
    }

    private func decisionCard(_ item: OutboxItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            title(item)
            Label("Uncertain", systemImage: "exclamationmark.triangle.fill")
                .font(.caption.bold())
                .foregroundStyle(.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.orange.opacity(0.15), in: Capsule())
            Text("The server could not confirm whether this message was delivered. Check your Sent folder before sending it again.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let failure = item.error { Text(failure).font(.footnote).foregroundStyle(.secondary) }
            Button("Review retry") { Task { await reviewRetry(item) } }
                .buttonStyle(.borderedProminent)
                .disabled(receipt != nil)
        }
        .padding(.vertical, 6)
        .listRowBackground(Color.orange.opacity(0.08))
    }

    private func title(_ item: OutboxItem) -> some View {
        VStack(alignment: .leading) {
            Text(item.subject.isEmpty ? "(No subject)" : item.subject)
            Text(item.to).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var retryTitle: String {
        retryItem?.state == "uncertain" ? "This message may already have been delivered" : "Retry this delivery?"
    }

    private func retryMessage(_ item: OutboxItem) -> String {
        var lines: [String] = []
        if item.state == "uncertain" {
            lines.append("The server could not confirm whether it was delivered. Check the Sent folder first: sending again can deliver a second copy.")
        }
        if let email = retryPreflight?.identity?.email { lines.append("From: \(email)") }
        lines.append("To: \(item.to)")
        lines += retryPreflight?.questions.map(\.message) ?? []
        return lines.joined(separator: "\n")
    }

    private func clearRetry() {
        retryItem = nil
        retryPreflight = nil
    }

    @MainActor private func load() async throws {
        let review = try await server.deliveryReview()
        receipt = try review.receipt()
        receiptStatus = nil
        async let outbox: [OutboxItem] = server.get(["outbox"])
        async let saved = server.savedDrafts()
        items = try await outbox
        drafts = try await saved
        let queued = items.filter { $0.state == "queued" }.map(\.id)
        let server = server
        cancellable = await withTaskGroup(of: String?.self) { group in
            for id in queued {
                group.addTask {
                    let draft: Draft? = try? await server.get(["drafts", id])
                    return draft?.cancellable == true ? id : nil
                }
            }
            var found: Set<String> = []
            for await id in group { if let id { found.insert(id) } }
            return found
        }
    }

    @MainActor private func reviewRetry(_ item: OutboxItem) async {
        await perform {
            let draft: Draft = try await server.get(["drafts", item.id])
            guard draft.status == item.state else { throw MailError("Delivery changed. Refresh Outbox.") }
            let checked = try await server.preflight(draft)
            let blocked = checked.questions.filter { $0.blocking == true }
            guard blocked.isEmpty else { throw MailError(blocked.map(\.message).joined(separator: "\n")) }
            retryItem = item
            retryPreflight = checked
            confirmRetry = true
        }
    }

    @MainActor private func retry() async {
        await perform {
            guard let item = retryItem, let checked = retryPreflight else { return }
            clearRetry()
            _ = try await server.retryDelivery(item, preflight: checked)
            try await load()
        }
    }

    @MainActor private func cancel() async {
        await perform {
            guard let item = pendingCancellation else { return }
            pendingCancellation = nil
            let draft: Draft = try await server.get(["drafts", item.id])
            guard draft.cancellable else {
                try await load()
                throw MailError("Sending has already started or this delivery waits for its account. It can no longer be cancelled.")
            }
            _ = try await server.cancelQueued(draft)
            try await load()
        }
    }

    @MainActor private func perform(_ action: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { try await action() }
        catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
            else {
                self.error = error.localizedDescription
                if let review = try? await server.deliveryReview() { receipt = try? review.receipt() }
            }
        }
    }
}
