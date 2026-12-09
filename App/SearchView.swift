import SwiftUI

enum SearchQuery {
    /// Appends an operator to the query, separated by a space when needed.
    static func insert(_ op: String, into query: String) -> String {
        let token: String
        switch op {
        case "is:unread": token = "tag:unread"
        case "has:attachment": token = "tag:attachment"
        default: token = op
        }
        if query.isEmpty || query.hasSuffix(" ") { return query + token }
        return query + " " + token
    }
}

enum RecentQueries {
    /// Puts `query` first, removes older copies and keeps at most `limit` entries.
    static func push(_ query: String, into list: [String], limit: Int = 8) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return list }
        var result = [trimmed] + list.filter { $0 != trimmed }
        if result.count > limit { result = Array(result.prefix(limit)) }
        return result
    }
}

extension RecentQueries {
    /// Forgets every remembered search stored under `key`.
    static func clear(key: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }
}

/// Spots a mistyped operator ("form:camille") so the screen can offer the corrected query.
enum OperatorHint {
    struct Suggestion: Equatable {
        /// The word as corrected, for example `from:camille`.
        let word: String
        /// The whole query with that word corrected.
        let query: String
        /// The mistyped operator as written, for example `frm:`.
        var typo: String = ""
        /// The corrected operator, for example `from:`.
        var fix: String = ""
    }

    static let known: [String] = [
        "from", "to", "cc", "bcc", "tag", "is", "has", "date", "subject", "body", "id", "thread",
        "folder", "path", "attachment", "mimetype", "lastmod", "property", "query", "sexp",
    ]

    /// Edit distance where swapping two neighbours counts as one edit.
    static func distance(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var d = Array(repeating: Array(repeating: 0, count: y.count + 1), count: x.count + 1)
        for i in 0...x.count { d[i][0] = i }
        for j in 0...y.count { d[0][j] = j }
        for i in 1...x.count {
            for j in 1...y.count {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
                if i > 1, j > 1, x[i - 1] == y[j - 2], x[i - 2] == y[j - 1] {
                    d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1)
                }
            }
        }
        return d[x.count][y.count]
    }

    /// The first word whose operator is unknown but one edit from a known one.
    static func suggestion(for query: String) -> Suggestion? {
        var words: [(range: Range<String.Index>, text: String)] = []
        var start: String.Index?
        var inQuote = false
        var index = query.startIndex
        while index < query.endIndex {
            let ch = query[index]
            if ch == "\"" { inQuote.toggle() }
            if ch.isWhitespace && !inQuote {
                if let s = start { words.append((s..<index, String(query[s..<index]))); start = nil }
            } else if start == nil { start = index }
            index = query.index(after: index)
        }
        if let s = start { words.append((s..<query.endIndex, String(query[s...]))) }
        for word in words {
            var text = word.text
            var dash = ""
            if text.hasPrefix("-") { dash = "-"; text.removeFirst() }
            guard let colon = text.firstIndex(of: ":") else { continue }
            let name = text[..<colon].lowercased()
            guard name.count >= 2, !known.contains(name) else { continue }
            guard let match = known.first(where: { distance(name, $0) == 1 }) else { continue }
            let fixed = dash + match + text[colon...]
            var corrected = query
            corrected.replaceSubrange(word.range, with: fixed)
            return Suggestion(word: fixed, query: corrected, typo: String(text[...colon]), fix: dash + match + ":")
        }
        return nil
    }
}

struct SearchView: View {
    let server: MailServer
    let tagColors: [String: String]
    let onSessionExpired: (MailError) -> Void
    var readerPreferences = ReaderPreferences()
    var knownLabels: [String] = []
    var hiddenTags: Set<String> = []

