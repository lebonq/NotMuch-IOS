import SwiftUI

struct ConversationReader: View {
    let server: MailServer
    let selected: MailSummary
    let tagColors: [String: String]
    let onSessionExpired: (MailError) -> Void
    let onCompose: ((String, String) -> Void)?

    var cached: MailConversation?
    var preferences = ReaderPreferences()
    var canWrite = false
    var durable = false
    var canMove = false
    var onPrevious: (() -> Void)?
    var onNext: (() -> Void)?

    @State private var conversation: MailConversation?
    @State private var cacheWarning: String?
    @State private var error: String?
    @State private var loading = false
    @State private var conversationIsOffline = false
    @State private var revision: String?
    @State private var mutationError: String?
    @State private var undoToken: String?
    @State private var mutating = false

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(subject).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    if let error {
                        Text(error).foregroundStyle(.red)
                        Button("Retry") { Task { await load() } }
                    }
                    if let mutationError { Text(mutationError).foregroundStyle(.red) }
                    if let undoToken {
                        Button("Undo last change") { Task { await undo(undoToken) } }
                            .disabled(mutating)
                    }
                    if let cacheWarning {
                        Text(cacheWarning).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let conversation {
                        if conversation.skipped > 0 {
                            Text("Unreadable messages: \(conversation.skipped)")
                                .foregroundStyle(.secondary)
                        }
                        if !conversation.messages.contains(where: { $0.id == selected.id }) {
                            Text("The selected message is no longer available.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(conversation.messages) { message in
                            ReaderCard(
                                    server: server, message: message, tagColors: tagColors,
                                    expanded: message.id == selected.id, onSessionExpired: onSessionExpired,
                                    onCompose: onCompose, offline: conversationIsOffline, preferences: preferences,
                                    onAction: canWrite ? { action in await mutate(["actions", action.rawValue], ids: [message.id]) } : nil,
                                    onAutomaticRead: canWrite ? { await markOpenedRead(message.id) } : nil,
                                    canMove: canWrite && canMove, onMoved: { await load() }
                                )
                                .id(message.id)
                        }
                    } else if error == nil {
                        ProgressView("Opening conversation")
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)
                .padding()
                .frame(maxWidth: .infinity)
            }
            .onChange(of: conversation != nil) { _, loaded in
                if loaded { scroll.scrollTo(selected.id, anchor: .top) }
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .toolbar {
            Button("Previous conversation", systemImage: "chevron.up") { onPrevious?() }
                .disabled(onPrevious == nil)
            Button("Next conversation", systemImage: "chevron.down") { onNext?() }
                .disabled(onNext == nil)
            if canWrite, !conversationIsOffline, let conversation {
                let muted = conversation.messages.contains { $0.summary.tags.contains("muted") }
                Button(muted ? "Unmute conversation" : "Mute conversation", systemImage: muted ? "bell" : "bell.slash") {
                    let ids = conversation.messages.map(\.id)
                    Task {
                        await mutate(["tags"], ids: ids, add: muted ? [] : ["muted"], remove: muted ? ["muted"] : [])
                    }
                }
                .disabled(mutating || conversation.skipped > 0)
            }
        }
        .refreshable { await load() }
        .navigationTitle("Conversation")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private var subject: String {
        let value = conversation?.subject ?? selected.subject
        return value.isEmpty ? "(No subject)" : value
    }

    @MainActor private func load() async {
        guard !loading else { return }
        if let cached {
            conversation = cached
            conversationIsOffline = true
            cacheWarning = "Saved for offline reading"
            return
        }
        loading = true
        error = nil
        defer { loading = false }
        do {
            let (opened, data, stamp) = try await server.conversation(id: selected.threadId)
            guard !Task.isCancelled else { return }
            conversation = opened
            revision = stamp
            conversationIsOffline = false
            cacheWarning = nil
            do { try await ConversationCache.shared.store(data, threadID: opened.id, session: server.token) }
            catch { cacheWarning = "This conversation couldn’t be saved for offline reading." }
        } catch {
            guard !Task.isCancelled else { return }
            if let failure = error as? MailError, failure.expired {
                onSessionExpired(failure)
                return
            }
            if error is URLError {
                do {
                    if let saved = try await ConversationCache.shared.read(threadID: selected.threadId, session: server.token) {
                        conversation = saved
                        conversationIsOffline = true
                        cacheWarning = "Offline copy. Pull down to retry the server."
                        return
                    }
                } catch {
                    cacheWarning = "The offline copy couldn’t be read."
                }
            }
            self.error = error.localizedDescription
        }
    }

    @MainActor private func mutate(_ path: [String], ids: [String], add: [String]? = nil, remove: [String]? = nil) async {
        guard !mutating, !conversationIsOffline, let revision, !ids.isEmpty else { return }
        mutating = true
        mutationError = nil
        defer { mutating = false }
        do {
            let input = MessageMutation(ids: ids, account: nil, q: "*", expectedRevision: revision, add: add, remove: remove)
            let result = try await server.mutate(path, body: MailServer.json(input), durable: durable)
            undoToken = result.undoToken
            mutationError = result.issue(expected: ids)
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure); return }
            mutationError = error.localizedDescription
        }
        await load()
    }

