import SwiftUI

struct ConversationReader: View {
    let server: MailServer
    let selected: MailSummary
    let tagColors: [String: String]
    let onSessionExpired: (MailError) -> Void
    let onCompose: ((String, String) -> Void)?

    var preferences = ReaderPreferences()
    var canWrite = false
    var durable = false
    var canMove = false
    /// Every known label, proposed next to the coloured ones in the label picker.
    var knownLabels: [String] = []
    var onPrevious: (() -> Void)?
    var onNext: (() -> Void)?
    /// One-based position of this conversation in the list and the list size, when known.
    var position: Int?
    var total: Int?
    /// Opens another message (an earlier one from the sender) in this reader.
    var onOpenMessage: ((MailSummary) -> Void)?
    /// Account scope of the mailbox, used for quick-reply drafts like the composer's Reply.
    var account: String?
    /// Opens a saved reply draft (quick reply expanded into the full composer).
    var onOpenDraft: ((String) -> Void)?

    /// The conversation as loaded; `conversation` adds changes still waiting for the server.
    @State private var loadedConversation: MailConversation?
    @ObservedObject private var journal = OfflineJournal.shared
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
    @State private var labelling = false
    /// Lowercase addresses of the account identities, so recipients read "you".
    @State private var myAddresses: Set<String> = []
    @StateObject private var find = ReaderFind()
    @State private var finding = false
    @State private var unreadOnly = false
    /// Every label of the mailbox (`GET /tags`), loaded when the label sheet opens.
    @State private var mailboxLabels: [String] = []

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Text(subject)
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(Color.nmText)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.top, 8)
                    if let conversation {
                        conversationHeader(conversation)
                    }
                    if let error {
                        Text(error).foregroundStyle(Color.nmError).padding(.top, 8)
                        Button("Retry") { Task { await load() } }
                    }
                    if let mutationError { Text(mutationError).foregroundStyle(Color.nmError).padding(.top, 8) }
                    if let sourceError { Text(sourceError).foregroundStyle(Color.nmError).padding(.top, 8) }
                    if let undoToken {
                        Button("Undo last change") { Task { await undo(undoToken) } }
                            .disabled(mutating)
                            .padding(.top, 8)
                    }
                    if let cacheWarning {
                        Text(cacheWarning).font(.footnote).foregroundStyle(Color.nmMuted).padding(.top, 8)
                    }
                    if let conversation {
                        if conversation.skipped > 0 {
                            Text("Unreadable messages: \(conversation.skipped)")
                                .foregroundStyle(Color.nmMuted).padding(.top, 8)
                        }
                        if !conversation.messages.contains(where: { $0.id == selected.id }) {
                            Text("The selected message is no longer available.")
                                .foregroundStyle(Color.nmMuted).padding(.top, 8)
                        }
                        if conversation.messages.count > 1 { unreadFilter(conversation) }
                        Divider().padding(.top, 10)
                        ForEach(visibleMessages(conversation)) { message in
                            ReaderCard(
                                    server: server, message: message, tagColors: tagColors,
                                    expanded: message.id == selected.id, onSessionExpired: onSessionExpired,
                                    offline: conversationIsOffline, preferText: preferText,
                                    preferences: preferences, myAddresses: myAddresses,
                                    find: find, findActive: finding && message.id == targetMessage?.id,
                                    onAutomaticRead: canChange ? { await markOpenedRead(message.id) } : nil
                                )
                                .id(message.id)
                            Divider()
                        }
                    } else if error == nil {
                        ProgressView("Opening conversation").padding(.top, 16)
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: conversation != nil) { _, loaded in
                if loaded { scroll.scrollTo(selected.id, anchor: .top) }
            }
            .onChange(of: find.scrollRequest) { _, _ in
                withAnimation { scroll.scrollTo(find.scrollID, anchor: .center) }
            }
        }
        .background(Color.nmBackground)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if finding {
                FindBar(find: find) { finding = false; find.reset() }
            } else if let target = targetMessage, !conversationIsOffline || journal.available {
                VStack(spacing: 0) {
                    if let onCompose, let onOpenDraft {
                        QuickReplyBar(
                            server: server, message: lastMessage ?? target, account: account,
                            offline: conversationIsOffline, onSessionExpired: onSessionExpired,
                            onOpenDraft: onOpenDraft, onCompose: onCompose
                        )
                        .id((lastMessage ?? target).id)
                    }
                    actionBar(target)
                }
            }
        }
        .sheet(isPresented: $showDetails) {
            if let target = targetMessage {
                MessageDetailsView(
                    server: server, messageID: target.id,
                    hasUnsubscribe: target.details.hasUnsubscribe == true, onSessionExpired: onSessionExpired,
                    summary: target.summary, details: target.details, onOpenMessage: onOpenMessage
                )
                .nmSheetChrome()
            }
        }
        .sheet(isPresented: $moving) {
            if let target = targetMessage {
                MoveMailView(
                    server: server, messageID: target.id, subject: target.summary.subject,
                    onSessionExpired: onSessionExpired, onFinished: { Task { await load() } }
                )
                .nmSheetChrome()
            }
        }
        .sheet(isPresented: $labelling) {
            if let conversation, let target = targetMessage {
                LabelPicker(
                    messageTags: target.summary.tags,
                    conversationTags: conversation.messages.map { $0.summary.tags },
                    knownLabels: LabelCatalog.merge(knownLabels, mailboxLabels, Array(tagColors.keys)),
                    tagColors: tagColors,
                    onApply: { whole, add, remove in
                        let ids = whole ? conversation.messages.map(\.id) : [target.id]
                        Task { await mutate(["tags"], ids: ids, add: add, remove: remove) }
                    }
                )
                .presentationDetents([.medium, .large])
                .nmSheetChrome()
                .task { await loadMailboxLabels() }
            }
        }
        .sheet(item: $sourcePreview) { file in
            AttachmentPreview(file: file)
                .nmSheetChrome()
        }
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if let position, let total {
                    Text("\(position) of \(total)")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.nmMuted)
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
            Button("Previous conversation", systemImage: "chevron.up") { onPrevious?() }
                .disabled(onPrevious == nil)
            Button("Next conversation", systemImage: "chevron.down") { onNext?() }
                .disabled(onNext == nil)
            if canChange, let conversation {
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
        }
        .refreshable { await load() }
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .task { await loadIdentities() }
    }

    private var conversation: MailConversation? { loadedConversation.map { journal.overlay($0) } }

    /// Offline, changes are kept and sent later (when the server takes replays).
    private var canChange: Bool { canWrite && (!conversationIsOffline || journal.available) }

    private var preferText: Bool { preferTextOverride ?? preferences.preferText }

    private var preferTextBinding: Binding<Bool> {
        Binding<Bool>(get: { preferText }, set: { preferTextOverride = $0 })
    }

    /// The message the bottom bar acts on: the opened one, else the newest.
    /// The message a quick reply answers: the last one of the conversation.
    private var lastMessage: OpenedMail? { conversation?.messages.last }

    private var targetMessage: OpenedMail? {
        guard let conversation else { return nil }
        if let match = conversation.messages.first(where: { $0.id == selected.id }) { return match }
        return conversation.messages.last
    }

    /// The messages shown: all, or only unread ones plus the message that was opened.
    private func visibleMessages(_ conversation: MailConversation) -> [OpenedMail] {
        guard unreadOnly else { return conversation.messages }
        let ids = Set(ConversationFilter.visibleIDs(
            conversation.messages.map { (id: $0.id, unread: $0.summary.tags.contains("unread")) },
            unreadOnly: true, openID: selected.id
        ))
        return conversation.messages.filter { ids.contains($0.id) }
    }

    private func unreadFilter(_ conversation: MailConversation) -> some View {
        let unread = conversation.messages.filter { $0.summary.tags.contains("unread") }.count
        return Picker("Show", selection: $unreadOnly) {
            Text("All").tag(false)
            Text("Unread \(unread)").tag(true)
        }
        .pickerStyle(.segmented)
        .padding(.top, 8)
    }

    private func conversationHeader(_ conversation: MailConversation) -> some View {
        let labels = Array(Set(conversation.messages.flatMap { MailStyle.userTags($0.summary.tags) })).sorted()
        let attachments = conversation.messages.reduce(0) { $0 + $1.details.attachments.count }
        let count = conversation.messages.count
        var meta = "\(count) \(count == 1 ? "message" : "messages")"
        if attachments > 0 { meta += " · \(attachments) \(attachments == 1 ? "attachment" : "attachments")" }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if !labels.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(labels, id: \.self) { tag in
                            TagBadge(name: tag, override: tagColors[tag])
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            Text(meta).font(.system(size: 13)).foregroundStyle(Color.nmMuted).lineLimit(1)
                .fixedSize()
            if labels.isEmpty { Spacer(minLength: 0) }
        }
        .padding(.top, 4)
    }

    private func actionBar(_ message: OpenedMail) -> some View {
        GlassBar {
            if canChange {
                Button {
                    Task { await mutate(["actions", MailAction.archive.rawValue], ids: [message.id]) }
                } label: { GlassBarIcon("archivebox") }
                    .disabled(mutating)
                    .accessibilityLabel("Archive")
                Button {
                    labelling = true
                } label: { GlassBarIcon("tag") }
                    .disabled(mutating)
                    .accessibilityLabel("Labels")
            }
            if let onCompose {
                Button { onCompose("reply", message.id) } label: { GlassBarIcon("arrowshape.turn.up.left") }
                    .accessibilityLabel("Reply")
                Button { onCompose("reply_all", message.id) } label: { GlassBarIcon("arrowshape.turn.up.left.2") }
                    .accessibilityLabel("Reply all")
            }
            Menu {
                if let onCompose {
                    Button("Forward", systemImage: "arrowshape.turn.up.right") { onCompose("forward", message.id) }
                    Divider()
                }
                if canChange {
                    ForEach(MailAction.allCases, id: \.self) { action in
                        Button(action.title, systemImage: action.symbol) {
                            Task { await mutate(["actions", action.rawValue], ids: [message.id]) }
                        }
                    }
                    Divider()
                }
                Button("Find in message", systemImage: "magnifyingglass") { finding = true }
                Button("Message details…", systemImage: "info.circle") { showDetails = true }
                if canWrite && canMove && !conversationIsOffline {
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
            } label: { GlassBarIcon("ellipsis") }
                .accessibilityLabel("Message actions")
        }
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
        loading = true
        error = nil
        defer { loading = false }
        do {
            let (opened, data, stamp) = try await server.conversation(id: selected.threadId)
            guard !Task.isCancelled else { return }
            loadedConversation = opened
            revision = stamp
            conversationIsOffline = false
            cacheWarning = nil
            do {
                if let stamp { try await ConversationCache.shared.observe(revision: stamp, session: server.token) }
                try Task.checkCancellation()
                try await ConversationCache.shared.store(data, threadID: opened.id, session: server.token)
            } catch is CancellationError {
                return
            } catch { cacheWarning = "This conversation couldn’t be saved for offline reading." }
        } catch {
            guard !Task.isCancelled else { return }
            if let failure = error as? MailError, failure.expired {
                onSessionExpired(failure)
                return
            }
            if OfflineMailbox.isUnreachable(error) {
                do {
                    if let saved = try await ConversationCache.shared.read(threadID: selected.threadId, session: server.token) {
                        loadedConversation = saved
                        conversationIsOffline = true
                        cacheWarning = "Saved on this iPhone. Pull down to retry the server."
                        return
                    }
                } catch {
                    cacheWarning = "The offline copy couldn’t be read."
                }
                self.error = "This message isn’t saved on this iPhone. Connect to the server to open it."
                return
            }
            self.error = error.localizedDescription
        }
    }

    @MainActor private func mutate(_ path: [String], ids: [String], add: [String]? = nil, remove: [String]? = nil) async {
        guard !mutating, !ids.isEmpty else { return }
        if conversationIsOffline {
            recordOffline(path, ids: ids, add: add, remove: remove)
            return
        }
        guard let revision else { return }
        mutating = true
        mutationError = nil
        defer { mutating = false }
        do {
            let input = MessageMutation(ids: ids, account: nil, q: "*", expectedRevision: revision, add: add, remove: remove)
            let result = try await server.mutate(path, body: MailServer.json(input), durable: durable)
            undoToken = result.undoToken
            mutationError = result.issue(expected: ids)
        } catch where OfflineJournal.isUnsent(error) && journal.available {
            recordOffline(path, ids: ids, add: add, remove: remove)
            return
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure); return }
            mutationError = error.localizedDescription
        }
        await load()
    }

    /// Loads every mailbox label for the label sheet. Offline or on error the sheet keeps the
    /// labels it already knows (coloured ones and those on the conversation).
    /// Account addresses, so the recipient line can say "you"; failures just leave names as is.
    @MainActor private func loadIdentities() async {
        guard !conversationIsOffline,
              let accounts: [ManagedAccount] = try? await server.get(["accounts"]) else { return }
        myAddresses = Set(accounts.compactMap { $0.email?.lowercased() }.filter { !$0.isEmpty })
    }

    @MainActor private func loadMailboxLabels() async {
        do {
            let tags: [String] = try await server.get(["tags"])
            mailboxLabels = tags
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
        }
    }

    /// Applies the reading preference to an opened unread message. A database change since
    /// the conversation was read (409 `mail_selection_changed`) reloads it and retries once.
    /// The automatic change offers no undo button: Mark unread restores it explicitly.
    @MainActor private func markOpenedRead(_ id: String) async {
        while mutating || loading {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        }
        if conversationIsOffline {
            recordOffline(["actions", MailAction.markRead.rawValue], ids: [id])
            return
        }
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

    /// Keeps a change made without the server; it shows at once and is sent later.
    @MainActor private func recordOffline(_ path: [String], ids: [String], add: [String]? = nil, remove: [String]? = nil) {
        do {
            try journal.record(
                path: path, ids: ids, add: add ?? [], remove: remove ?? [],
                summaries: conversation?.messages.map(\.summary) ?? [], label: OfflineChangesView.label(path)
            )
            mutationError = nil
            undoToken = nil
        } catch {
            mutationError = error.localizedDescription
        }
    }

    /// Fetches the conversation again while a mutation holds `mutating`.
    @MainActor private func reload() async {
        do {
            let (opened, data, stamp) = try await server.conversation(id: selected.threadId)
            loadedConversation = opened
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
    let myAddresses: Set<String>
    let preferText: Bool
    @ObservedObject var find: ReaderFind
    let findActive: Bool
    let onAutomaticRead: (() async -> Void)?
    let message: OpenedMail
    let tagColors: [String: String]
    @State private var expanded: Bool
    @State private var showFullBody: Bool
    @State private var automaticReadAttempted = false
    @State private var preview: DownloadedAttachment?
    @State private var downloadError: String?
    @State private var downloading = false
    /// Indices of this message's attachments saved on this iPhone.
    @State private var savedAttachments: Set<Int> = []
    @State private var attachmentsExpanded = false
    @State private var recipientsExpanded = false

    init(
        server: MailServer, message: OpenedMail, tagColors: [String: String],
        expanded: Bool, onSessionExpired: @escaping (MailError) -> Void,
        offline: Bool, preferText: Bool, preferences: ReaderPreferences, myAddresses: Set<String>,
        find: ReaderFind, findActive: Bool,
        onAutomaticRead: (() async -> Void)?
    ) {
        _find = ObservedObject(wrappedValue: find)
        self.findActive = findActive
        self.server = server
        self.onSessionExpired = onSessionExpired
        self.offline = offline
        self.preferText = preferText
        self.preferences = preferences
        self.myAddresses = myAddresses
        self.onAutomaticRead = onAutomaticRead
        _showFullBody = State(initialValue: !preferences.foldQuotes)
        self.message = message
        self.tagColors = tagColors
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { expanded.toggle() } label: { header }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isButton)
            if expanded { expandedContent }
        }
        .padding(.vertical, expanded ? 12 : 0)
        .frame(minHeight: expanded ? nil : 57)
        .task(id: expanded) {
            guard expanded, let onAutomaticRead,
                  ReaderPreferences.automaticReadPolicies.contains(preferences.markRead), !automaticReadAttempted,
                  message.summary.tags.contains("unread") else { return }
            if preferences.markRead == "after_delay" {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            automaticReadAttempted = true
            await onAutomaticRead()
        }
        .sheet(item: $preview) { file in
            AttachmentPreview(file: file)
                .nmSheetChrome()
        }
        .onChange(of: find.query) { _, _ in reportTextFind() }
        .onChange(of: find.current) { _, _ in reportTextFind() }
        .onChange(of: findActive) { _, _ in reportTextFind() }
        .task(id: expanded) {
            guard expanded, !message.details.attachments.isEmpty else { return }
            savedAttachments = await ConversationCache.shared.savedAttachments(
                threadID: message.summary.threadId, messageID: message.id, session: server.token)
        }
    }

    @ViewBuilder private var header: some View {
        if expanded {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(sender).font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.nmText).lineLimit(1)
                Spacer(minLength: 8)
                Text(MailStyle.listDate(message.summary.date))
                    .font(.system(size: 13)).foregroundStyle(Color.nmMuted)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        } else {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(sender).font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.nmText).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(MailStyle.listDate(message.summary.date))
                        .font(.system(size: 12)).foregroundStyle(Color.nmMuted)
                }
                Text(message.foldedBody.replacingOccurrences(of: "\n", with: " "))
                    .font(.system(size: 14)).foregroundStyle(Color.nmMuted).lineLimit(1)
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 57, alignment: .leading)
            .contentShape(Rectangle())
        }
    }

    private var expandedContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            recipients
            if downloading { ProgressView("Opening attachment") }
            if let downloadError { Text(downloadError).foregroundStyle(Color.nmError) }
            if message.hasHtml, !offline, !preferText {
                FormattedMessageView(
                    server: server, id: message.id, onSessionExpired: onSessionExpired,
                    find: find, findActive: findActive && expanded
                )
            } else {
                plainText
            }
            attachmentList
        }
        .padding(.top, 8)
    }

    @ViewBuilder private var attachmentList: some View {
        let items = message.details.attachments
        if items.count >= 3 {
            let total = items.reduce(0) { $0 + $1.size }
            Button {
                attachmentsExpanded.toggle()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "paperclip")
                        .foregroundStyle(Color.accentColor)
                    Text("\(items.count) attachments · \(total.formatted(.byteCount(style: .file)))")
                        .font(.subheadline)
                        .foregroundStyle(Color.nmText)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: attachmentsExpanded ? "chevron.up" : "chevron.down")
                        .font(.footnote)
                        .foregroundStyle(Color.nmFaint)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 52)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.nmRaised))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.nmLine, lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(attachmentsExpanded ? "Hide attachments" : "Show \(items.count) attachments")
            if attachmentsExpanded {
                ForEach(items) { attachment in attachmentRow(attachment) }
            }
        } else {
            ForEach(items) { attachment in attachmentRow(attachment) }
        }
    }

    private func attachmentRow(_ attachment: MailAttachment) -> some View {
        let saved = savedAttachments.contains(attachment.index)
        let available = saved || !offline
        let name = attachment.name.isEmpty ? "Attachment" : attachment.name
        return Button {
            Task { await download(attachment) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: available ? AttachmentIcon.symbol(for: name) : "wifi.slash")
                    .font(.system(size: 20))
                    .foregroundStyle(available ? Color.accentColor : Color.nmFaint)
                    .frame(width: 28)
                Text(name)
                    .font(.system(size: 15))
                    .foregroundStyle(available ? Color.nmText : Color.nmMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(attachmentNote(attachment, saved: saved))
                    .font(.system(size: 13))
                    .foregroundStyle(Color.nmMuted)
                    .lineLimit(1)
                    .frame(minWidth: 64, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 52)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.nmRaised))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.nmLine, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(downloading || !available)
    }

    @ViewBuilder private var plainText: some View {
        if let failure = message.details.bodyError {
            Text(failure).foregroundStyle(Color.nmError)
        }
        // While searching, the whole text is shown so a match inside a folded quote is found.
        let body = showFullBody || textSearching ? message.body : message.foldedBody
        if textSearching && !body.isEmpty {
            FindHighlightedText(text: body, query: find.query, current: find.current, anchorPrefix: textAnchorPrefix)
        } else if !body.isEmpty {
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

    private var textAnchorPrefix: String { "find-text-\(message.id)-" }

    private var rendersHTML: Bool { message.hasHtml && !offline && !preferText }

    private var textSearching: Bool {
        findActive && expanded && !rendersHTML && !find.query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Reports the match count of the plain-text view and scrolls the current match into view.
    private func reportTextFind() {
        guard findActive, expanded, !rendersHTML else { return }
        let hits = TextFind.hits(in: message.body, query: find.query)
        if find.count != hits.count { find.count = hits.count }
        guard !hits.isEmpty else { return }
        let index = min(max(find.current, 0), hits.count - 1)
        find.requestScroll(to: "\(textAnchorPrefix)\(hits[index].line)")
    }

    private func attachmentNote(_ attachment: MailAttachment, saved: Bool) -> String {
        let size = attachment.size.formatted(.byteCount(style: .file))
        if saved { return size + " \u{00B7} Saved on this iPhone" }
        if offline { return size + " \u{00B7} Available with a connection" }
        return size
    }

    /// Opens a saved copy when there is one; otherwise downloads it and keeps it (up to
    /// 10 MB) for offline reading.
    @MainActor private func download(_ attachment: MailAttachment) async {
        let cache = ConversationCache.shared
        let thread = message.summary.threadId
        let name = attachment.name
        if let data = await cache.attachment(threadID: thread, messageID: message.id, index: attachment.index, session: server.token) {
            do { preview = try await Task.detached { try DownloadedAttachment(data: data, name: name) }.value }
            catch { downloadError = error.localizedDescription }
            return
        }
        if let data = await download(path: ["messages", message.id, "attachments", String(attachment.index)], name: name),
           data.count <= ConversationCache.maxAttachmentBytes {
            try? await cache.storeAttachment(data, threadID: thread, messageID: message.id, index: attachment.index, session: server.token)
            savedAttachments.insert(attachment.index)
        }
    }

    @discardableResult
    @MainActor private func download(path: [String], name: String) async -> Data? {
        guard !downloading else { return nil }
        downloading = true
        downloadError = nil
        defer { downloading = false }
        do {
            let (data, _) = try await server.request(path)
            preview = try await Task.detached { try DownloadedAttachment(data: data, name: name) }.value
            return data
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
            else if OfflineMailbox.isUnreachable(error) { downloadError = "This attachment isn’t saved on this iPhone. Open it again with a connection." }
            else { downloadError = error.localizedDescription }
            return nil
        }
    }

    private var userTags: [String] { MailStyle.userTags(message.summary.tags) }

    private var sender: String {
        let summary = message.summary
        if !summary.senderName.isEmpty { return summary.senderName }
        return summary.sender.isEmpty ? "Unknown sender" : summary.sender
    }

    /// One tap opens the From / To / Cc / Date card; another folds it back to one line.
    @ViewBuilder private var recipients: some View {
        let to = message.details.to, cc = message.details.cc
        VStack(alignment: .leading, spacing: 8) {
            Button {
                recipientsExpanded.toggle()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(summaryLine(to: to, cc: cc))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: recipientsExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.nmFaint)
                }
                .font(.system(size: 14)).foregroundStyle(Color.nmMuted)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(recipientsExpanded ? "Hide recipients" : "Show all recipients")
            if recipientsExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    detailRow("From", [message.summary.sender.isEmpty ? sender : fromLine])
                    if !to.isEmpty { detailRow("To", to) }
                    if !cc.isEmpty { detailRow("Cc", cc) }
                    if message.summary.date != nil { detailRow("Date", [MailStyle.longDate(message.summary.date)]) }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.nmRaised))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.nmLine, lineWidth: 1))
            }
        }
    }

    private var fromLine: String {
        let s = message.summary
        return s.senderName.isEmpty || s.senderName == s.sender ? s.sender : "\(s.senderName) <\(s.sender)>"
    }

    private func summaryLine(to: [String], cc: [String]) -> String {
        let line = RecipientSummary.text(to: to, cc: cc, me: myAddresses)
        return line.isEmpty ? "to undisclosed recipients" : line
    }

    private func detailRow(_ label: String, _ values: [String]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(.system(size: 13)).foregroundStyle(Color.nmMuted)
                .frame(width: 40, alignment: .leading)
            Text(values.joined(separator: ", ")).font(.system(size: 14)).foregroundStyle(Color.nmText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }
}

/// SF Symbol for an attachment by file extension.
enum AttachmentIcon {
    static func symbol(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "pdf": return "doc.richtext"
        case "png", "jpg", "jpeg", "gif", "heic", "webp": return "photo"
        case "zip", "gz", "tar", "7z": return "doc.zipper"
        case "xls", "xlsx", "csv", "numbers": return "tablecells"
        case "txt", "md", "rtf": return "doc.plaintext"
        case "mp3", "m4a", "wav": return "waveform"
        case "mov", "mp4": return "film"
        default: return "doc"
        }
    }
}