    @ObservedObject private var router = SearchRouter.shared
    @State private var query = ""
    @State private var results: PagedResults?
    @State private var searchedQuery = ""
    @State private var elapsed: Double?
    @State private var loading = false
    @State private var error: String?
    @State private var generation = 0
    @State private var recent: [String] = []
    @State private var saved: [SmartFolderEntry] = []
    @State private var opened: MailSummary?
    @State private var capabilities: MailCapabilities?
    @State private var askingName = false
    @State private var folderName = ""
    @State private var notice: String?
    /// Results from mail saved on this iPhone, when the server cannot be reached.
    @State private var offlineRows: [MailboxRow]?
    @ObservedObject private var journal = OfflineJournal.shared
    @State private var savedConversations: [String: MailConversation] = [:]
    @State private var savedAnything = false
    @State private var serverLabels: [String] = []
    @State private var labelCounts: [String: Int] = [:]
    @State private var contactBook: ContactBook?
    /// Server correspondents for the lookup key they were fetched for.
    @State private var correspondentResult: (key: String, rows: [CorrespondentSuggestions.Correspondent])?
    @State private var correspondentCache: [String: [CorrespondentSuggestions.Correspondent]] = [:]
    @FocusState private var fieldFocused: Bool

    private static let operators = [
        "from:", "to:", "tag:", "date:", "subject:", "has:attachment", "is:unread",
    ]

    private var activeToken: TagSuggestions.Token? { TagSuggestions.activeToken(in: query) }
    private var suggestions: TagSuggestions.Result? {
        guard let token = activeToken else { return nil }
        let names = !serverLabels.isEmpty ? serverLabels : (!knownLabels.isEmpty ? knownLabels : Array(tagColors.keys))
        return TagSuggestions.rank(names: names, counts: labelCounts, prefix: token.prefix)
    }

    private var correspondentToken: CorrespondentSuggestions.Token? {
        CorrespondentSuggestions.activeToken(in: query)
    }

    private var correspondentKey: String? {
        correspondentToken.map { CorrespondentSuggestions.lookupKey(direction: $0.direction, text: $0.prefix) }
    }

    /// Contacts and server rows for the token being typed; nil when there is nothing to show.
    private var correspondents: CorrespondentSuggestions.Result? {
        guard let token = correspondentToken else { return nil }
        let fresh = correspondentResult?.key == correspondentKey ? correspondentResult?.rows : nil
        let result = CorrespondentSuggestions.merge(book: contactBook, server: fresh ?? [], text: token.prefix)
        return result.isEmpty ? nil : result
    }

    private func accept(_ row: CorrespondentSuggestions.Row) {
        guard let token = correspondentToken else { return }
        query = CorrespondentSuggestions.replace(token, in: query, with: row.address)
        fieldFocused = true
    }

    /// Debounced lookup for the current `from:` / `to:` token; stale answers are dropped.
    @MainActor private func lookupCorrespondents(_ key: String?) async {
        guard let key, let token = correspondentToken,
              capabilities?.features.contains(CorrespondentSuggestions.feature) == true else { return }
        if let cached = correspondentCache[key] {
            correspondentResult = (key, cached)
            return
        }
        guard let body = CorrespondentSuggestions.requestBody(direction: token.direction, text: token.prefix) else { return }
        try? await Task.sleep(nanoseconds: 250_000_000)
        guard !Task.isCancelled else { return }
        do {
            let (data, _) = try await server.request(["correspondents"], method: "POST", body: body)
            guard !Task.isCancelled, correspondentKey == key,
                  let rows = CorrespondentSuggestions.decode(data) else { return }
            if correspondentCache.count >= 30 { correspondentCache = [:] }
            correspondentCache[key] = rows
            correspondentResult = (key, rows)
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
        }
    }

    private func dot(_ name: String) -> Color { TagBadge(name: name, override: tagColors[name]).swatch }