    /// Applies the reading preference to an opened unread message. A database change since
    /// the conversation was read (409 `mail_selection_changed`) reloads it and retries once.
    /// The automatic change offers no undo button: Mark unread restores it explicitly.
    @MainActor private func markOpenedRead(_ id: String) async {
        while mutating || loading {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        }
        guard !conversationIsOffline else { return }
        mutating = true
        defer { mutating = false }
        for attempt in 0..<2 {
            guard let revision else {
                mutationError = "This message could not be marked read: the server sent no database revision."
                return
            }
            do {
                let input = MessageMutation(ids: [id], account: nil, q: "*", expectedRevision: revision)
                let result = try await server.mutate(["actions", MailAction.markRead.rawValue], body: MailServer.json(input), durable: durable)
                mutationError = result.issue(expected: [id])
                break
            } catch let failure as MailError where failure.selectionChanged && attempt == 0 {
                await reload()
            } catch {
                if let failure = error as? MailError, failure.expired { onSessionExpired(failure); return }
                mutationError = "This message could not be marked read. \(error.localizedDescription)"
                break
            }
        }
        await reload()
    }

    /// Fetches the conversation again while a mutation holds `mutating`.
    @MainActor private func reload() async {
        guard cached == nil else { return }
        do {
            let (opened, data, stamp) = try await server.conversation(id: selected.threadId)
            conversation = opened
            revision = stamp
            conversationIsOffline = false
            try? await ConversationCache.shared.store(data, threadID: opened.id, session: server.token)
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
        }
    }

    @MainActor private func undo(_ token: String) async {
        guard !mutating else { return }
        mutating = true
        undoToken = nil
        defer { mutating = false }
        do {
            let result = try await server.mutate(["undo", token], durable: durable)
            mutationError = result.issue(expected: nil)
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure); return }
            mutationError = error.localizedDescription
        }
        await load()
    }

}

private struct ReaderCard: View {
    let server: MailServer
    let onSessionExpired: (MailError) -> Void
    let onCompose: ((String, String) -> Void)?
    let offline: Bool
    let preferences: ReaderPreferences
    let onAction: ((MailAction) async -> Void)?
    let onAutomaticRead: (() async -> Void)?
    let canMove: Bool
    let onMoved: () async -> Void
    let message: OpenedMail
    let tagColors: [String: String]
    @State private var expanded: Bool
    @State private var showFullBody: Bool
    @State private var preferText: Bool
    @State private var automaticReadAttempted = false
    @State private var formatted = false
    @State private var preview: DownloadedAttachment?
    @State private var downloadError: String?
    @State private var downloading = false
    @State private var showDetails = false
    @State private var moving = false

