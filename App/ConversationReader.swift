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
    @State private var showDetails = false
    @State private var moving = false
    @State private var sourcePreview: DownloadedAttachment?
    @State private var sourceError: String?
    @State private var downloadingSource = false
    @State private var preferTextOverride: Bool?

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
                    if let sourceError { Text(sourceError).foregroundStyle(.red) }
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
                                    offline: conversationIsOffline, preferText: preferText,
                                    preferences: preferences,
                                    onAutomaticRead: canWrite ? { await markOpenedRead(message.id) } : nil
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
        .safeAreaInset(edge: .bottom) {
            if let target = targetMessage, !conversationIsOffline {
                actionBar(target)
            }
        }
        .sheet(isPresented: $showDetails) {
            if let target = targetMessage {
                MessageDetailsView(
                    server: server, messageID: target.id,
                    hasUnsubscribe: target.details.hasUnsubscribe == true, onSessionExpired: onSessionExpired
                )
            }
        }
        .sheet(isPresented: $moving) {
            if let target = targetMessage {
                MoveMailView(
                    server: server, messageID: target.id, subject: target.summary.subject,
                    onSessionExpired: onSessionExpired, onFinished: { Task { await load() } }
                )
            }
        }
        .sheet(item: $sourcePreview) { file in
            AttachmentPreview(file: file)
        }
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

    private var preferText: Bool { preferTextOverride ?? preferences.preferText }

    private var preferTextBinding: Binding<Bool> {
        Binding<Bool>(get: { preferText }, set: { preferTextOverride = $0 })
    }

    /// The message the bottom bar acts on: the opened one, else the newest.
    private var targetMessage: OpenedMail? {
        guard let conversation else { return nil }
        if let match = conversation.messages.first(where: { $0.id == selected.id }) { return match }
        return conversation.messages.last
    }

    private func barIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.title3)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
    }

    private func actionBar(_ message: OpenedMail) -> some View {
        let labelNames = Array(Set(tagColors.keys).union(MailStyle.userTags(message.summary.tags))).sorted()
        return HStack(spacing: 0) {
            if canWrite {
                Button {
                    Task { await mutate(["actions", MailAction.archive.rawValue], ids: [message.id]) }
                } label: { barIcon("archivebox") }
                    .disabled(mutating)
                    .accessibilityLabel("Archive")
                Menu {
                    if labelNames.isEmpty { Text("No labels") }
                    ForEach(labelNames, id: \.self) { name in
                        let present = message.summary.tags.contains(name)
                        Button(name, systemImage: present ? "checkmark" : "tag") {
                            Task {
                                await mutate(["tags"], ids: [message.id],
                                             add: present ? [] : [name], remove: present ? [name] : [])
                            }
                        }
                    }
                } label: { barIcon("tag") }
                    .disabled(mutating)
                    .accessibilityLabel("Labels")
            }
            if let onCompose {
                Menu {
                    Button("Reply") { onCompose("reply", message.id) }
                    Button("Reply all") { onCompose("reply_all", message.id) }
                    Button("Forward") { onCompose("forward", message.id) }
                } label: { barIcon("arrowshape.turn.up.left") }
                    .accessibilityLabel("Reply")
            }
            Menu {
                if canWrite {
                    ForEach(MailAction.allCases, id: \.self) { action in
                        Button(action.title, systemImage: action.symbol) {
                            Task { await mutate(["actions", action.rawValue], ids: [message.id]) }
                        }
                    }
                    Divider()
                }
                Button("Message details…", systemImage: "info.circle") { showDetails = true }
                if canWrite && canMove {
                    Button("Move to folder…", systemImage: "folder") { moving = true }
                }
                Button("View message source", systemImage: "doc.text.magnifyingglass") {
                    Task { await openSource(message.id) }
                }
                .disabled(downloadingSource)
                if message.hasHtml {
                    Divider()
                    Picker("Message format", selection: preferTextBinding) {
                        Text("Text").tag(true)
                        Text("Formatted").tag(false)
                    }
                }
            } label: { barIcon("ellipsis.circle") }
                .accessibilityLabel("Message actions")
        }
        .padding(.horizontal, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    @MainActor private func openSource(_ id: String) async {
        guard !downloadingSource else { return }
        downloadingSource = true
        sourceError = nil
        defer { downloadingSource = false }
        do {
            let (data, _) = try await server.request(["messages", id, "source"])
            sourcePreview = try await Task.detached { try DownloadedAttachment(data: data, name: "Message.eml") }.value
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
            else { sourceError = error.localizedDescription }
        }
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
    let offline: Bool
    let preferences: ReaderPreferences
    let preferText: Bool
    let onAutomaticRead: (() async -> Void)?
    let message: OpenedMail
    let tagColors: [String: String]
    @State private var expanded: Bool
    @State private var showFullBody: Bool
    @State private var automaticReadAttempted = false
    @State private var formatted = false
    @State private var preview: DownloadedAttachment?
    @State private var downloadError: String?
    @State private var downloading = false

    init(
        server: MailServer, message: OpenedMail, tagColors: [String: String],
        expanded: Bool, onSessionExpired: @escaping (MailError) -> Void,
        offline: Bool, preferText: Bool, preferences: ReaderPreferences,
        onAutomaticRead: (() async -> Void)?
    ) {
        self.server = server
        self.onSessionExpired = onSessionExpired
        self.offline = offline
        self.preferText = preferText
        self.preferences = preferences
        self.onAutomaticRead = onAutomaticRead
        _showFullBody = State(initialValue: !preferences.foldQuotes)
        self.message = message
        self.tagColors = tagColors
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 12) {
                recipients
                if !userTags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(userTags, id: \.self) { tag in
                                TagBadge(name: tag, override: tagColors[tag])
                            }
                        }
                    }
                }
                ForEach(message.details.attachments) { attachment in
                    Button {
                        Task { await download(attachment) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "doc")
                                .font(.title3)
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(attachment.name.isEmpty ? "Attachment" : attachment.name)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text("\(attachment.mimeType) · \(attachment.size.formatted(.byteCount(style: .file)))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(10)
                        .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .disabled(downloading || offline)
                }
                if downloading { ProgressView("Opening attachment") }
                if let downloadError { Text(downloadError).foregroundStyle(.red) }
                Divider()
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
                InitialsAvatar(name: sender, size: 34)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(sender).font(.headline).lineLimit(1)
                        Spacer(minLength: 8)
                        Text(MailStyle.listDate(message.summary.date))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if expanded, message.summary.date != nil {
                        Text(MailStyle.longDate(message.summary.date))
                            .font(.caption).foregroundStyle(.secondary)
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

    private var userTags: [String] { MailStyle.userTags(message.summary.tags) }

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