    private func accept(_ name: String) {
        guard let token = activeToken else { return }
        query = TagSuggestions.replace(token, in: query, with: name)
        fieldFocused = true
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var showingResults: Bool { results != nil || offlineRows != nil }
    private var offline: Bool { offlineRows != nil }
    private var recentKey: String { "recentSearches." + server.origin.absoluteString }
    private var canWrite: Bool { capabilities?.permissions.contains("mail_write") == true }
    private var durable: Bool { capabilities?.features.contains("durable_operations") == true }

    private var groups: [(title: String, items: [MailboxRow])] {
        MailSections.group(
            offlineRows ?? results?.rows ?? [], date: { MailStyle.parse($0.message.date) },
            now: Date(), calendar: Calendar.current
        )
    }

    var body: some View {
        NavigationStack {
            List {
                searchField
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 14, bottom: 2, trailing: 14))
                    .listRowBackground(Color.nmBackground)
                if let suggestions {
                    suggestionRows(suggestions)
                } else if let correspondents, let token = correspondentToken {
                    CorrespondentRows(result: correspondents, direction: token.direction, onPick: accept)
                } else {
                    operatorChips
                    messages
                }
            }
            .listStyle(.plain)
            .listSectionSpacing(.compact)
            .environment(\.defaultMinListHeaderHeight, 0)
            .environment(\.defaultMinListRowHeight, 1)
            .nmScreenBackground()
            .nmClearsTabBar()
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(item: $opened) { message in
                ConversationReader(
                    server: server, selected: message, tagColors: tagColors,
                    onSessionExpired: onSessionExpired, onCompose: nil,
                    cached: offline ? savedConversations[message.threadId] : nil,
                    preferences: readerPreferences,
                    canWrite: canWrite && (!offline || journal.available), durable: durable,
                    knownLabels: knownLabels,
                    onOpenMessage: { opened = $0 }
                )
                .id(message.id)
            }
            .alert("Save as folder", isPresented: $askingName) {
                TextField("Name", text: $folderName)
                Button("Save") { Task { await saveFolder() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(trimmedQuery)
            }
            .onChange(of: router.pending) { _, _ in consumeRoutedQuery() }
            .task {
                consumeRoutedQuery()
                recent = UserDefaults.standard.stringArray(forKey: recentKey) ?? []
                await loadContext()
                await loadLabels()
                await loadContacts()
            }
            .task(id: correspondentKey) { await lookupCorrespondents(correspondentKey) }
            .onChange(of: journal.entries) { _, _ in
                // A label changed offline can move a saved message in or out of the results.
                if offline, !loading {
                    var scope = SearchScope()
                    scope.query = searchedQuery
                    let mine = generation
                    Task { await searchSaved(scope, generation: mine) }
                }
            }
        }
    }

    @ViewBuilder private var messages: some View {
        if let error {
            SearchErrorCard(message: error, hint: OperatorHint.suggestion(for: query)) { fixed in
                query = fixed
                Task { await run(fixed) }
            }
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.nmBackground)
        }
        if let notice {
            Text(notice).font(.footnote).foregroundStyle(Color.nmMuted)
        }
        if showingResults {
            resultsSection
        } else {
            idleSections
        }
    }

    @ViewBuilder private func suggestionRows(_ result: TagSuggestions.Result) -> some View {
        SectionHeader(TagSuggestions.header(result))
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.nmBackground)
        let prefix = activeToken?.prefix ?? ""
        ForEach(result.items, id: \.name) { item in
            Button { accept(item.name) } label: {
                HStack(spacing: 10) {
                    Circle().fill(dot(item.name)).frame(width: 11, height: 11)
                    Text(TagSuggestions.highlighted(item.name, prefix: prefix))
                        .font(.system(size: 15))
                        .foregroundStyle(Color.nmText)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if item.count > 0 {
                        Text("\(item.count)")
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(Color.nmMuted)
                    }
                }
                .frame(height: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowInsets(EdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14))
            .listRowBackground(Color.nmBackground)
        }
    }