    init(
        server: MailServer, message: OpenedMail, tagColors: [String: String],
        expanded: Bool, onSessionExpired: @escaping (MailError) -> Void,
        onCompose: ((String, String) -> Void)?, offline: Bool, preferences: ReaderPreferences,
        onAction: ((MailAction) async -> Void)?, onAutomaticRead: (() async -> Void)?,
        canMove: Bool = false, onMoved: @escaping () async -> Void = {}
    ) {
        self.canMove = canMove
        self.onMoved = onMoved
        self.server = server
        self.onSessionExpired = onSessionExpired
        self.onCompose = onCompose
        self.offline = offline
        self.preferences = preferences
        self.onAction = onAction
        self.onAutomaticRead = onAutomaticRead
        _showFullBody = State(initialValue: !preferences.foldQuotes)
        _preferText = State(initialValue: preferences.preferText)
        self.message = message
        self.tagColors = tagColors
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 12) {
                recipients
                if !message.summary.tags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(message.summary.tags, id: \.self) { tag in
                                TagBadge(name: tag, override: tagColors[tag])
                            }
                        }
                    }
                }
                ForEach(message.details.attachments) { attachment in
                    Button {
                        Task { await download(attachment) }
                    } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text(attachment.name.isEmpty ? "Attachment" : attachment.name)
                                Text("\(attachment.mimeType) · \(attachment.size.formatted(.byteCount(style: .file)))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "paperclip")
                        }
                    }
                    .disabled(downloading || offline)
                }
                if downloading { ProgressView("Opening attachment") }
                if let downloadError { Text(downloadError).foregroundStyle(.red) }
                Divider()
                if let onCompose, !offline {
                    Menu("Respond", systemImage: "arrowshape.turn.up.left") {
                        Button("Reply") { onCompose("reply", message.id) }
                        Button("Reply all") { onCompose("reply_all", message.id) }
                        Button("Forward") { onCompose("forward", message.id) }
                    }
                }
                if let onAction, !offline {
                    Menu("Message actions", systemImage: "ellipsis.circle") {
                        ForEach(MailAction.allCases, id: \.self) { action in
                            Button(action.title, systemImage: action.symbol) { Task { await onAction(action) } }
                        }
                        Divider()
                        Button("Message details…", systemImage: "info.circle") { showDetails = true }
                        if canMove {
                            Button("Move to folder…", systemImage: "folder") { moving = true }
                        }
                    }
                    Button("View message source", systemImage: "doc.text.magnifyingglass") {
                        Task { await download(path: ["messages", message.id, "source"], name: "Message.eml") }
                    }
                    .disabled(downloading)
                } else if !offline {
                    Button("Message details…", systemImage: "info.circle") { showDetails = true }
                }
                if message.hasHtml, !offline {
                    Picker("Message format", selection: $preferText) {
                        Text("Text").tag(true)
                        Text("Formatted").tag(false)
                    }
                    .pickerStyle(.segmented)
                }
                if message.hasHtml, !offline, !preferText {
                    FormattedMessageView(server: server, id: message.id, onSessionExpired: onSessionExpired, embedded: true)
                        .frame(height: 340)
                    Button("Open formatted message full screen") { formatted = true }
                } else {
                    plainText
                }
            }
            .padding(.top, 12)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Text(String(sender.prefix(1)).uppercased())
                    .font(.subheadline.bold())
                    .frame(width: 34, height: 34)
                    .background(Color.accentColor.opacity(0.15), in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(sender).font(.headline)
                    if let date = message.summary.date {
                        Text(date).font(.caption).foregroundStyle(.secondary)
                    }
                    if !expanded && !message.foldedBody.isEmpty {
                        Text(message.foldedBody).font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .foregroundStyle(.primary)
        }
        .task(id: expanded && !offline) {
            guard expanded, !offline, let onAutomaticRead,
                  ReaderPreferences.automaticReadPolicies.contains(preferences.markRead), !automaticReadAttempted,
                  message.summary.tags.contains("unread") else { return }
            if preferences.markRead == "after_delay" {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            automaticReadAttempted = true
            await onAutomaticRead()
        }
        .sheet(isPresented: $formatted) {
            FormattedMessageView(server: server, id: message.id, onSessionExpired: onSessionExpired)
        }
        .sheet(isPresented: $showDetails) {
            MessageDetailsView(
                server: server, messageID: message.id,
                hasUnsubscribe: message.details.hasUnsubscribe == true, onSessionExpired: onSessionExpired
            )
        }
        .sheet(isPresented: $moving) {
            MoveMailView(
                server: server, messageID: message.id, subject: message.summary.subject,
                onSessionExpired: onSessionExpired, onFinished: { Task { await onMoved() } }
            )
        }
        .sheet(item: $preview) { file in
            AttachmentPreview(file: file)
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private var plainText: some View {
        if let failure = message.details.bodyError {
            Text(failure).foregroundStyle(.red)
        }
        let body = showFullBody ? message.body : message.foldedBody
        if !body.isEmpty {
            Text(body).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if message.details.bodyError == nil && message.hiddenLines == 0 {
            Text("No message text").foregroundStyle(.secondary)
        }
        if message.hiddenLines > 0 {
            Button(showFullBody ? "Hide quoted text" : "Show quoted text") {
                showFullBody.toggle()
            }
        }
    }

    @MainActor private func download(_ attachment: MailAttachment) async {
        await download(path: ["messages", message.id, "attachments", String(attachment.index)], name: attachment.name)
    }

    @MainActor private func download(path: [String], name: String) async {
        guard !downloading else { return }
        downloading = true
        downloadError = nil
        defer { downloading = false }
        do {
            let (data, _) = try await server.request(path)
            preview = try await Task.detached { try DownloadedAttachment(data: data, name: name) }.value
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
            else { downloadError = error.localizedDescription }
        }
    }

    private var sender: String {
        let summary = message.summary
        if !summary.senderName.isEmpty { return summary.senderName }
        return summary.sender.isEmpty ? "Unknown sender" : summary.sender
    }

    @ViewBuilder private var recipients: some View {
        if !message.details.to.isEmpty || !message.details.cc.isEmpty {
            DisclosureGroup {
                if !message.summary.sender.isEmpty { Text("From: \(message.summary.sender)") }
                if !message.details.to.isEmpty { Text("To: \(message.details.to.joined(separator: ", "))") }
                if !message.details.cc.isEmpty { Text("Cc: \(message.details.cc.joined(separator: ", "))") }
            } label: {
                Text(message.details.to.isEmpty ? "Recipients" : "To: \(message.details.to.joined(separator: ", "))")
                    .lineLimit(1)
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
    }
}
