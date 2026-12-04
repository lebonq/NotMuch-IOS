import SwiftUI

private enum MailTab: Hashable {
    case mail, outbox, settings
}

struct MailboxView: View {
    let server: MailServer
    let onDisconnect: () async throws -> Void
    let onSessionExpired: (MailError) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var scope = SearchScope()
    /// The query being edited; it shows the active query, as the PWA search box does.
    @State private var searchText = "tag:inbox"
    @State private var capabilities: MailCapabilities?
    @State private var accounts: [AccountSummary] = []
    @State private var mailboxes: [Mailbox] = []
    @State private var folders: [Mailbox] = []
    @State private var tagColors: [String: String] = [:]
    @State private var readerPreferences = ReaderPreferences()
    @State private var rows: [MailboxRow] = []
    @State private var pages: PagedResults?
    @State private var revision: String?
    @State private var loadedPage = -1
    @State private var hasMore = false
    @State private var skipped = 0
    @State private var loading = false
    @State private var generation = 0
    @State private var error: String?
    @State private var catalogError: String?
    @State private var liveWarning: String?
    @State private var pendingRevision: String?
    @State private var disconnecting = false

    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var mutating = false
    @State private var mutationError: String?
    @State private var undoToken: String?
    @State private var labels: [String]?
    @State private var showLabels = false
    @State private var composer: ComposeTarget?
    @State private var showOfflineCopies = false
    @State private var tab = MailTab.mail
    @State private var openedMessage: MailSummary?

    private var canCompose: Bool {
        guard let capabilities else { return false }
        return capabilities.permissions.contains("compose") && capabilities.features.contains("durable_compose")
    }

    private var canWrite: Bool { capabilities?.permissions.contains("mail_write") == true }
    /// The closest loaded row in `step` direction that belongs to another conversation.
    private func neighbour(of message: MailSummary, step: Int) -> MailSummary? {
        guard let start = rows.firstIndex(where: { $0.id == message.id }) else { return nil }
        var index = start + step
        while rows.indices.contains(index) {
            if rows[index].message.threadId != message.threadId { return rows[index].message }
            index += step
        }
        return nil
    }

