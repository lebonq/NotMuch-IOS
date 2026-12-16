import SwiftUI

private enum MailTab: Hashable {
    case mail, search, settings
}

struct MailboxView: View {
    let server: MailServer
    let onDisconnect: () async throws -> Void
    let onSessionExpired: (MailError) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var notificationRouter = NotificationRouter.shared
    @State private var scope = SearchScope()
    /// The query being edited; it shows the active query.
    @State private var searchText = ""
    /// Quick scope under the search field. `scope.query` is the refined query while one is on;
    /// `chipBase` remembers the query it refines.
    @State private var chip = ScopeChip.all
    @State private var chipBase: String?
    @State private var chipCounts: [ScopeChip: Int] = [:]
    /// The account and query `chipCounts` answers, so totals of another query never show.
    @State private var chipCountsFor = ""
    @State private var drawerCounts: [String: Int] = [:]
    @State private var capabilities: MailCapabilities?
    @State private var accounts: [AccountSummary] = []
    @State private var mailboxes: [Mailbox] = []
    @State private var folders: [Mailbox] = []
    @State private var tagColors: [String: String] = [:]
    @State private var hiddenTags: Set<String> = []
    @AppStorage(ListStart.defaultsKey) private var listStart = "inbox"
    @AppStorage(ListStart.lastSearchKey) private var lastSearchQuery = ""
    /// The configured start list is opened once, from the first catalog.
    @State private var startApplied = false
    /// The row the select-mode drag began on decides whether the drag adds or removes rows.
    @State private var dragAdds: Bool?
    @State private var rowFrames: [String: CGRect] = [:]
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
    @State private var serverVersionWarning: String?
    @State private var pendingRevision: String?
    @State private var disconnecting = false
    @State private var confirmDisconnect = false

    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var mutating = false
    @State private var mutationError: String?
    @State private var undoToken: String?
    /// Changes asked for while another was in flight; sent in order once it finished.
    @State private var queuedMutations: [QueuedMutation] = []

    private struct QueuedMutation {
        let path: [String]
        let ids: [String]
        let add: [String]?
        let remove: [String]?
    }
    @State private var undoText = MutationToast.fallback
    @State private var labels: [String]?
    /// Every label the server listed, saved with the catalog so lists work offline.
    @State private var knownLabels: [String] = []
    @State private var showLabels = false
    @State private var composer: ComposeTarget?
    /// The server could not be reached: `rows` come from mail saved on this iPhone.
    @State private var offline = false
    @State private var offlineStore: String?
    @State private var offlineTotal = 0
    @State private var savedAnything = false
    @ObservedObject private var offlineSync = OfflineSync.shared
    @ObservedObject private var journal = OfflineJournal.shared
    @State private var showChanges = false
    @State private var tab = MailTab.mail
    @ObservedObject private var searchRouter = SearchRouter.shared
    @State private var openedMessage: MailSummary?
    @State private var showDrawer = false
    @State private var lastSync: Date?
    @State private var syncStatus: SyncStatus?
    @State private var showSync = false
    @State private var offlineSince: Date?
    @State private var showOutbox = false
    @State private var moveTarget: MoveTarget?
    @State private var outboxItems: [OutboxItem] = []

    private var uncertainCount: Int { outboxItems.filter { $0.state == "uncertain" }.count }

    private var canCompose: Bool {
        guard let capabilities else { return false }
        return capabilities.permissions.contains("compose") && capabilities.features.contains("durable_compose")
    }

    /// Offline, label changes and actions are kept and sent later when the server takes replays.
    private var canWrite: Bool {
        capabilities?.permissions.contains("mail_write") == true && (!offline || journal.available)
    }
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

    @AppStorage(AccentChoice.storageKey) private var accentStored = AccentChoice.default.rawValue

