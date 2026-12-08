import SwiftUI
import UniformTypeIdentifiers

struct ComposeView: View {
    private enum Tab: String, CaseIterable {
        case write = "Write", preview = "Preview"
    }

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
    @State private var showCcBcc = false
    @State private var showQuoted = false
    @State private var savedAt: Date?
    @State private var prefs = CompositionPreferences()
    @State private var check: SendCheck?
    @State private var pendingFix: PreflightFix?
    @FocusState private var subjectFocused: Bool
    @State private var tab: Tab = .write
    @State private var preview: DraftPreview?
    @State private var previewLoading = false
    @State private var previewError: String?
    /// End of the undo-send window after a send, from the server's `undo_send_seconds`.
    @State private var undoDeadline: Date?

    private var screenTitle: String {
        let mode = target.mode.lowercased()
        if mode.hasPrefix("reply") { return "Reply" }
        if mode.hasPrefix("forward") { return "Forward" }
        return "New message"
    }

    private var savedLabel: String? {
        guard let savedAt else { return nil }
        return "Saved " + savedAt.formatted(date: .omitted, time: .shortened)
    }

    private var sendReason: String? {
        guard let draft else { return nil }
        let fields = draft.fields
        return SendGate.reason(
            busy: busy, hasConflict: conflict != nil, editable: draft.editable, status: draft.status,
            recipients: [fields.to, fields.cc, fields.bcc].joined(separator: " ")
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let error {
                        Text(error).font(.system(size: 13)).foregroundStyle(Color.nmError)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                    }
                    if let notice {
                        Text(notice).font(.system(size: 13)).foregroundStyle(Color.nmMuted)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                    }
                    if let conflict { conflictSection(conflict) }
                    if let draft, draft.cancellable { undoBanner() }
                    if let draft {
                        editor(draft)
                    } else if busy {
                        ProgressView("Opening draft").padding(12)
                    } else {
                        Button("Open draft") { Task { await prepare() } }.padding(12)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color.nmBackground.ignoresSafeArea())
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let draft { bottomBar(draft) }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { Task { await saveAndClose() } } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                        .disabled(busy)
                }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text(screenTitle).font(.system(size: 16, weight: .semibold))
                        if let savedLabel {
                            Text(savedLabel).font(.system(size: 11)).foregroundStyle(Color.nmMuted)
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    HStack(spacing: 8) {
                        if let sendReason {
                            Text(sendReason)
                                .font(.system(size: 11)).foregroundStyle(Color.nmMuted)
                                .lineLimit(2).multilineTextAlignment(.trailing)
                                .frame(maxWidth: 110, alignment: .trailing)
                                .accessibilityIdentifier("compose-send-reason")
                        }
                        Button("Send") { Task { await review() } }
                            .buttonStyle(.borderedProminent)
                            .accessibilityLabel("Review & Send")
                            .disabled(busy || draft == nil || sendReason != nil)
                    }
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
            .sheet(item: $check, onDismiss: runPendingFix) { item in
                SendCheckSheet(
                    check: item,
                    onBack: { check = nil },
                    onFix: { fix in pendingFix = fix; check = nil },
                    onSend: {
                        ready = item.preflight
                        check = nil
                        Task { await send() }
                    }
                )
                .nmSheetChrome()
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
            .task(id: prefs.autosaveSeconds) {
                guard let interval = AutosavePolicy.interval(prefs.autosaveSeconds) else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    guard !Task.isCancelled else { return }
                    await autosave()
                }
            }
            .onChange(of: tab) { _, newValue in
                if newValue == .preview { Task { await loadPreview() } } else { preview = nil; previewError = nil }
            }
            .task {
                do {
                    let preferences: MailPreferences = try await server.get(["preferences"])
                    content = preferences.composition
                    prefs = CompositionPreferences(preferences.composition)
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

    private func headerRow<Content: View>(
        _ label: String, boxed: Bool = true, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text(label)
                    .font(.system(size: 14))
                    .foregroundStyle(Color.nmMuted)
                    .frame(width: 52, alignment: .leading)
                    .accessibilityHidden(true)
                if boxed {
                    HStack(spacing: 6) { content() }
                        .padding(.horizontal, 8)
                        .frame(minHeight: 34)
                        .background(Color.nmRaised, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.nmLine, lineWidth: 1))
                } else {
                    content()
                }
            }
            .frame(minHeight: 34)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Rectangle().fill(Color.nmDivider).frame(height: 1)
        }
    }

    @ViewBuilder private func editor(_ draft: Draft) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow("From", boxed: false) {
                if let name = draft.fields.account {
                    Circle().fill(MailStyle.accountColor(name)).frame(width: 9, height: 9)
                        .padding(.trailing, 6).accessibilityHidden(true)
                }
                Picker("From account", selection: field(\.account, fallback: nil)) {
                    Text("Choose an account").tag(nil as String?)
                    ForEach(accounts) { account in
                        Text(account.name).tag(Optional(account.name))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .accessibilityLabel("From account")
                .nmSecondaryButton()
                Spacer(minLength: 0)
            }
            recipient(.to, trailingButton: showCcBcc ? nil : "Cc/Bcc")
            if showCcBcc {
                recipient(.cc, trailingButton: nil)
                recipient(.bcc, trailingButton: nil)
            }
            if let contactError {
                Text(contactError).font(.footnote).foregroundStyle(Color.nmMuted)
                    .padding(.horizontal, 12).padding(.vertical, 4)
            }
            headerRow("Subject") {
                TextField("Subject", text: field(\.subject, fallback: ""))
                    .font(.system(size: 16, weight: .medium))
                    .focused($subjectFocused)
            }
            Picker("Editor", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12).padding(.top, 8)
            if tab == .preview { previewPane } else { bodyEditor(draft) }
            if !draft.attachments.isEmpty { attachmentChips(draft) }
            HStack {
                Button { Task { await perform { _ = try await save() } } } label: {
                    Text("Save draft").nmSecondaryButton()
                }
                Spacer()
                Button { discard = true } label: {
                    Text("Discard draft")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.nmError)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 32)
                        .background(Color.nmRaised, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.nmLine, lineWidth: 1))
                }
            }
            .font(.system(size: 14))
            .padding(.horizontal, 12).padding(.vertical, 10)
            if !draft.editable {
                Text("Delivery status: \(draft.status)")
                    .font(.system(size: 13)).foregroundStyle(Color.nmMuted)
                    .padding(.horizontal, 12)
            }
        }
        .disabled(busy || conflict != nil || !draft.editable)
        if !draft.editable {
            Button("Refresh delivery status") { Task { await refreshStatus() } }
                .disabled(busy)
                .padding(12)
        }
    }

    @ViewBuilder private func bodyEditor(_ draft: Draft) -> some View {
        let full = field(\.body, fallback: "")
        let parts = QuoteFold.split(draft.fields.body)
        let folded = !parts.quoted.isEmpty && !showQuoted
        VStack(alignment: .leading, spacing: 4) {
            if folded {
                TextEditor(text: Binding(
                    get: { QuoteFold.split(full.wrappedValue).main },
                    set: { newMain in
                        let quoted = QuoteFold.split(full.wrappedValue).quoted
                        full.wrappedValue = quoted.isEmpty ? newMain : newMain + "\n" + quoted
                    }))
                    .accessibilityLabel("Message body")
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 200)
                let count = parts.quoted.components(separatedBy: "\n").count
                Button {
                    showQuoted = true
                } label: {
                    Text("\u{203A} Show quoted text \u{00B7} \(count) lines")
                        .font(.system(size: 13))
                        .foregroundStyle(Color.nmMuted)
                }
            } else {
                TextEditor(text: full)
                    .accessibilityLabel("Message body")
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 280)
                if !parts.quoted.isEmpty {
                    Button {
                        showQuoted = false
                    } label: {
                        Text("\u{2039} Hide quoted text")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.nmMuted)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    @ViewBuilder private var previewPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            if previewLoading {
                ProgressView("Rendering preview").padding(.vertical, 12)
            } else if let previewError {
                Text(previewError).font(.system(size: 14)).foregroundStyle(Color.nmError)
                Button("Try again") { Task { await loadPreview() } }
            } else if let preview {
                Text(preview.text.isEmpty ? "Nothing to preview yet." : preview.text)
                    .font(.system(size: 15))
                    .foregroundStyle(preview.text.isEmpty ? Color.nmMuted : Color.nmText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: 200, alignment: .topLeading)
            }
        }
        .padding(.horizontal, 12).padding(.top, 8)
        .accessibilityIdentifier("compose-preview")
    }

    private func undoBanner() -> some View {
        VStack(alignment: .leading, spacing: 6) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let left = undoDeadline.map { UndoWindow.remaining(until: $0) }
                Button(left.map { "Undo send (\($0) s)" } ?? "Undo send",
                       systemImage: "arrow.uturn.backward", role: .destructive) {
                    Task { await undoSend() }
                }
                .disabled(busy)
            }
            Text("The server waits briefly before sending. Undo returns the message to your drafts.")
                .font(.system(size: 12)).foregroundStyle(Color.nmMuted)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .task(id: undoDeadline) {
            guard let deadline = undoDeadline else { return }
            try? await Task.sleep(for: .seconds(max(deadline.timeIntervalSinceNow, 0) + 0.5))
            guard !Task.isCancelled else { return }
            undoDeadline = nil
            await refreshStatus()
        }
    }

    private func attachmentChips(_ draft: Draft) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(draft.attachments) { item in
                    HStack(spacing: 4) {
                        Image(systemName: "paperclip").font(.system(size: 12))
                        Text(item.name).font(.system(size: 13)).lineLimit(1)
                        Button {
                            Task {
                                await perform {
                                    guard let current = try await save() else { return }
                                    setDraft(try await server.removeAttachment(item.index, from: current))
                                }
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 13))
                        }
                        .accessibilityLabel("Remove \(item.name)")
                    }
                    .foregroundStyle(Color.nmText)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Color.nmAccentSoft, in: Capsule())
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.top, 6)
        .disabled(busy || conflict != nil || !draft.editable)
    }

    private func bottomBar(_ draft: Draft) -> some View {
        HStack(spacing: 4) {
            Button { importFile = true } label: { GlassBarIcon("paperclip").frame(width: 44) }
                .accessibilityLabel("Attach file")
            Menu {
                Picker("Format", selection: field(\.bodyFormat, fallback: "plain")) {
                    Text("Plain text").tag("plain")
                    Text("Markdown").tag("markdown")
                }
            } label: {
                GlassBarIcon("textformat").frame(width: 44)
            }
            .accessibilityLabel("Format")
            if let content {
                insertMenu(content, account: draft.fields.account)
                    .labelStyle(.iconOnly)
                    .font(.system(size: 19))
                    .foregroundStyle(Color.nmText)
                    .frame(width: 44, height: 44)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 52)
        .glassSurface(in: Capsule())
        .glassGroup()
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
        .disabled(busy || conflict != nil || !draft.editable)
    }

    private func conflictSection(_ conflict: DraftConflict) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("This draft changed elsewhere")
            let changed = conflict.changedFields
            Text(changed.isEmpty
                 ? "The server has a newer version of this draft with the same text."
                 : "Changed on the server: \(changed.joined(separator: ", ")).")
                .font(.system(size: 14))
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
            Text("Nothing is sent or overwritten until you choose.")
                .font(.system(size: 12)).foregroundStyle(Color.nmMuted)
        }
        .padding(.horizontal, 12).padding(.bottom, 10)
        .background(Color.nmWarnSoft)
        .disabled(busy)
    }

    @ViewBuilder private func recipient(_ recipient: Recipient, trailingButton: String?) -> some View {
        let binding = field(recipient.path, fallback: "")
        let input = RecipientInput(binding.wrappedValue)
        let tokens = QuoteFold.recipientTokens(input.prefix)
        headerRow(recipient.rawValue) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(tokens.enumerated()), id: \.offset) { entry in
                        HStack(spacing: 4) {
                            Text(entry.element).font(.system(size: 14)).lineLimit(1)
                            Button {
                                var kept = tokens
                                kept.remove(at: entry.offset)
                                if !input.query.isEmpty { kept.append(input.query) }
                                binding.wrappedValue = kept.joined(separator: ", ")
                            } label: {
                                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                            }
                            .accessibilityLabel("Remove \(entry.element)")
                        }
                        .foregroundStyle(Color.nmText)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.nmAccentSoft, in: Capsule())
                    }
                    TextField(recipient.rawValue, text: Binding(
                        get: { input.query },
                        set: { newValue in
                            // Read the stored value now, not the render-time `input`, so a stale closure cannot re-add chips.
                            binding.wrappedValue = RecipientInput.applying(typed: newValue, to: binding.wrappedValue)
                        }), prompt: Text(""))
                        .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($activeRecipient, equals: recipient)
                        .accessibilityLabel(recipient.rawValue)
                        .accessibilityIdentifier("compose-recipient-\(recipient.rawValue)")
                        .frame(minWidth: 120)
                }
            }
            if let trailingButton {
                Button(trailingButton) { showCcBcc = true }
                    .font(.system(size: 13))
                    .foregroundStyle(Color.nmMuted)
            }
        }
        if activeRecipient == recipient, let contacts {
            ForEach(input.matches(contacts), id: \.address) { match in
                Button {
                    binding.wrappedValue = input.inserting(match)
                    activeRecipient = nil
                } label: {
                    VStack(alignment: .leading) {
                        Text(match.name)
                        if match.name != match.address { Text(match.address).font(.caption) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 6)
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
            if target.draftID == nil, ReplyBody.isReply(target.mode) {
                // Settings > Composing > Reply below: writing space after the quote.
                if let loaded: MailPreferences = try? await server.get(["preferences"]) {
                    content = loaded.composition
                    prefs = CompositionPreferences(loaded.composition)
                }
                let arranged = ReplyBody.arrange(prepared.draft.fields.body, below: prefs.replyBelow)
                if arranged.below {
                    self.draft?.fields.body = arranged.body
                    showQuoted = true
                }
            }
        }
    }

    @MainActor private func autosave() async {
        guard let draft, draft.editable, conflict == nil, !busy, check == nil, !showReview,
              draft.fields != savedFields else { return }
        await perform { _ = try await save() }
    }

    @MainActor private func loadPreview() async {
        previewLoading = true
        previewError = nil
        preview = nil
        defer { previewLoading = false }
        await perform {
            do {
                guard let draft = try await save() else { return }
                preview = try await server.preview(draft)
            } catch {
                previewError = error.localizedDescription
                throw error
            }
        }
    }

    private func runPendingFix() {
        guard let fix = pendingFix else { return }
        pendingFix = nil
        tab = .write
        switch fix {
        case .addSubject: subjectFocused = true
        case .addAttachment: importFile = true
        }
    }

    private func setDraft(_ draft: Draft) {
        self.draft = draft
        savedFields = draft.fields
        savedAt = Date()
        if !draft.fields.cc.isEmpty || !draft.fields.bcc.isEmpty { showCcBcc = true }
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
            let assessment = PreflightAssessment.assess(checked.questions)
            if case .clear = assessment {
                ready = checked
                showReview = true
            } else {
                check = SendCheck(assessment: assessment, preflight: checked)
            }
        }
    }

    @MainActor private func send() async {
        await perform {
            guard let draft, let ready, draft.fields == savedFields, draft.fields.version == ready.version else {
                throw MailError("The draft changed. Review it again before sending.")
            }
            let submitted = try await server.sendDraft(draft, preflight: ready)
            // The server holds the message for `undo_send_seconds`; the banner mirrors that window.
            let latest: MailPreferences? = try? await server.get(["preferences"])
            let seconds = latest.map { CompositionPreferences($0.composition).undoSendSeconds } ?? prefs.undoSendSeconds
            let window = UndoWindow.bannerSeconds(setting: seconds, cancellable: submitted.cancellable)
            undoDeadline = window > 0 ? Date().addingTimeInterval(Double(window)) : nil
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
            undoDeadline = nil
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

/// Pure helpers for the compose screen.
enum QuoteFold {
    /// Splits a body at its first quoted line (starting with ">"). The attribution line
    /// directly above it ("On ... wrote:") travels with the quote. `main + "\n" + quoted`
    /// restores the original body when `quoted` is not empty.
    static func split(_ body: String) -> (main: String, quoted: String) {
        let lines = body.components(separatedBy: "\n")
        guard var start = lines.firstIndex(where: { $0.hasPrefix(">") }) else { return (body, "") }
        if start > 0, lines[start - 1].trimmingCharacters(in: .whitespaces).hasSuffix(":") { start -= 1 }
        let main = lines[..<start].joined(separator: "\n")
        let quoted = lines[start...].joined(separator: "\n")
        return (main, quoted)
    }

    /// Splits a recipient list on commas outside double quotes.
    static func recipientTokens(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quoted = false
        for character in text {
            if character == "\"" { quoted.toggle() }
            if character == "," && !quoted {
                tokens.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        tokens.append(current)
        return tokens
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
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
        Group {
            List {
                if let error { Text(error).foregroundStyle(Color.nmError) }
                if busy { ProgressView() }
                if let receipt {
                    Section {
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
                    } header: {
                        SectionHeader("Delivery to review").listRowInsets(EdgeInsets())
                    }
                }
                let decisions = items.filter { $0.state == "uncertain" }
                let queued = items.filter { $0.state == "queued" }
                let others = items.filter { $0.state != "uncertain" && $0.state != "queued" }
                if !decisions.isEmpty {
                    Section {
                        ForEach(decisions) { item in
                            decisionCard(item)
                        }
                    } header: {
                        SectionHeader("Needs your decision").listRowInsets(EdgeInsets())
                    }
                }
                if !queued.isEmpty {
                    Section {
                        ForEach(queued) { item in
                            queuedRow(item).listRowBackground(Color.nmBackground)
                        }
                    } header: {
                        SectionHeader("Queued").listRowInsets(EdgeInsets())
                    }
                }
                if !others.isEmpty {
                    Section {
                        ForEach(others) { item in
                            VStack(alignment: .leading, spacing: 3) {
                                title(item)
                                Text(item.state.capitalized)
                                    .font(.system(size: 12)).foregroundStyle(Color.nmMuted)
                                if let failure = item.error {
                                    Text(failure).font(.system(size: 12)).foregroundStyle(Color.nmSecondary)
                                }
                                if item.state == "failed" {
                                    Button("Review retry") { Task { await reviewRetry(item) } }
                                        .disabled(receipt != nil)
                                }
                            }
                            .listRowBackground(Color.nmBackground)
                        }
                    } header: {
                        SectionHeader("Deliveries").listRowInsets(EdgeInsets())
                    }
                }
                Section {
                    ForEach(drafts) { item in
                        Button {
                            dismiss()
                            onEdit(ComposeTarget(mode: "reopen", draftID: item.id))
                        } label: { title(item) }
                        .listRowBackground(Color.nmBackground)
                    }
                } header: {
                    SectionHeader("Drafts").listRowInsets(EdgeInsets())
                }
            }
            .listStyle(.plain)
            .listSectionSpacing(.compact)
            .environment(\.defaultMinListHeaderHeight, 0)
            .disabled(busy)
            .nmScreenBackground()
            .navigationTitle("Drafts and outbox")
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

    private func queuedRow(_ item: OutboxItem) -> some View {
        HStack(alignment: .center, spacing: 8) {
            title(item)
            Spacer(minLength: 4)
            if cancellable.contains(item.id) {
                Button("Undo") {
                    pendingCancellation = item
                    confirmCancel = true
                }
                .font(.system(size: 14, weight: .semibold))
                .buttonStyle(.borderless)
            } else {
                Text("Waiting to send")
                    .font(.system(size: 12)).foregroundStyle(Color.nmMuted)
            }
        }
    }

    private func decisionCard(_ item: OutboxItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.subject.isEmpty ? "(No subject)" : item.subject)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.nmText)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("Uncertain")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.nmWarn)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .overlay(Capsule().stroke(Color.nmWarn, lineWidth: 1))
            }
            Text(item.to).font(.system(size: 13)).foregroundStyle(Color.nmSecondary).lineLimit(1)
            Text("The server could not confirm whether this message was delivered. Check your Sent folder before sending it again.")
                .font(.system(size: 13))
                .foregroundStyle(Color.nmText)
            if let failure = item.error {
                Text(failure).font(.system(size: 12)).foregroundStyle(Color.nmSecondary)
            }
            Button("Send again\u{2026}") { Task { await reviewRetry(item) } }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(Color.nmWarn)
                .disabled(receipt != nil)
        }
        .padding(12)
        .background(Color.nmWarnSoft, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.nmWarn.opacity(0.5), lineWidth: 1))
        .listRowBackground(Color.nmBackground)
        .listRowSeparator(.hidden)
    }

    private func title(_ item: OutboxItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.subject.isEmpty ? "(No subject)" : item.subject)
                .font(.system(size: 15))
                .foregroundStyle(Color.nmText)
                .lineLimit(1)
            Text(item.to)
                .font(.system(size: 13))
                .foregroundStyle(Color.nmMuted)
                .lineLimit(1)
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