    private var durable: Bool { capabilities?.features.contains("durable_operations") == true }

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack { mailTab }
                .tabItem { Label("Mail", systemImage: "envelope") }
                .tag(MailTab.mail)
            if canCompose {
                OutboxView(server: server, onEdit: { composer = $0 }, onSessionExpired: onSessionExpired)
                    .tabItem { Label("Outbox", systemImage: "tray.and.arrow.up") }
                    .tag(MailTab.outbox)
            }
            NavigationStack {
                MailSettings(
                    server: server, capabilities: capabilities, accounts: accounts,
                    onChange: loadCatalog, onSessionExpired: onSessionExpired
                )
            }
            .tabItem { Label("Settings", systemImage: "gearshape") }
            .tag(MailTab.settings)
        }
        .sheet(item: $composer) { target in
            ComposeView(server: server, target: target, accounts: accounts, onSessionExpired: onSessionExpired)
        }
        .task { await loadCatalog() }
        .task(id: scope) {
            rows = []
            pages = nil
            selecting = false
            selection = []
            revision = nil
            loadedPage = -1
            skipped = 0
            hasMore = false
            await load(reset: true)
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            if loadedPage >= 0 { await load(reset: true, preservePages: true) }
            await followRevisions()
        }
        .onChange(of: openedMessage == nil) { _, closed in
            // Without live updates the list would keep showing a message read in the reader as unread.
            if closed, liveWarning != nil { Task { await load(reset: true, preservePages: true) } }
        }
        .onChange(of: loading) { _, busy in
            if !busy, let pendingRevision, pendingRevision != revision {
                self.pendingRevision = nil
                Task { await load(reset: true, preservePages: true) }
            }
        }
    }

    private var subtitle: String {
        let place = scope.account ?? "All accounts"
        let count = rows.count
        return "\(place) · \(count) \(count == 1 ? "message" : "messages")"
    }

    private var composeButton: some View {
        Button {
            composer = ComposeTarget(mode: "new", account: scope.account)
        } label: {
            Image(systemName: "pencil")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
                .background(Color.accentColor, in: Circle())
                .shadow(radius: 4, y: 2)
        }
        .accessibilityLabel("Compose")
        .padding(.trailing, 20)
        .padding(.bottom, 16)
    }

    private var mailTab: some View {
        List {
            searchField
            if let error {
                Text(error).foregroundStyle(.red)
                Button("Retry") { Task { await load(reset: true) } }
            }
            if let mutationError { Text(mutationError).foregroundStyle(.red) }
            if let undoToken {
                Button("Undo last change") { Task { await undo(undoToken) } }
                    .disabled(mutating)
            }
            if let catalogError {
                Text(catalogError).foregroundStyle(.red)
                Button("Reload mailboxes") { Task { await loadCatalog() } }
            }
            if let liveWarning {
                Text(liveWarning).font(.footnote).foregroundStyle(.secondary)
            }
            if skipped > 0 {
                Text("Unreadable messages: \(skipped)").foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                if selecting {
                    Button {
                        if !selection.insert(row.id).inserted { selection.remove(row.id) }
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: selection.contains(row.id) ? "checkmark.circle.fill" : "circle")
                                .font(.title2)
                                .foregroundStyle(selection.contains(row.id) ? Color.accentColor : Color.secondary)
                                .frame(width: 36, height: 36)
                            rowLabel(row, showAvatar: false)
                        }
                    }
                    .disabled(mutating)
                    .accessibilityAddTraits(selection.contains(row.id) ? .isSelected : [])
                } else {
                    Button {
                        openedMessage = row.message
                    } label: {
                        rowLabel(row, showAvatar: true)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(allowsFullSwipe: false) {
                        if canWrite, !scope.threaded {
                            Button("Archive", systemImage: "archivebox") {
                                Task { await apply(.archive, ids: [row.id]) }
                            }
                        }
                    }
                    .id(row.id)
                }
            }
            if loading {
                ProgressView("Loading mail")
            } else if hasMore {
                Button("Load more") { Task { await load(reset: false) } }
            } else if rows.isEmpty && error == nil && loadedPage >= 0 && skipped == 0 {
                ContentUnavailableView("No messages", systemImage: "tray")
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $openedMessage) { message in
            ConversationReader(
                server: server, selected: message, tagColors: tagColors,
                onSessionExpired: onSessionExpired,
                onCompose: canCompose ? { mode, id in
                    composer = ComposeTarget(mode: mode, messageID: id, account: scope.account)
                } : nil,
                preferences: readerPreferences, canWrite: canWrite, durable: durable,
                canMove: capabilities?.features.contains("physical_operations") == true,
                onPrevious: neighbour(of: message, step: -1) == nil ? nil : {
                    openedMessage = neighbour(of: message, step: -1)
                },
                onNext: neighbour(of: message, step: 1) == nil ? nil : {
                    openedMessage = neighbour(of: message, step: 1)
                }
            )
            .id(message.id)
        }
        .navigationDestination(isPresented: $showOfflineCopies) {
            OfflineCopiesView(server: server, tagColors: tagColors)
        }

        .toolbar {
            ToolbarItem(placement: .topBarLeading) { scopeMenu }
            ToolbarItem(placement: .topBarTrailing) {
                if selecting { selectionMenu } else { optionsMenu }
            }
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(title).font(.headline)
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if canCompose, !selecting { composeButton }
        }
        .sheet(isPresented: $showLabels) {
            if let labels {
                LabelChangesView(labels: labels) { add, remove in
                    let ids = selectedIDs
                    Task { await mutate(path: ["tags"], ids: ids, add: add, remove: remove) }
                }
            }
        }
        .refreshable {
            await loadCatalog()
            await load(reset: true, preservePages: true)
        }
    }

    /// First row of the list: visible at the top of the mailbox, scrolled away with the mail,
    /// like the PWA's search box. iOS's `.searchable` is either hidden at first or always pinned.
    private var searchField: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search with notmuch syntax", text: $searchText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit {
                    let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                    scope.query = query.isEmpty ? "tag:inbox" : query
                    searchText = scope.query
                }
                .accessibilityLabel("Search mail with notmuch query syntax")
            if searchText != scope.query {
                Button("Reset search", systemImage: "xmark.circle.fill") { searchText = scope.query }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.borderless)
            }
        }
        .listRowSeparator(.hidden)
    }

    private var title: String {
        if let box = (mailboxes + folders).first(where: { $0.query == scope.query }) { return box.name }
        return scope.query == "tag:inbox" ? "Inbox" : "Search"
    }

    private var scopeMenu: some View {
        Menu("Mailboxes", systemImage: "tray.full") {
            Picker("Account", selection: $scope.account) {
                Text("All accounts").tag(nil as String?)
                ForEach(accounts) { account in
                    Text(account.name).tag(Optional(account.name))
                }
            }
            Section("Mailboxes") {
                ForEach(mailboxes) { box in
                    Button(box.name) { choose(box) }
                }
            }
            if !folders.isEmpty {
                Section("Smart folders") {
                    ForEach(folders) { box in
                        Button(box.name) { choose(box) }
                    }
                }
            }
        }
    }

    private var optionsMenu: some View {
        Menu("Mail options", systemImage: "ellipsis.circle") {
            if canWrite, !scope.threaded {
                Button("Select messages", systemImage: "checkmark.circle") { selecting = true }
            }
            Toggle("Group conversations", isOn: $scope.threaded)
            Picker("Sort by", selection: $scope.order) {
                ForEach(SearchOrder.allCases, id: \.self) { order in
                    Text(order.rawValue.capitalized).tag(order)
                }
            }
            Button("Settings", systemImage: "gearshape") { tab = .settings }
            Button("Offline copies", systemImage: "tray") { showOfflineCopies = true }
            Button("Disconnect", role: .destructive) {
                Task {
                    disconnecting = true
                    defer { disconnecting = false }
                    do { try await onDisconnect() } catch { present(error) }
                }
            }
            .disabled(disconnecting)
        }
    }

    private var selectedIDs: [String] { rows.map(\.id).filter { selection.contains($0) } }

    private var selectionMenu: some View {
        Menu("\(selection.count) selected", systemImage: "checkmark.circle") {
            Button("Select loaded messages") { selection = Set(rows.map(\.id)) }
            Section {
                ForEach(MailAction.allCases, id: \.self) { action in
                    Button(action.title, systemImage: action.symbol) {
                        let ids = selectedIDs
                        Task { await apply(action, ids: ids) }
                    }
                    .disabled(selection.isEmpty || mutating)
                }
                Button("Labels", systemImage: "tag") {
                    Task {
                        do {
                            labels = try await server.get(["tags"])
                            showLabels = true
                        } catch { presentMutation(error) }
                    }
                }
                .disabled(selection.isEmpty || mutating)
            }
            Button("Done") {
                selecting = false
                selection = []
            }
        }
    }

    @MainActor private func apply(_ action: MailAction, ids: [String]) async {
        await mutate(path: ["actions", action.rawValue], ids: ids)
    }

    @MainActor private func mutate(
        path: [String], ids: [String], add: [String]? = nil, remove: [String]? = nil
    ) async {
        guard canWrite, !mutating, !ids.isEmpty, let revision else { return }
        mutating = true
        mutationError = nil
        defer { mutating = false }
        do {
            let input = MessageMutation(
                ids: ids, account: scope.account, q: scope.query, expectedRevision: revision,
                add: add, remove: remove
            )
            let result = try await server.mutate(path, body: MailServer.json(input), durable: durable)
            undoToken = result.undoToken
            mutationError = result.issue(expected: ids)
            selecting = false
            selection = []
        } catch {
            presentMutation(error)
        }
        await load(reset: true, preservePages: true)
    }

    @MainActor private func undo(_ token: String) async {
        guard !mutating else { return }
        mutating = true
        mutationError = nil
        undoToken = nil
        defer { mutating = false }
        do {
            let result = try await server.mutate(["undo", token], durable: durable)
            mutationError = result.issue(expected: nil)
        } catch { presentMutation(error) }
        await load(reset: true, preservePages: true)
    }

    @MainActor private func presentMutation(_ failure: Error) {
        if let mailError = failure as? MailError, mailError.expired { onSessionExpired(mailError) }
        else { mutationError = failure.localizedDescription }
    }

    private func choose(_ box: Mailbox) {
        searchText = box.query
        scope.query = box.query
    }

    private func rowLabel(_ row: MailboxRow, showAvatar: Bool) -> some View {
        let message = row.message
        let sender = message.senderName.isEmpty ? message.sender : message.senderName
        let chips = Array(MailStyle.userTags(message.tags).prefix(3))
        let threadCount = row.count ?? 1
        return HStack(alignment: .top, spacing: 12) {
            if showAvatar {
                InitialsAvatar(name: sender, size: 36)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if row.unread {
                        Circle().fill(Color.accentColor).frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                    }
                    Text(sender)
                        .font(.subheadline)
                        .fontWeight(row.unread ? .semibold : .regular)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(MailStyle.listDate(message.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(message.subject.isEmpty ? "(No subject)" : message.subject)
                    .font(.subheadline)
                    .foregroundStyle(row.unread ? Color.primary : Color.secondary)
                    .lineLimit(1)
                if !chips.isEmpty || threadCount > 1 {
                    HStack(spacing: 5) {
                        ForEach(chips, id: \.self) { tag in
                            TagBadge(name: tag, override: tagColors[tag])
                        }
                        Spacer(minLength: 4)
                        if threadCount > 1 {
                            Text("\(threadCount)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("\(threadCount) messages")
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @MainActor private func loadCatalog() async {
        catalogError = nil
        do {
            let available: MailCapabilities = try await server.get(["capabilities"])
            guard available.apiVersion == 1, available.schemaVersion == 1,
                  available.limits.searchPageSize > 0, available.limits.queryBytes > 0 else {
                throw MailError("This server API version is incompatible. Update the server or app.")
            }
            capabilities = available
            async let accountList: [AccountSummary] = server.get(["accounts"])
            async let mailboxList: [Mailbox] = server.get(["mailboxes"])
            async let colors = server.tagColors()
            async let preferenceDocument: MailPreferences = server.get(["preferences"])
            let (newAccounts, newMailboxes, newColors, newPreferences) = try await (
                accountList, mailboxList, colors, preferenceDocument
            )
            accounts = newAccounts
            mailboxes = newMailboxes
            tagColors = newColors
            readerPreferences = newPreferences.reader
            if available.features.contains("smart_folders") {
                let saved: SmartFolders = try await server.get(["smart-folders"])
                folders = saved.folders
            } else {
                folders = []
            }
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
            else if !Task.isCancelled { catalogError = error.localizedDescription }
        }
    }

    /// Loads the first page (`reset`), reloads every loaded page (`preservePages`) or
    /// appends the next page. All displayed pages always come from one database revision:
    /// when the revision changes between pages, every page is fetched again from page 0.
    @MainActor private func load(reset: Bool, preservePages: Bool = false) async {
        if !reset && (loading || !hasMore) { return }
        generation += 1
        let requestGeneration = generation
        let requestedScope = scope
        let size = min(50, capabilities?.limits.searchPageSize ?? 50)
        var through = reset ? (preservePages ? max(0, loadedPage) : 0) : loadedPage + 1
        loading = true
        error = nil
        defer { if generation == requestGeneration { loading = false } }
        let current = { !Task.isCancelled && generation == requestGeneration && scope == requestedScope }
        do {
            guard requestedScope.query.utf8.count <= (capabilities?.limits.queryBytes ?? 8192) else {
                throw MailError("The search expression is too long.")
            }
            if !reset, var results = pages {
                let next = try await server.search(requestedScope, page: results.lastPage + 1, size: size)
                guard current() else { return }
                if results.append(next) {
                    show(results)
                    return
                }
                // The revision changed since the loaded pages: reload them all with the new page.
                through = results.lastPage + 1
            }
            for _ in 0..<3 {
                var results = PagedResults(threaded: requestedScope.threaded)
                var consistent = true
                for index in 0...through {
                    let next = try await server.search(requestedScope, page: index, size: size)
                    guard current() else { return }
                    guard results.append(next) else {
                        consistent = false
                        break
                    }
                    if !results.hasMore { break }
                }
                if consistent {
                    show(results)
                    return
                }
            }
            throw MailError("Mail kept changing while loading. Pull down to refresh.")
        } catch {
            guard current() else { return }
            present(error)
        }
    }

    @MainActor private func show(_ results: PagedResults) {
        pages = results
        rows = results.rows
        selection.formIntersection(results.rows.map(\.id))
        skipped = results.skipped
        loadedPage = results.lastPage
        hasMore = results.hasMore
        revision = results.revision
    }

    @MainActor private func followRevisions() async {
        while !Task.isCancelled {
            do {
                try await server.watchRevisions { announced in
                    liveWarning = nil
                    guard announced != revision else { return }
                    if loading { pendingRevision = announced }
                    else { await load(reset: true, preservePages: true) }
                }
            } catch {
                if Task.isCancelled { return }
                if let failure = error as? MailError, failure.expired {
                    onSessionExpired(failure)
                    return
                }
                liveWarning = "Live updates paused. Pull down to refresh."
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    @MainActor private func present(_ failure: Error) {
        if let mailError = failure as? MailError, mailError.expired { onSessionExpired(mailError) }
        else { error = failure.localizedDescription }
    }
}