    private var durable: Bool { capabilities?.features.contains("durable_operations") == true }

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack { mailTab }
                .overlay(alignment: .leading) { edgeStrip }
                .tabItem { Label("Mail", systemImage: "envelope") }
                .tag(MailTab.mail)
            SearchView(
                server: server, tagColors: tagColors, onSessionExpired: onSessionExpired,
                readerPreferences: readerPreferences, knownLabels: knownLabels,
                hiddenTags: hiddenTags
            )
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
                .tag(MailTab.search)
            NavigationStack {
                MailSettings(
                    server: server, capabilities: capabilities, accounts: accounts,
                    onChange: loadCatalog, onSessionExpired: onSessionExpired
                )
            }
            .tabItem { Label("Settings", systemImage: "gearshape") }
            .tag(MailTab.settings)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let serverVersionWarning {
                Label(serverVersionWarning, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.regularMaterial)
            }
        }
        .tint(AccentChoice(stored: accentStored).color)
        .overlay { drawerOverlay }
        .onChange(of: showDrawer) { _, open in
            if open { Task { await loadDrawerCounts() } }
        }
        .onChange(of: searchRouter.pending) { _, query in
            if query != nil { tab = .search }
        }
        .sheet(item: $composer) { target in
            ComposeView(server: server, target: target, accounts: accounts, onSessionExpired: onSessionExpired)
                .nmSheetChrome()
        }
        .confirmationDialog(
            Self.disconnectQuestion(journal.entries.count), isPresented: $confirmDisconnect, titleVisibility: .visible
        ) {
            Button("Keep them on this iPhone") { disconnect(discardChanges: false) }
            Button("Discard them", role: .destructive) { disconnect(discardChanges: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Kept changes are sent the next time this iPhone connects to this server.")
        }
        .sheet(item: $moveTarget) { target in
            MoveMailView(
                server: server, messageID: target.id, subject: target.subject,
                onSessionExpired: onSessionExpired,
                onFinished: { Task { await load(reset: true, preservePages: true) } }
            )
            .nmSheetChrome()
        }
        .task {
            offlineSync.configure(server: server, onSessionExpired: onSessionExpired)
            offlineSync.start()
            await loadCatalog()
            applyListStart()
        }
        .task(id: ChipCountsKey(base: baseQuery, account: scope.account, revision: revision, offline: offline)) {
            await loadChipCounts()
        }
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
            await checkServerVersion()
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            offlineSync.start()
            await checkArrivals()
            await refreshSyncStatus()
            if loadedPage >= 0 || offline { await load(reset: true, preservePages: true) }
            await followRevisions()
        }
        .onReceive(notificationRouter.$target) { target in
            // A tapped new-mail notification opens its conversation.
            guard let target else { return }
            // Consume the request outside this publisher callback.
            Task { @MainActor in notificationRouter.target = nil }
            showDrawer = false
            composer = nil
            tab = .mail
            openedMessage = target.summary
        }
        .onChange(of: offline) { _, isOffline in
            offlineSince = isOffline ? Date() : nil
        }
        .onChange(of: openedMessage == nil) { _, closed in
            // Without live updates the list would keep showing a message read in the reader as unread.
            if closed, liveWarning != nil { Task { await load(reset: true, preservePages: true) } }
        }
        .onChange(of: journal.entries) { _, _ in
            // Offline, a change can move mail in or out of this view (archived, labelled).
            if offline { Task { await reloadSaved() } }
        }
        .onChange(of: offlineSync.refreshed) { _, _ in
            if offline { Task { await reloadSaved() } }
        }
        .onChange(of: journal.delivered) { _, _ in
            Task { await load(reset: true, preservePages: true) }
        }
        .onChange(of: loading) { _, busy in
            if !busy, let pendingRevision, pendingRevision != revision {
                self.pendingRevision = nil
                Task { await load(reset: true, preservePages: true) }
            }
        }
    }

    private var subtitle: String {
        // Totals come from the same metadata request as the scope chips; only trust them for this query.
        let known = chipCountsFor == chipScopeKey
        return MailboxSubtitle.text(
            place: scope.account ?? "All accounts",
            total: known ? chipCounts[.all] : nil, unread: known ? chipCounts[.unread] : nil,
            offline: offline, saved: rows.count)
    }

    private var syncState: (text: String, ok: Bool) {
        SyncText.caption(
            error: error, offline: offline, loading: loading, liveWarning: liveWarning != nil,
            syncFailed: syncStatus?.hasFailure == true, lastSync: lastSync)
    }

    private var canSync: Bool { capabilities?.permissions.contains("sync") == true }

    private var syncConnection: SyncConnection {
        if offline { return .offline(since: offlineSince) }
        return liveWarning != nil ? .livePaused : .online
    }

    private var syncFooter: SyncLine {
        SyncText.footer(status: syncStatus, offline: offline, lastSync: lastSync)
    }

    @MainActor private func refreshSyncStatus() async {
        guard !offline, let fresh: SyncStatus = try? await server.get(["sync", "status"]) else { return }
        syncStatus = fresh
    }

    private var headerSubtitle: Text {
        let state = syncState
        return Text(subtitle + " \u{00B7} ").foregroundColor(Color.secondary)
            + Text(state.text).foregroundColor(state.ok ? Color.secondary : Color.nmError)
    }

    private var drawerWidth: CGFloat { min(340, UIScreen.main.bounds.width * 0.82) }

    private var drawerOverlay: some View {
        ZStack(alignment: .leading) {
            Color.black.opacity(showDrawer ? 0.45 : 0)
                .ignoresSafeArea()
                .allowsHitTesting(showDrawer)
                .onTapGesture { showDrawer = false }
            MailDrawer(
                accounts: accounts, mailboxes: mailboxes, folders: folders,
                selectedAccount: scope.account, currentQuery: baseQuery, counts: drawerCounts, tagColors: tagColors,
                canCompose: canCompose, reviewCount: uncertainCount, syncText: syncFooter.text, syncFailed: syncFooter.failed,
                onSync: { showSync = true },
                onSelectAccount: { scope.account = $0 },
                onChoose: { choose($0) },
                onOutbox: { showOutbox = true },
                onSettings: { tab = .settings },
                onClose: { showDrawer = false }
            )
            .frame(width: drawerWidth)
            .frame(maxHeight: .infinity)
            .background(Color.nmBackground, ignoresSafeAreaEdges: .all)
            .clipShape(UnevenRoundedRectangle(bottomTrailingRadius: 20, topTrailingRadius: 20))
            .shadow(color: .black.opacity(0.25), radius: 8)
            .offset(x: showDrawer ? 0 : -(drawerWidth + 20))
            .allowsHitTesting(showDrawer)
            .accessibilityHidden(!showDrawer)
            .gesture(
                DragGesture(minimumDistance: 20).onEnded { value in
                    if value.translation.width < -40 { showDrawer = false }
                }
            )
        }
        .animation(.snappy, value: showDrawer)
    }

    /// Leading strip that opens the drawer; only on the inbox root so pushed screens keep the back swipe.
    @ViewBuilder private var edgeStrip: some View {
        if !showDrawer, openedMessage == nil, !showOutbox {
            Color.clear
                .frame(width: 20)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 10).onEnded { value in
                        if value.translation.width > 40 { showDrawer = true }
                    }
                )
        }
    }

    /// Rows with the changes still waiting to reach the server.
    private var shownRows: [MailboxRow] { rows.map { journal.overlay($0) } }

    private var groups: [(title: String, items: [MailboxRow])] {
        MailSections.group(shownRows, date: { MailStyle.parse($0.message.date) }, now: Date(), calendar: Calendar.current)
    }

    private var decisionText: String {
        let n = uncertainCount
        return "\(n) send\(n == 1 ? "" : "s") need\(n == 1 ? "s" : "") your decision"
    }

    private var composeButton: some View {
        GlassActionButton(title: "Compose", systemImage: "square.and.pencil", size: 56) {
            composer = ComposeTarget(mode: "new", account: scope.account)
        }
    }

    private static let fabSize: CGFloat = 56
    private static let floatingGap: CGFloat = 12

    /// Distance from the screen's right edge to the compose button's right edge: the iOS 26 floating
    /// tab bar is a centred capsule (about 91pt per tab), so the button lines up with its right end;
    /// earlier systems have a full-width bar and a 16pt margin.
    private func fabTrailingInset(width: CGFloat) -> CGFloat {
        if #available(iOS 26, *) { return max(16, (width - 91 * 3) / 2) }
        return 16
    }

    /// Compose button and result toast floating above the tab bar (the overlay already ends at the
    /// bar's top edge), 12pt clear of it. The toast stops short of the button.
    private var floatingLayer: some View {
        GeometryReader { geo in
            let showFAB = canCompose && !selecting
            let inset = fabTrailingInset(width: geo.size.width)
            ZStack(alignment: .bottomTrailing) {
                if showFAB {
                    composeButton.padding(.trailing, inset)
                }
                if let toast = activeToast {
                    NMToast(message: toast.text, isError: toast.isError) { toast.action() }
                        .padding(.leading, 16)
                        .padding(.trailing, showFAB ? inset + Self.fabSize + Self.floatingGap : 16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, showFAB ? (Self.fabSize - 48) / 2 : 0)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .padding(.bottom, Self.floatingGap)
        }
    }

    /// Mutation errors stay until dismissed; an undoable change shows for a few seconds.
    private var activeToast: (text: String, isError: Bool, action: () -> Void)? {
        if let mutationError {
            return (mutationError, true, { self.mutationError = nil })
        }
        if let undoToken {
            return (undoText, false, { Task { await undo(undoToken) } })
        }
        return nil
    }

    private var mailTab: some View {
        List {
            searchField
            chipRow
            if uncertainCount > 0 {
                DecisionBanner(text: decisionText, action: "Review") { showOutbox = true }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.nmBackground)
            }
            if let changesText {
                DecisionBanner(text: changesText, action: "Review") { showChanges = true }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.nmBackground)
            }
            if let error {
                Text(error).foregroundStyle(.red)
                Button("Retry") { Task { await load(reset: true) } }
            }
            // Offline, one banner or one empty state explains everything; no stacked errors.
            if let catalogError, !offline {
                Text(catalogError).foregroundStyle(.red)
                Button("Reload mailboxes") { Task { await loadCatalog() } }
            }
            if offline {
                if !rows.isEmpty {
                    OfflineBanner(text: offlineBannerText, onRetry: retry)
                        .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 6, trailing: 12))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.nmBackground)
                }
            } else if let liveWarning {
                Text(liveWarning).font(.footnote).foregroundStyle(.secondary)
            }
            if skipped > 0 {
                Text("Unreadable messages: \(skipped)").foregroundStyle(.secondary)
            }
            ForEach(groups, id: \.title) { group in
                SectionHeader(group.title)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.nmBackground)
                ForEach(group.items) { row in
                    mailRow(row)
                        .listRowBackground(Color.nmBackground)
                        .onAppear { prefetch(after: row) }
                }
            }
            if loading && rows.isEmpty {
                ProgressView("Loading mail")
            } else if offline {
                if rows.isEmpty {
                    OfflineStateView(
                        title: "You’re offline",
                        message: OfflineText.emptyMessage(savedAnything: savedAnything, place: title),
                        onRetry: retry,
                        settingsTitle: savedAnything ? nil : "Open Settings",
                        onSettings: savedAnything ? nil : { tab = .settings }
                    )
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.nmBackground)
                }
            } else if loading {
                ProgressView("Loading mail")
            } else if hasMore && error == nil {
                // Infinite scroll: the next page loads as soon as the end of the list shows.
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.nmBackground)
                    .listRowSeparator(.hidden)
                    .onAppear { Task { await load(reset: false) } }
            } else if rows.isEmpty && error == nil && loadedPage >= 0 && skipped == 0 {
                ContentUnavailableView("No messages", systemImage: "tray")
            }
            if canCompose {
                // Room under the last row for the floating compose button.
                Color.clear
                    .frame(height: Self.fabSize + Self.floatingGap)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .accessibilityHidden(true)
            }
        }
        .listStyle(.plain)
        .coordinateSpace(name: "mailRows")
        .onPreferenceChange(RowFramesKey.self) { rowFrames = $0 }
        .listSectionSpacing(.compact)
        .environment(\.defaultMinListHeaderHeight, 0)
        .environment(\.defaultMinListRowHeight, 1)
        .nmScreenBackground()
        .nmClearsTabBar()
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
                knownLabels: knownLabels,
                onPrevious: neighbour(of: message, step: -1) == nil ? nil : {
                    openedMessage = neighbour(of: message, step: -1)
                },
                onNext: neighbour(of: message, step: 1) == nil ? nil : {
                    openedMessage = neighbour(of: message, step: 1)
                },
                position: rows.firstIndex(where: { $0.id == message.id }).map { $0 + 1 },
                total: rows.count,
                onOpenMessage: { openedMessage = $0 },
                account: scope.account,
                onOpenDraft: canCompose ? { id in composer = ComposeTarget(mode: "reopen", draftID: id) } : nil
            )
            .id(message.id)
        }
        .navigationDestination(isPresented: $showChanges) {
            OfflineChangesView(server: server, tagColors: tagColors)
        }
        .navigationDestination(isPresented: $showOutbox) {
            OutboxView(
                server: server, onEdit: { composer = $0 }, onSessionExpired: onSessionExpired,
                onOpenSent: (mailboxes + folders).first { $0.name.lowercased() == "sent" }.map { box in
                    { showOutbox = false; choose(box) }
                })
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if selecting {
                    Button("Done") {
                        selecting = false
                        selection = []
                    }
                    .fontWeight(.semibold)
                } else {
                    Button {
                        showDrawer = true
                    } label: {
                        Image(systemName: "line.3.horizontal")
                    }
                    .accessibilityLabel("Mailboxes and accounts")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if selecting { selectionMenu } else { optionsMenu }
            }
            ToolbarItem(placement: .principal) {
                if selecting {
                    Text("\(selection.count) selected")
                        .font(.headline)
                        .frame(minHeight: 44)
                } else {
                Button { showSync = true } label: {
                    VStack(spacing: 0) {
                        Text(title).font(.headline)
                        headerSubtitle.font(.system(size: 12)).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Shows sync and connection status")
                }
            }
        }
        .overlay { floatingLayer }
        .animation(.easeOut(duration: 0.2), value: undoToken)
        .task(id: undoToken) {
            // The undo offer fades after a few seconds; a new change replaces it at once.
            guard undoToken != nil else { return }
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { undoToken = nil }
        }
        .sheet(isPresented: $showSync) {
            SyncStatusSheet(
                server: server, canSync: canSync, connection: syncConnection,
                accountNames: accounts.map(\.name), appLastSync: lastSync, initial: syncStatus,
                onStatus: { syncStatus = $0 }, onSessionExpired: onSessionExpired
            )
            .presentationDetents([.medium, .large])
            .nmSheetChrome()
        }
        .sheet(isPresented: $showLabels) {
            if let labels {
                LabelChangesView(
                    labels: labels, tagColors: tagColors,
                    selectedTags: rows.filter { selection.contains($0.id) }.map { Set($0.message.tags) }
                ) { add, remove in
                    let ids = selectedIDs
                    Task { await mutate(path: ["tags"], ids: ids, add: add, remove: remove) }
                }
                .nmSheetChrome()
            }
        }
        .refreshable {
            await loadCatalog()
            await load(reset: true, preservePages: true)
        }
        .onChange(of: showLabels) { _, open in
            if !open, !selecting { selection = [] }
        }
        .onChange(of: revision) { _, _ in Task { await loadOutbox() } }
        .onChange(of: showOutbox) { _, open in
            if !open { Task { await loadOutbox() } }
        }
    }

    /// First row of the list: visible at the top of the mailbox, scrolled away with the mail.
    /// iOS's `.searchable` is either hidden at first or always pinned.
    private var searchField: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search mail", text: $searchText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit {
                    let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                    chip = .all
                    chipBase = nil
                    scope.query = query.isEmpty ? ListStart.inboxQuery : query
                    searchText = query.isEmpty ? "" : scope.query
                }
                .accessibilityLabel("Search mail with notmuch query syntax")
            if !searchText.isEmpty, searchText != baseQuery {
                Button("Reset search", systemImage: "xmark.circle.fill") {
                    searchText = baseQuery == ListStart.inboxQuery ? "" : baseQuery
                }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(Color.nmRaised, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.nmLine, lineWidth: 1))
        .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.nmBackground)
    }

    /// The query before any chip refinement: what the mailbox or search field stands for.
    private var baseQuery: String { chipBase ?? scope.query }

    private struct ChipCountsKey: Equatable {
        let base: String
        let account: String?
        let revision: String?
        let offline: Bool
    }

    private var title: String {
        if let box = (mailboxes + folders).first(where: { $0.query == baseQuery }) { return box.name }
        return baseQuery == "tag:inbox" ? "Inbox" : "Search"
    }

    private func select(chip next: ScopeChip) {
        let base = baseQuery
        chip = next
        chipBase = next == .all ? nil : base
        scope.query = next.refine(base)
    }

    /// 32pt scroll row of All / Unread / Has attachment; counts are left out when they fail.
    private var chipRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(ScopeChip.allCases) { item in
                    Button { select(chip: item) } label: {
                        Text(chipCounts[item].map { "\(item.title) \($0)" } ?? item.title)
                            .font(.system(size: 13, weight: chip == item ? .semibold : .regular))
                            .foregroundStyle(chip == item ? Color.accentColor : Color.nmMuted)
                            .padding(.horizontal, 16)
                            .frame(height: 32)
                            .nmSelectedPill(chip == item)
                            .contentShape(Rectangle().inset(by: -6))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.title)
                    .accessibilityValue(chipCounts[item].map { "\($0)" } ?? "")
                    .accessibilityAddTraits(chip == item ? .isSelected : [])
                }
            }
            .padding(.horizontal, 8)
        }
        .frame(height: 32)
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .listRowBackground(Color.nmBackground)
    }

    private var chipScopeKey: String { "\(scope.account ?? "")\u{1F}\(baseQuery)" }

    @MainActor private func loadChipCounts() async {
        guard !offline else { chipCounts = [:]; return }
        let scopeKey = chipScopeKey
        let base = baseQuery
        let account = scope.account
        do {
            let body = try MailCounts.chipBody(base: base, account: account)
            let (data, _) = try await server.request(["search", "metadata"], method: "POST", body: body)
            let response = try MailServer.decode(MailCounts.Response.self, from: data)
            guard !Task.isCancelled else { return }
            chipCounts = MailCounts.chipTotals(response)
            chipCountsFor = scopeKey
        } catch {
            if !Task.isCancelled { chipCounts = [:]; chipCountsFor = "" }
        }
    }

    /// Unread counts beside the drawer's mailboxes; opening the drawer is what asks for them.
    @MainActor private func loadDrawerCounts() async {
        guard !offline else { return }
        let queries = Array(Set((mailboxes + folders).map(\.query))).sorted()
        guard !queries.isEmpty else { return }
        let account = scope.account
        var next: [String: Int] = [:]
        do {
            let bodies = try MailCounts.unreadBodies(queries: queries, account: account)
            for (index, body) in bodies.enumerated() {
                let (data, _) = try await server.request(["search", "metadata"], method: "POST", body: body)
                let response = try MailServer.decode(MailCounts.Response.self, from: data)
                let start = index * 25
                next.merge(MailCounts.unreadByQuery(response, queries: Array(queries[start..<min(start + 25, queries.count)]))) { $1 }
            }
            drawerCounts = next
        } catch {
            drawerCounts = next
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
            Button("Disconnect", role: .destructive) {
                if journal.entries.isEmpty { disconnect(discardChanges: false) } else { confirmDisconnect = true }
            }
            .disabled(disconnecting)
        }
    }

    nonisolated static func disconnectQuestion(_ count: Int) -> String {
        count == 1 ? "1 change made offline is not on the server yet."
            : "\(count) changes made offline are not on the server yet."
    }

    private func disconnect(discardChanges: Bool) {
        if discardChanges { journal.discardAll() }
        Task {
            disconnecting = true
            defer { disconnecting = false }
            do { try await onDisconnect() } catch { present(error) }
        }
    }

    /// Dragging from a checkbox down or up the list adds (or, when it began on a selected row,
    /// removes) every row it crosses. Only the checkbox starts it, so the list still scrolls.
    private func selectionDrag(startingAt start: String) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named("mailRows"))
            .onChanged { value in
                if dragAdds == nil { dragAdds = !selection.contains(start) }
                guard let adds = dragAdds else { return }
                let y = value.location.y
                guard let hit = rowFrames.first(where: { $0.value.minY <= y && y <= $0.value.maxY })?.key else { return }
                if adds { selection.insert(hit) } else { selection.remove(hit) }
            }
            .onEnded { _ in dragAdds = nil }
    }

    private var selectedIDs: [String] { rows.map(\.id).filter { selection.contains($0) } }

    private var selectionMenu: some View {
        Menu("Selection actions", systemImage: "ellipsis.circle") {
            Button("Select loaded messages") { selection = Set(rows.map(\.id)) }
            Button("Select unread", systemImage: "envelope.badge") { selection = RowSelection.unread(shownRows) }
            Button("Select read", systemImage: "envelope.open") { selection = RowSelection.read(shownRows) }
            Section {
                ForEach(MailAction.allCases, id: \.self) { action in
                    Button(action.title, systemImage: action.symbol) {
                        let ids = selectedIDs
                        Task { await apply(action, ids: ids) }
                    }
                    .disabled(selection.isEmpty || mutating)
                }
                Button("Labels", systemImage: "tag") {
                    openLabels(for: selectedIDs)
                }
                .disabled(selection.isEmpty || mutating)
            }
        }
    }

    @MainActor private func apply(_ action: MailAction, ids: [String]) async {
        await mutate(path: ["actions", action.rawValue], ids: ids)
    }

    @MainActor private func mutate(
        path: [String], ids: [String], add: [String]? = nil, remove: [String]? = nil
    ) async {
        guard canWrite, !ids.isEmpty else { return }
        if offline {
            recordOffline(path: path, ids: ids, add: add, remove: remove)
            return
        }
        if mutating {
            // A swipe made while another change is in flight waits its turn, not dropped.
            queuedMutations.append(QueuedMutation(path: path, ids: ids, add: add, remove: remove))
            return
        }
        await performMutation(path: path, ids: ids, add: add, remove: remove)
        await drainQueuedMutations()
    }

    @MainActor private func drainQueuedMutations() async {
        while !mutating, !queuedMutations.isEmpty {
            let next = queuedMutations.removeFirst()
            if offline {
                recordOffline(path: next.path, ids: next.ids, add: next.add, remove: next.remove)
            } else {
                await performMutation(path: next.path, ids: next.ids, add: next.add, remove: next.remove)
            }
        }
    }

    @MainActor private func performMutation(
        path: [String], ids: [String], add: [String]?, remove: [String]?
    ) async {
        guard let revision else {
            mutationError = "The mailbox is still loading. Try the change again in a moment."
            return
        }
        mutating = true
        mutationError = nil
        // The previous undo stays available until this change succeeds and replaces it.
        defer { mutating = false }
        do {
            let input = MessageMutation(
                ids: ids, account: scope.account, q: scope.query, expectedRevision: revision,
                add: add, remove: remove
            )
            let result = try await server.mutate(path, body: MailServer.json(input), durable: durable)
            undoToken = result.undoToken
            undoText = MutationToast.message(forPath: path)
            mutationError = result.issue(expected: ids)
            selecting = false
            selection = []
        } catch where OfflineJournal.isUnsent(error) && journal.available {
            // The request never left: keep the change and send it when the server answers.
            recordOffline(path: path, ids: ids, add: add, remove: remove)
            return
        } catch {
            presentMutation(error)
        }
        await load(reset: true, preservePages: true)
    }

    private var onlineStore: String? {
        guard capabilities?.features.contains("mail_index") == true, let revision else { return nil }
        return revision.split(separator: ":").first.map(String.init)
    }

    /// Keeps a change made without the server; it shows at once and is sent later.
    @MainActor private func recordOffline(path: [String], ids: [String], add: [String]?, remove: [String]?) {
        let summaries = shownRows.map(\.message).filter { ids.contains($0.id) }
        do {
            try journal.record(
                path: path, ids: ids, add: add ?? [], remove: remove ?? [], summaries: summaries,
                label: OfflineChangesView.label(path), store: offlineStore ?? onlineStore
            )
            mutationError = nil
            undoToken = nil
            selecting = false
            selection = []
        } catch {
            presentMutation(error)
        }
    }

    private var offlineBannerText: String {
        if loading { return "Connecting\u{2026}" }
        let waiting = journal.waiting.count
        if waiting > 0 { return "Offline \u{00B7} \(waiting) change\(waiting == 1 ? "" : "s") waiting" }
        if offlineSync.status.rebuilding { return "Offline · showing the last complete list while the new list downloads" }
        if let synced = offlineSync.status.synced {
            return "Offline · list synced \(synced.formatted(date: .abbreviated, time: .shortened))"
        }
        return "Offline \u{00B7} mail saved on this iPhone"
    }

    /// Conflicts and changes that need a look, or changes being sent.
    private var changesText: String? {
        let conflicts = journal.conflicts.count
        let attention = journal.needsAttention.count
        if let problem = journal.storageProblem { return problem }
        if let mismatch = journal.identityConflict {
            return "\(journal.entries.count) offline change\(journal.entries.count == 1 ? "" : "s") made as \(mismatch.recorded) are waiting for your review"
        }
        if conflicts > 0 {
            return conflicts == 1 ? "1 conflict: your iPhone change replaced the server’s" : "\(conflicts) conflicts: your iPhone changes replaced the server’s"
        }
        if attention > 0 { return "\(attention) offline change\(attention == 1 ? "" : "s") not applied" }
        if !offline, !journal.waiting.isEmpty { return "Sending \(journal.waiting.count) offline change\(journal.waiting.count == 1 ? "" : "s")\u{2026}" }
        return nil
    }

    @MainActor private func undo(_ token: String) async {
        guard !mutating else { return }
        mutating = true
        mutationError = nil
        defer { mutating = false }
        do {
            let result = try await server.mutate(["undo", token], durable: durable)
            undoToken = nil
            mutationError = result.issue(expected: nil)
        } catch { presentMutation(error) }
        await load(reset: true, preservePages: true)
        mutating = false
        await drainQueuedMutations()
    }

    @MainActor private func presentMutation(_ failure: Error) {
        if let mailError = failure as? MailError, mailError.expired { onSessionExpired(mailError) }
        else { mutationError = failure.localizedDescription }
    }

    /// Opens the list chosen in settings, once, unless the user already picked another one.
    @MainActor private func applyListStart() {
        guard !startApplied else { return }
        startApplied = true
        let wanted = ListStart.parse(listStart).query(lastSearch: lastSearchQuery, folders: folders)
        guard wanted != scope.query, scope.query == ListStart.inboxQuery,
              searchText.isEmpty || searchText == scope.query else { return }
        searchText = ""
        scope.query = wanted
    }

    private func choose(_ box: Mailbox) {
        searchText = ""
        chip = .all
        chipBase = nil
        scope.query = box.query
    }

    @ViewBuilder private func mailRow(_ row: MailboxRow) -> some View {
        let message = row.message
        let sender = message.senderName.isEmpty ? message.sender : message.senderName
        let count = row.count ?? 1
        let card = MailRow(
            sender: sender,
            date: MailStyle.listDate(message.date),
            subject: message.subject.isEmpty ? "(No subject)" : message.subject,
            unread: row.unread,
            thread: count > 1 ? "\(count)" : nil,
            labels: message.tags,
            tagColors: tagColors,
            attachment: message.tags.contains("attachment"),
            hiddenTags: hiddenTags,
            viewingTag: TagChips.exactTag(inQuery: baseQuery)
        )
        if selecting {
            Button {
                if !selection.insert(row.id).inserted { selection.remove(row.id) }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: selection.contains(row.id) ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selection.contains(row.id) ? Color.accentColor : Color.secondary)
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                        .highPriorityGesture(selectionDrag(startingAt: row.id))
                    card
                }
                .background(GeometryReader { proxy in
                    Color.clear.preference(
                        key: RowFramesKey.self, value: [row.id: proxy.frame(in: .named("mailRows"))]
                    )
                })
            }
            .buttonStyle(.plain)
            .listRowInsets(EdgeInsets())
            .disabled(mutating)
            .accessibilityAddTraits(selection.contains(row.id) ? .isSelected : [])
        } else {
            Button {
                openedMessage = row.message
            } label: {
                card
            }
            .buttonStyle(.plain)
            .listRowInsets(EdgeInsets())
            // Swipe right: archive (full swipe archives). Swipe left: read/unread, and a full
            // swipe moves the message to Trash (the outermost button).
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if canWrite, !scope.threaded {
                    Button(MailAction.archive.title, systemImage: MailAction.archive.symbol) {
                        Task { await apply(.archive, ids: [row.id]) }
                    }
                    .tint(.accentColor)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                if canWrite, !scope.threaded {
                    Button(MailAction.trash.title, systemImage: MailAction.trash.symbol, role: .destructive) {
                        Task { await apply(.trash, ids: [row.id]) }
                    }
                    Button(row.unread ? MailAction.markRead.title : MailAction.markUnread.title,
                           systemImage: row.unread ? MailAction.markRead.symbol : MailAction.markUnread.symbol) {
                        Task { await apply(row.unread ? .markRead : .markUnread, ids: [row.id]) }
                    }
                    .tint(.blue)
                }
            }
            .contextMenu {
                rowMenu(row)
            } preview: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(sender).font(.headline)
                    Text(message.subject.isEmpty ? "(No subject)" : message.subject).font(.subheadline)
                }
                .padding()
                .frame(width: 300, alignment: .leading)
            }
            .id(row.id)
        }
    }

    @ViewBuilder private func rowMenu(_ row: MailboxRow) -> some View {
        if canCompose {
            Button("Reply", systemImage: "arrowshape.turn.up.left") {
                composer = ComposeTarget(mode: "reply", messageID: row.message.id, account: scope.account)
            }
            Button("Forward", systemImage: "arrowshape.turn.up.right") {
                composer = ComposeTarget(mode: "forward", messageID: row.message.id, account: scope.account)
            }
        }
        if canWrite, !scope.threaded {
            Button(row.unread ? MailAction.markRead.title : MailAction.markUnread.title,
                   systemImage: row.unread ? MailAction.markRead.symbol : MailAction.markUnread.symbol) {
                Task { await apply(row.unread ? .markRead : .markUnread, ids: [row.id]) }
            }
            Button(MailAction.archive.title, systemImage: MailAction.archive.symbol) {
                Task { await apply(.archive, ids: [row.id]) }
            }
            Button("Labels", systemImage: "tag") {
                selection = [row.id]
                openLabels(for: [row.id])
            }
            if capabilities?.features.contains("physical_operations") == true {
                Button("Move to folder…", systemImage: "folder") {
                    moveTarget = MoveTarget(id: row.message.id, subject: row.message.subject)
                }
            }
            Button("Select", systemImage: "checkmark.circle") {
                selecting = true
                selection = [row.id]
            }
            Button(MailAction.trash.title, systemImage: MailAction.trash.symbol, role: .destructive) {
                Task { await apply(.trash, ids: [row.id]) }
            }
        }
    }

    @MainActor private func loadOutbox() async {
        guard canCompose else {
            outboxItems = []
            return
        }
        let fetched: [OutboxItem]? = try? await server.get(["outbox"])
        if let fetched { outboxItems = fetched }
    }

    /// Opens the label sheet at once with every label known on this iPhone; a refresh from the
    /// server runs in the background and never blocks or fails when offline.
    @MainActor private func openLabels(for ids: [String]) {
        let wanted = Set(ids)
        let used = rows.filter { wanted.contains($0.id) }.flatMap { $0.message.tags }
        labels = LabelCatalog.merge(knownLabels, Array(tagColors.keys), used)
        showLabels = true
        Task {
            guard let fresh: [String] = try? await server.get(["tags"]) else { return }
            knownLabels = LabelCatalog.merge(fresh)
            labels = LabelCatalog.merge(fresh, Array(tagColors.keys), used)
            if var saved = await ConversationCache.shared.catalog(session: server.token) {
                saved.labels = knownLabels
                try? await ConversationCache.shared.storeCatalog(saved, session: server.token)
            }
        }
    }

    @MainActor private func loadCatalog() async {
        catalogError = nil
        if mailboxes.isEmpty, accounts.isEmpty, let saved = await ConversationCache.shared.catalog(session: server.token) {
            apply(saved)
        }
        do {
            let available: MailCapabilities = try await server.get(["capabilities"])
            guard available.apiVersion == 1, available.schemaVersion == 1,
                  available.limits.searchPageSize > 0, available.limits.queryBytes > 0 else {
                throw MailError("This server API version is incompatible. Update the server or app.")
            }
            capabilities = available
            journal.setFeatures(available.features)
            async let accountList: [AccountSummary] = server.get(["accounts"])
            async let mailboxList: [Mailbox] = server.get(["mailboxes"])
            async let tagPrefs = server.tagPreferences()
            async let preferenceDocument: MailPreferences = server.get(["preferences"])
            async let labelList: [String] = server.get(["tags"])
            let (newAccounts, newMailboxes, newTagPreferences, newPreferences, newLabels) = try await (
                accountList, mailboxList, tagPrefs, preferenceDocument, labelList
            )
            let newColors = newTagPreferences.colors
            hiddenTags = newTagPreferences.hidden
            knownLabels = LabelCatalog.merge(newLabels)
            accounts = newAccounts
            mailboxes = newMailboxes
            tagColors = newColors
            readerPreferences = newPreferences.reader
            await loadOutbox()
            if available.features.contains("smart_folders") {
                let saved: SmartFolders = try await server.get(["smart-folders"])
                folders = saved.folders
            } else {
                folders = []
            }
            let catalog = OfflineCatalog(
                accounts: newAccounts.map(\.name), mailboxes: newMailboxes, folders: folders,
                tagColors: newColors, reader: newPreferences.reader, capabilities: available,
                labels: knownLabels
            )
            try? await ConversationCache.shared.storeCatalog(catalog, session: server.token)
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
            else if Task.isCancelled { return }
            else if OfflineMailbox.isUnreachable(error), let saved = await ConversationCache.shared.catalog(session: server.token) {
                // Offline: keep the mailboxes saved from the last connection instead of an error.
                if mailboxes.isEmpty { apply(saved) }
            } else {
                catalogError = error.localizedDescription
            }
        }
    }

    private func retry() {
        Task {
            await loadCatalog()
            await load(reset: true, preservePages: true)
            OfflineSync.shared.start()
        }
    }

    @MainActor private func apply(_ catalog: OfflineCatalog) {
        accounts = catalog.accounts.map { AccountSummary(name: $0) }
        if capabilities == nil { capabilities = catalog.capabilities }
        mailboxes = catalog.mailboxes
        folders = catalog.folders
        tagColors = catalog.tagColors
        knownLabels = LabelCatalog.merge(catalog.labels ?? Array(catalog.tagColors.keys))
        readerPreferences = catalog.reader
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
        if !reset, offline {
            await showSaved(requestedScope, generation: requestGeneration, prefill: false, append: true)
            return
        }
        if reset && rows.isEmpty {
            // Show saved mail at once; the server's answer replaces it when it arrives.
            Task { await showSaved(requestedScope, generation: requestGeneration, prefill: true) }
        }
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
            if reset, OfflineMailbox.isUnreachable(error) {
                await showSaved(requestedScope, generation: requestGeneration, prefill: false)
            } else {
                present(error)
            }
        }
    }

    @MainActor private func reloadSaved() async {
        guard offline, !loading else { return }
        await showSaved(scope, generation: generation, prefill: false)
    }

    @MainActor private func showSaved(
        _ requested: SearchScope, generation requestGeneration: Int, prefill: Bool, append: Bool = false
    ) async {
        let offset = append ? rows.count : 0
        do {
            let saved = try await MailIndex.shared.page(server, scope: requested, offset: offset,
                limit: 100, edits: journal.waiting)
            guard !Task.isCancelled, generation == requestGeneration, scope == requested else { return }
            if prefill, saved == nil || !loading || pages != nil || !rows.isEmpty { return }
            if append {
                guard offlineStore == saved?.store, offlineTotal == saved?.total else {
                    await showSaved(requested, generation: requestGeneration, prefill: false)
                    return
                }
                let loaded = Set(rows.map(\.id))
                rows += (saved?.rows ?? []).filter { !loaded.contains($0.id) }
            } else {
                rows = saved?.rows ?? []
                selection.formIntersection(rows.map(\.id))
            }
            offlineStore = saved?.store
            offlineTotal = saved?.total ?? 0
            savedAnything = saved != nil
            pages = nil
            revision = nil
            loadedPage = -1
            hasMore = rows.count < offlineTotal && !(saved?.rows.isEmpty ?? true)
            skipped = 0
            offline = true
            error = nil
        } catch {
            guard !prefill, generation == requestGeneration, scope == requested else { return }
            rows = []
            hasMore = false
            offline = true
            present(error)
        }
    }

    /// Starts loading the next page while the last rows are still ahead, so scrolling never
    /// stops at the end of the list.
    @MainActor private func prefetch(after row: MailboxRow) {
        guard hasMore, !loading, error == nil,
              rows.suffix(MailboxPrefetch.distance).contains(where: { $0.id == row.id }) else { return }
        Task { await load(reset: false) }
    }

    @MainActor private func show(_ results: PagedResults) {
        if capabilities?.features.contains("mail_index") == true,
           let store = results.revision?.split(separator: ":").first.map(String.init) {
            journal.noteStore(store)
        }
        if offline || !journal.waiting.isEmpty {
            // The server answers again: send what was changed offline.
            Task { await journal.replay(server: server, onSessionExpired: onSessionExpired) }
        }
        offline = false
        journal.noteContact()
        offlineStore = nil
        pages = results
        rows = results.rows
        selection.formIntersection(results.rows.map(\.id))
        skipped = results.skipped
        loadedPage = results.lastPage
        hasMore = results.hasMore
        revision = results.revision
        lastSync = Date()
    }

    @MainActor private func checkServerVersion() async {
        guard let expected = Bundle.main.object(forInfoDictionaryKey: "NotMuchExpectedServerRelease") as? String,
              !expected.isEmpty else { return }
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "version unavailable"
        while !Task.isCancelled {
            let release: ServerRelease? = try? await server.get(["health"])
            guard !Task.isCancelled else { return }
            serverVersionWarning = release?.warning(expected: expected, appVersion: appVersion)
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
        }
    }

    @MainActor private func followRevisions() async {
        while !Task.isCancelled {
            do {
                try await server.watchRevisions(newMail: { await checkArrivals() }) { announced in
                    liveWarning = nil
                    // The initial event also resumes downloads after reconnecting.
                    offlineSync.start()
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

    /// Posts a notification for each new message the server announced since the last check.
    /// Failures are kept for the notification settings screen.
    @MainActor private func checkArrivals() async {
        #if DEBUG
        if UIFixtureMode.isActive { return }
        #endif
        _ = try? await MailNotifier.shared.check(server)
    }

    @MainActor private func present(_ failure: Error) {
        if let mailError = failure as? MailError, mailError.expired { onSessionExpired(mailError) }
        else { error = failure.localizedDescription }
    }
}

/// The message a long-pressed row asks to move.
private struct MoveTarget: Identifiable {
    let id: String
    let subject: String
}

/// Frames of the rows shown in select mode, for drag-to-extend selection.
private struct RowFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}