    @ViewBuilder private var operatorChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Self.operators, id: \.self) { op in
                    Button {
                        query = SearchQuery.insert(op, into: query)
                    } label: {
                        Text(op)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(Color.nmMuted)
                            .padding(.horizontal, 12)
                            .frame(height: 34)
                            .background(Color.nmRaised, in: Capsule())
                            .overlay(Capsule().stroke(Color.nmLine, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
        }
        .frame(height: 34)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
        .listRowBackground(Color.nmBackground)
        Rectangle().fill(Color.nmDivider).frame(height: 1)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.nmBackground)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color.nmMuted)
            TextField("", text: $query, prompt: Text("Search mail").font(.system(size: 15)))
                .font(.system(size: 14, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityLabel("Notmuch query")
                .focused($fieldFocused)
                .onSubmit { Task { await run(query) } }
            if !query.isEmpty {
                Button {
                    query = ""
                    results = nil
                    offlineRows = nil
                    error = nil
                    elapsed = nil
                    generation += 1
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Color.nmMuted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear query")
            }
        }
        .nmField()
    }

    @ViewBuilder private var resultsSection: some View {
        if let offlineRows {
            if offlineRows.isEmpty {
                if loading {
                    ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.nmBackground)
                } else {
                    OfflineStateView(
                        title: savedAnything ? "No saved mail matches" : "You’re offline",
                        message: savedAnything
                            ? "Without a connection, search looks only in mail saved on this iPhone. Try again once the server is reachable."
                            : OfflineText.emptyMessage(savedAnything: false, place: "this search"),
                        onRetry: { Task { await run(searchedQuery) } }
                    )
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.nmBackground)
                }
            } else {
                SearchOfflineBanner(
                    text: "Offline \u{00B7} showing \(offlineRows.count) saved result\(offlineRows.count == 1 ? "" : "s")",
                    onRetry: { Task { await run(searchedQuery) } }
                )
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 2, leading: 14, bottom: 6, trailing: 14))
                .listRowBackground(Color.nmBackground)
                resultGroups
            }
        } else {
            onlineResults
        }
    }

    @ViewBuilder private var resultGroups: some View {
        ForEach(groups, id: \.title) { group in
            SectionHeader(group.title)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.nmBackground)
            ForEach(group.items) { row in
                resultRow(row)
                    .listRowBackground(Color.nmBackground)
                    .onAppear { prefetch(after: row) }
            }
        }
    }

    @ViewBuilder private var onlineResults: some View {
        HStack {
            Text(metaText)
                .font(.system(size: 13).monospacedDigit())
                .foregroundStyle(Color.nmMuted)
            Spacer()
            Button {
                folderName = ""
                askingName = true
            } label: {
                Text("Save as folder")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 4))
        .listRowBackground(Color.nmBackground)
        resultGroups
        if loading {
            ProgressView()
        } else if results?.hasMore == true && error == nil {
            // Infinite scroll: the next page loads as soon as the end of the list shows.
            ProgressView()
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.nmBackground)
                .listRowSeparator(.hidden)
                .onAppear { Task { await loadMore() } }
        } else if (results?.rows.isEmpty ?? true) && error == nil {
            NMStateCard(
                systemImage: "tray",
                title: "No messages",
                message: "Nothing matches \u{201C}\(searchedQuery)\u{201D}.",
                actions: [NMStateCard.Action("Edit query", prominent: true) { fieldFocused = true }]
            )
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 24, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.nmBackground)
        }
    }

    @ViewBuilder private var idleSections: some View {
        if !saved.isEmpty {
            idleHeader("Saved searches")
            idleCard {
                ForEach(Array(saved.enumerated()), id: \.element.name) { index, folder in
                    if index > 0 { Rectangle().fill(Color.nmDivider).frame(height: 1) }
                    Button {
                        query = folder.query
                        Task { await run(folder.query) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "bookmark").foregroundStyle(Color.accentColor)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(folder.name)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(Color.nmText)
                                Text(folder.query)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(Color.nmMuted)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 52)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        if !recent.isEmpty {
            idleHeader("Recent", clear: {
                RecentQueries.clear(key: recentKey)
                recent = []
            })
            idleCard {
                ForEach(Array(recent.enumerated()), id: \.element) { index, item in
                    if index > 0 { Rectangle().fill(Color.nmDivider).frame(height: 1) }
                    Button {
                        query = item
                        Task { await run(item) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "clock").foregroundStyle(Color.nmMuted).frame(width: 20)
                            Text(item)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(Color.nmText)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func idleHeader(_ title: String, clear: (() -> Void)? = nil) -> some View {
        HStack(spacing: 0) {
            SectionHeader(title).padding(.leading, 6)
            if let clear {
                Button(action: clear) {
                    Text("Clear")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 20)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear recent searches")
            }
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.nmBackground)
    }

    private func idleCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .background(Color.nmRaised, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.nmLine, lineWidth: 1))
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 8, trailing: 16))
            .listRowBackground(Color.nmBackground)
    }

    private var metaText: String {
        let count = results?.rows.count ?? 0
        let more = results?.hasMore == true ? "+" : ""
        var text = "\(count)\(more) result\(count == 1 && more.isEmpty ? "" : "s")"
        if let elapsed { text += " \u{00B7} " + String(format: "%.2f s", elapsed) }
        return text
    }

    @ViewBuilder private func resultRow(_ row: MailboxRow) -> some View {
        let message = row.message
        let sender = message.senderName.isEmpty ? message.sender : message.senderName
        let count = row.count ?? 1
        Button {
            opened = message
        } label: {
            MailRow(
                sender: sender,
                date: MailStyle.listDate(message.date),
                subject: message.subject.isEmpty ? "(No subject)" : message.subject,
                unread: row.unread,
                thread: count > 1 ? "\(count)" : nil,
                labels: message.tags,
                tagColors: tagColors,
                hiddenTags: hiddenTags
            )
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets())
    }

    // MARK: Loading

    @MainActor private func loadContext() async {
        do {
            let available: MailCapabilities = try await server.get(["capabilities"])
            capabilities = available
            if available.features.contains("smart_folders") {
                let list: SmartFolderList = try await server.get(["smart-folders"])
                saved = list.folders
            }
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
            else if capabilities == nil {
                // Offline: what the server allowed last time, so saved mail can still be labelled.
                capabilities = await ConversationCache.shared.catalog(session: server.token)?.capabilities
            }
        }
    }

    /// Label names and message counts for autocomplete. Failures leave counts at zero.
    @MainActor private func loadLabels() async {
        do {
            let names: [String] = try await server.get(["tags"])
            serverLabels = names
            var next: [String: Int] = [:]
            for body in try TagSuggestions.countsBodies(names: names) {
                let (data, _) = try await server.request(["search", "metadata"], method: "POST", body: body)
                let counts = try MailServer.decode(TagSuggestions.LabelCounts.self, from: data)
                for entry in counts.labels { if let total = entry.total { next[entry.name] = total } }
            }
            labelCounts = next
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
        }
    }

    /// The address book for `from:` / `to:` autocomplete. Without it, only server rows show.
    @MainActor private func loadContacts() async {
        guard capabilities?.features.contains("contact_book") == true else { return }
        contactBook = try? await server.loadContactBook().book
    }

    /// Runs a query another screen asked for (for example "All from sender" in message details).
    private func consumeRoutedQuery() {
        guard let routed = router.pending else { return }
        router.pending = nil
        opened = nil
        query = routed
        Task { await run(routed) }
    }

    @MainActor private func run(_ text: String) async {
        let requested = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requested.isEmpty else { return }
        UserDefaults.standard.set(requested, forKey: ListStart.lastSearchKey)
        generation += 1
        let mine = generation
        loading = true
        error = nil
        notice = nil
        results = nil
        searchedQuery = requested
        let started = Date()
        defer { if generation == mine { loading = false } }
        let size = min(50, capabilities?.limits.searchPageSize ?? 50)
        var scope = SearchScope()
        scope.query = requested
        do {
            for _ in 0..<3 {
                var paged = PagedResults(threaded: scope.threaded)
                let snapshot = try await server.search(scope, page: 0, size: size)
                guard generation == mine else { return }
                if paged.append(snapshot) {
                    offlineRows = nil
                    savedConversations = [:]
                    results = paged
                    elapsed = Date().timeIntervalSince(started)
                    recent = RecentQueries.push(requested, into: recent)
                    UserDefaults.standard.set(recent, forKey: recentKey)
                    return
                }
            }
            throw MailError("Mail kept changing while loading. Try again.")
        } catch {
            guard generation == mine else { return }
            if OfflineMailbox.isUnreachable(error) {
                await searchSaved(scope, generation: mine)
            } else {
                offlineRows = nil
                present(error)
            }
        }
    }

    /// Without the server, searches the conversations saved on this iPhone.
    @MainActor private func searchSaved(_ scope: SearchScope, generation mine: Int) async {
        let session = server.token
        let saved = ((try? await ConversationCache.shared.saved(session: session))?.conversations ?? []).map { journal.overlay($0) }
        let remembered = await ConversationCache.shared.remembered(key: OfflineMailbox.key(scope), session: session)
        let membership = await ConversationCache.shared.membership(session: session)
        guard generation == mine else { return }
        savedConversations = Dictionary(saved.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        savedAnything = !saved.isEmpty
        offlineRows = OfflineMailbox.rows(saved, scope: scope, remembered: remembered, membership: membership)
        recent = RecentQueries.push(scope.query, into: recent)
        UserDefaults.standard.set(recent, forKey: recentKey)
    }

    /// Starts loading the next page while the last rows are still ahead, so scrolling never
    /// stops at the end of the list.
    @MainActor private func prefetch(after row: MailboxRow) {
        guard let rows = results?.rows, results?.hasMore == true, !loading, error == nil,
              rows.suffix(MailboxPrefetch.distance).contains(where: { $0.id == row.id }) else { return }
        Task { await loadMore() }
    }

    @MainActor private func loadMore() async {
        guard var paged = results, paged.hasMore, !loading else { return }
        let mine = generation
        loading = true
        defer { loading = false }
        var scope = SearchScope()
        scope.query = searchedQuery
        let size = min(50, capabilities?.limits.searchPageSize ?? 50)
        do {
            let next = try await server.search(scope, page: paged.lastPage + 1, size: size)
            guard generation == mine else { return }
            if paged.append(next) {
                results = paged
            } else {
                error = "Mail changed while loading. Search again to refresh."
            }
        } catch {
            guard generation == mine else { return }
            present(error)
        }
    }

    // MARK: Smart folders

    @MainActor private func saveFolder() async {
        let name = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = SmartFolderEntry(name: name, query: searchedQuery)
        error = nil
        notice = nil
        do {
            var list: SmartFolderList = try await server.get(["smart-folders"])
            for attempt in 0..<2 {
                let updated = list.folders + [entry]
                if let problem = SmartFolderRules.problem(updated) {
                    error = problem
                    return
                }
                do {
                    let (data, _) = try await server.request(
                        ["smart-folders"], method: "PUT",
                        body: MailServer.json(SmartFolderWrite(version: list.version, folders: updated))
                    )
                    let result = try MailServer.decode(SmartFolderList.self, from: data)
                    saved = result.folders
                    notice = "Saved \"\(name)\"."
                    return
                } catch {
                    guard attempt == 0, let failure = error as? MailError,
                          let current = SmartFolderRules.conflictList(failure) else { throw error }
                    list = current
                }
            }
        } catch {
            present(error)
        }
    }

    @MainActor private func present(_ failure: Error) {
        if let mailError = failure as? MailError, mailError.expired { onSessionExpired(mailError) }
        else { error = failure.localizedDescription }
    }
}

/// Failed search: a compact left-aligned card that names the problem, and, when the query looks
/// mistyped, a "Did you mean" row (like a Recent row) that runs the corrected query.
private struct SearchErrorCard: View {
    let message: String
    let hint: OperatorHint.Suggestion?
    let onApply: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.nmError)
                    .frame(width: 32, height: 32)
                    .background(Color.nmError.opacity(0.14), in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.nmText)
                    Text(message)
                        .font(.system(size: 14))
                        .foregroundStyle(Color.nmMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 12)
            if let hint {
                Rectangle().fill(Color.nmDivider).frame(height: 1)
                Text("Did you mean")
                    .font(.system(size: 12, weight: .semibold))
                    .tracking(0.5)
                    .textCase(.uppercase)
                    .foregroundStyle(Color.nmMuted)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                Button { onApply(hint.query) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 20)
                        suggestionText(hint)
                            .font(.system(size: 15, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.nmMuted)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Did you mean \(hint.query)?")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.nmPanel, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.nmLine, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    private var title: String {
        if let hint, !hint.typo.isEmpty { return "\u{201C}\(hint.typo)\u{201D} isn\u{2019}t a search operator" }
        return "Search failed"
    }

    /// The corrected query with the fixed operator in the accent colour.
    private func suggestionText(_ hint: OperatorHint.Suggestion) -> Text {
        guard !hint.fix.isEmpty, let range = hint.query.range(of: hint.word) else {
            return Text(hint.query).foregroundColor(Color.nmText)
        }
        let before = String(hint.query[..<range.lowerBound])
        let rest = String(hint.word.dropFirst(hint.fix.count))
        let after = String(hint.query[range.upperBound...])
        return Text(before).foregroundColor(Color.nmText)
            + Text(hint.fix).foregroundColor(Color.accentColor).bold()
            + Text(rest + after).foregroundColor(Color.nmText)
    }
}

/// "Offline" notice for saved results, in the warning colours, with a 44pt Retry.
private struct SearchOfflineBanner: View {
    let text: String
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.slash").font(.system(size: 12, weight: .semibold))
            Text(text).font(.system(size: 13)).lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 4)
            Button(action: onRetry) {
                Text("Retry")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .foregroundStyle(Color.nmWarn)
        .padding(.leading, 12)
        .padding(.trailing, 2)
        .background(Color.nmWarnSoft, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}
