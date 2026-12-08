import SwiftUI

// MARK: Contracts

struct MessageMimePart: Decodable, Identifiable, Hashable {
    let index: Int
    let parent: Int?
    let mimeType: String
    let disposition: String
    let name: String?
    let size: Int
    let displayed: Bool

    var id: Int { index }
}

/// One bounded page of `GET /messages/{id}/inspection`.
struct MessageInspection: Decodable {
    let section: String
    let text: String?
    let parts: [MessageMimePart]
    let nextOffset: Int?
    let truncated: Bool
    let error: String?
}

struct UnsubscribeOption: Decodable, Identifiable, Hashable {
    let url: String
    let label: String

    var id: String { url }
}

extension MailServer {
    func inspection(_ messageID: String, section: String, offset: Int, limit: Int) async throws -> MessageInspection {
        let (data, _) = try await request(["messages", messageID, "inspection"], query: [
            URLQueryItem(name: "section", value: section),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "limit", value: String(limit))
        ])
        return try Self.decode(MessageInspection.self, from: data)
    }

    func unsubscribeOptions(_ messageID: String) async throws -> [UnsubscribeOption] {
        let (data, _) = try await request(["messages", messageID, "unsubscribe"])
        return try Self.decode([UnsubscribeOption].self, from: data)
    }
}

// MARK: Details logic

/// Port of `protocol::mail::earlier_from_sender_query`: the raw notmuch query for older mail
/// from one sender. notmuch date range endpoints are inclusive, so the range ends one second
/// before `before` (epoch seconds), and the message itself is excluded.
enum EarlierFromSender {
    static func query(sender: String, messageID: String, before: Int) -> String? {
        let sender = sender.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sender.isEmpty,
              !sender.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        let end = before == Int.min ? before : before - 1
        return "from:\"\(quote(sender))\" and date:..@\(end) and not id:\"\(quote(messageID))\""
    }

    /// The "All from sender" search: every message from the address, across the whole store.
    static func allQuery(sender: String) -> String? {
        let sender = sender.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sender.isEmpty,
              !sender.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        return "from:\"\(quote(sender))\""
    }

    private static func quote(_ value: String) -> String {
        value.replacingOccurrences(of: "\"", with: "\"\"")
    }
}

/// Authentication-Results verdicts. Only a header from a configured trusted server counts as
/// a verdict; every other header is an unverified claim by whoever wrote it.
enum AuthVerdicts {
    enum Tone: Equatable { case pass, fail, neutral }

    struct Row: Equatable, Identifiable {
        let method: String
        let result: String
        let domain: String?
        var id: String { method + "/" + result + "/" + (domain ?? "") }
        var label: String { method.uppercased() }
        var tone: Tone { AuthVerdicts.tone(result) }
    }

    struct Summary: Equatable {
        /// The topmost header from a trusted server, as the desktop selects it.
        var trustedServer: String?
        var trusted: [Row] = []
        /// Servers whose headers are not trusted, in message order.
        var unverifiedServers: [String] = []
        var unverified: [Row] = []
    }

    static func tone(_ result: String) -> Tone {
        switch result.lowercased() {
        case "pass": return .pass
        case "fail", "hardfail", "permerror", "temperror": return .fail
        default: return .neutral
        }
    }

    static func summarize(_ headers: [AuthHeader], trustedIDs: [String]) -> Summary {
        let trusted = Set(trustedIDs.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
        func isTrusted(_ header: AuthHeader) -> Bool {
            guard let id = header.authservId?.trimmingCharacters(in: .whitespaces).lowercased(), !id.isEmpty else { return false }
            return trusted.contains(id)
        }
        func rows(_ header: AuthHeader) -> [Row] {
            header.results.map { Row(method: $0.method, result: $0.result, domain: $0.domain) }
        }
        var summary = Summary()
        let chosen = headers.firstIndex(where: isTrusted)
        for (index, header) in headers.enumerated() {
            if index == chosen {
                summary.trustedServer = header.authservId
                summary.trusted = rows(header)
            } else {
                summary.unverifiedServers.append(header.authservId ?? "unknown server")
                summary.unverified += rows(header)
            }
        }
        return summary
    }
}

/// Opens the Search tab with a query. The Mail tab selects the Search tab and the Search tab
/// runs the query, so a sheet deep in the reader needs no knowledge of either.
@MainActor final class SearchRouter: ObservableObject {
    static let shared = SearchRouter()
    @Published var pending: String?

    func open(_ query: String) { pending = query }
}

extension MailServer {
    /// `reader.trusted_authserv_ids`; empty when the server does not send the key.
    func trustedAuthservIDs() async throws -> [String] {
        let (data, _) = try await request(["preferences"])
        let document = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let reader = document?["reader"] as? [String: Any]
        return (reader?["trusted_authserv_ids"] as? [String]) ?? []
    }
}

// MARK: Sheet

/// Headers, MIME structure and unsubscribe options of one message. Every section pages
/// explicitly; an unsubscribe link opens only after the user confirms it.
struct MessageDetailsView: View {
    let server: MailServer
    let messageID: String
    let hasUnsubscribe: Bool
    let onSessionExpired: (MailError) -> Void
    /// The message being inspected; the readable summary, verdicts and sender history need it.
    var summary: MailSummary?
    var details: MailDetails?
    /// Opens an earlier message of the sender in the reader.
    var onOpenMessage: ((MailSummary) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var headers = ""
    @State private var headersNext: Int?
    @State private var headersLoaded = false
    @State private var headersError: String?
    @State private var headersTruncated = false

    @State private var parts: [MessageMimePart] = []
    @State private var partsNext: Int?
    @State private var partsLoaded = false
    @State private var partsError: String?
    @State private var partsTruncated = false

    @State private var options: [UnsubscribeOption] = []
    @State private var optionsLoaded = false
    @State private var pendingOption: UnsubscribeOption?
    @State private var confirmOption = false

    @State private var trustedIDs: [String]?
    @State private var earlier: [MailSummary] = []
    @State private var earlierLoaded = false

    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let error { Text(error).foregroundStyle(.red) }
                if let summary {
                    thisMessageSection(summary)
                    authenticationSection
                    earlierSection(summary)
                }
                headersSection
                mimeSection
                if hasUnsubscribe { unsubscribeSection }
            }
            .listStyle(.plain)
            .listSectionSpacing(.compact)
            .environment(\.defaultMinListHeaderHeight, 0)
            .nmScreenBackground()
            .navigationTitle("Message details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .overlay { if busy { ProgressView() } }
            .alert("Open this link?", isPresented: $confirmOption, presenting: pendingOption) { option in
                Button("Open") {
                    if let url = URL(string: option.url) { openURL(url) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { option in
                Text("\(option.label)\n\(option.url)\nThe link is sent by the message author; open it only if you trust it.")
            }
            .task {
                if summary != nil { await loadTrustedIDs() }
                await loadEarlier()
                await loadHeaders(more: false)
                await loadParts(more: false)
                if hasUnsubscribe { await loadOptions() }
            }
        }
    }

    // MARK: Readable summary

    private func copyRow(_ title: String, _ value: String?, mono: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.system(size: 13)).foregroundStyle(Color.nmMuted).frame(width: 78, alignment: .leading)
            if let value, !value.isEmpty {
                Text(value)
                    .font(mono ? .system(size: 12).monospaced() : .system(size: 14))
                    .foregroundStyle(Color.nmText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if mono {
                    Button { UIPasteboard.general.string = value } label: {
                        Image(systemName: "doc.on.doc").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.nmFaint)
                    .accessibilityLabel("Copy \(title)")
                }
            } else {
                Text("\u{2014}").foregroundStyle(Color.nmFaint).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .listRowBackground(Color.nmPanel)
    }

    private func thisMessageSection(_ summary: MailSummary) -> some View {
        let from = summary.senderName.isEmpty || summary.senderName == summary.sender
            ? summary.sender : "\(summary.senderName) <\(summary.sender)>"
        return Section {
            if summary.date != nil { copyRow("Date", MailStyle.longDate(summary.date), mono: false) }
            copyRow("From", from, mono: false)
            copyRow("Message-ID", details?.messageId, mono: true)
            if let reply = details?.inReplyTo, !reply.isEmpty { copyRow("In-Reply-To", reply, mono: true) }
            copyRow("List-Id", details?.listId, mono: true)
            if let replyTo = details?.replyTo, !replyTo.isEmpty {
                copyRow("Reply-To", replyTo.joined(separator: ", "), mono: false)
            }
        } header: {
            SectionHeader("This message").listRowInsets(EdgeInsets())
        }
    }

    @ViewBuilder private var authenticationSection: some View {
        let headers = details?.authHeaders ?? []
        let verdicts = AuthVerdicts.summarize(headers, trustedIDs: trustedIDs ?? [])
        Section {
            if headers.isEmpty {
                Text("No Authentication-Results header").foregroundStyle(.secondary).listRowBackground(Color.nmPanel)
            } else if verdicts.trusted.isEmpty && verdicts.trustedServer == nil {
                Text("No trusted verdict").foregroundStyle(Color.nmText).listRowBackground(Color.nmPanel)
            }
            if let server = verdicts.trustedServer {
                Text("Trusted server: \(server)").font(.system(size: 12)).foregroundStyle(Color.nmMuted)
                    .listRowBackground(Color.nmPanel)
                verdictRow(verdicts.trusted, trusted: true)
            }
            if !verdicts.unverifiedServers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Unverified header claims: \(verdicts.unverifiedServers.joined(separator: ", "))")
                        .font(.system(size: 12)).foregroundStyle(Color.nmMuted)
                    if verdicts.trusted.isEmpty { verdictFlow(verdicts.unverified, trusted: false) }
                    Text("These are what the sending server reported; the app does not check signatures.")
                        .font(.system(size: 12)).foregroundStyle(Color.nmFaint)
                }
                .listRowBackground(Color.nmPanel)
            }
        } header: {
            SectionHeader("Authentication").listRowInsets(EdgeInsets())
        }
    }

    private func verdictRow(_ rows: [AuthVerdicts.Row], trusted: Bool) -> some View {
        verdictFlow(rows, trusted: trusted).listRowBackground(Color.nmPanel)
    }

    @ViewBuilder private func verdictFlow(_ rows: [AuthVerdicts.Row], trusted: Bool) -> some View {
        if rows.isEmpty {
            Text("No supported verdicts").font(.system(size: 12)).foregroundStyle(Color.nmFaint)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(rows) { row in
                    HStack(spacing: 8) {
                        Text("\(row.label) \(row.result)")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .foregroundStyle(chipColor(row.tone, trusted: trusted))
                            .background(Capsule().fill(chipColor(row.tone, trusted: trusted).opacity(0.16)))
                        if let domain = row.domain, !domain.isEmpty {
                            Text(domain).font(.system(size: 12)).foregroundStyle(Color.nmSecondary).lineLimit(1)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func chipColor(_ tone: AuthVerdicts.Tone, trusted: Bool) -> Color {
        guard trusted else { return Color.nmMuted }
        switch tone {
        case .pass: return Color(red: 0.16, green: 0.6, blue: 0.34)
        case .fail: return Color.nmError
        case .neutral: return Color.nmMuted
        }
    }

    @ViewBuilder private func earlierSection(_ summary: MailSummary) -> some View {
        if let all = EarlierFromSender.allQuery(sender: summary.sender) {
            let name = summary.senderName.isEmpty ? summary.sender : summary.senderName
            Section {
                if earlierLoaded, earlier.isEmpty {
                    Text("No earlier mail from this sender.").foregroundStyle(.secondary).listRowBackground(Color.nmPanel)
                }
                ForEach(earlier) { item in
                    Button {
                        onOpenMessage?(item)
                        dismiss()
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(item.subject.isEmpty ? "(No subject)" : item.subject)
                                .font(.system(size: 14)).foregroundStyle(Color.nmText).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(MailStyle.listDate(item.date)).font(.system(size: 12)).foregroundStyle(Color.nmMuted)
                        }
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(onOpenMessage == nil)
                    .listRowBackground(Color.nmPanel)
                }
                Button {
                    SearchRouter.shared.open(all)
                    dismiss()
                } label: {
                    Text("All from \(name)\u{2026}").frame(minHeight: 44, alignment: .leading)
                }
                .listRowBackground(Color.nmPanel)
            } header: {
                SectionHeader("Earlier from this sender").listRowInsets(EdgeInsets())
            }
        }
    }

    @MainActor private func loadTrustedIDs() async {
        do { trustedIDs = try await server.trustedAuthservIDs() }
        catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
            trustedIDs = []
        }
    }

    @MainActor private func loadEarlier() async {
        guard let summary, let date = MailStyle.parse(summary.date),
              let query = EarlierFromSender.query(
                sender: summary.sender, messageID: summary.id, before: Int(date.timeIntervalSince1970)
              ) else { earlierLoaded = true; return }
        do {
            let page = try await server.search(SearchScope(query: query), page: 0, size: 5)
            earlier = Array(page.page.messages.prefix(5))
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure); return }
        }
        earlierLoaded = true
    }

    @ViewBuilder private var headersSection: some View {
        Section {
            if headersLoaded, headers.isEmpty, headersError == nil {
                Text("No headers").foregroundStyle(.secondary)
            }
            if !headers.isEmpty {
                Text(headers).font(.system(size: 12).monospaced()).textSelection(.enabled).listRowBackground(Color.nmPanel)
            }
            if let headersError { Text(headersError).foregroundStyle(.red) }
            if headersTruncated { Text("Headers are shown in part.").font(.footnote).foregroundStyle(.secondary) }
            if headersNext != nil {
                Button("Load more headers") { Task { await loadHeaders(more: true) } }.disabled(busy)
            }
        } header: {
            SectionHeader("Headers").listRowInsets(EdgeInsets())
        }
    }

    @ViewBuilder private var mimeSection: some View {
        Section {
            if partsLoaded, parts.isEmpty, partsError == nil {
                Text("No MIME parts").foregroundStyle(.secondary)
            }
            ForEach(parts) { part in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(part.index). \(part.mimeType)").font(.system(size: 13).monospaced())
                        let detail = partDetail(part)
                        if !detail.isEmpty {
                            Text(detail).font(.system(size: 12)).foregroundStyle(Color.nmSecondary)
                        }
                    }
                    Spacer(minLength: 4)
                    Text(part.size.formatted(.byteCount(style: .file)))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(Color.nmMuted)
                }
                .padding(.leading, part.parent == nil ? 0 : 12)
                .listRowBackground(Color.nmPanel)
                .accessibilityElement(children: .combine)
            }
            if let partsError { Text(partsError).foregroundStyle(.red) }
            if partsTruncated { Text("The list of parts is shown in part.").font(.footnote).foregroundStyle(.secondary) }
            if partsNext != nil {
                Button("Load more parts") { Task { await loadParts(more: true) } }.disabled(busy)
            }
        } header: {
            SectionHeader("MIME parts").listRowInsets(EdgeInsets())
        }
    }

    @ViewBuilder private var unsubscribeSection: some View {
        Section {
            if optionsLoaded, options.isEmpty { Text("No usable unsubscribe option.").foregroundStyle(.secondary) }
            ForEach(options) { option in
                Button {
                    pendingOption = option
                    confirmOption = true
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(option.label)
                        Text(option.url).font(.system(size: 12).monospaced()).foregroundStyle(Color.nmSecondary).lineLimit(2)
                    }
                }
                .listRowBackground(Color.nmPanel)
            }
        } header: {
            SectionHeader("Unsubscribe").listRowInsets(EdgeInsets())
        } footer: {
            Text("Nothing is opened until you confirm.")
                .font(.system(size: 12)).foregroundStyle(Color.nmMuted)
        }
    }

    private func partDetail(_ part: MessageMimePart) -> String {
        var pieces: [String] = []
        if let name = part.name, !name.isEmpty { pieces.append(name) }
        if !part.disposition.isEmpty { pieces.append(part.disposition) }
        pieces.append(part.size.formatted(.byteCount(style: .file)))
        if part.displayed { pieces.append("displayed") }
        return pieces.joined(separator: " · ")
    }

    @MainActor private func loadHeaders(more: Bool) async {
        let offset = more ? (headersNext ?? 0) : 0
        guard !more || headersNext != nil else { return }
        await perform {
            headersError = nil
            let page = try await server.inspection(messageID, section: "headers", offset: offset, limit: 65536)
            headers = more ? headers + (page.text ?? "") : (page.text ?? "")
            headersError = page.error
            headersTruncated = page.truncated
            if let next = page.nextOffset, next <= offset {
                headersNext = nil
                headersError = "Invalid header page from the server."
            } else {
                headersNext = page.nextOffset
            }
            headersLoaded = true
        }
    }

    @MainActor private func loadParts(more: Bool) async {
        let offset = more ? (partsNext ?? 0) : 0
        guard !more || partsNext != nil else { return }
        await perform {
            partsError = nil
            let page = try await server.inspection(messageID, section: "mime", offset: offset, limit: 100)
            parts = more ? parts + page.parts : page.parts
            partsError = page.error
            partsTruncated = page.truncated
            if let next = page.nextOffset, next <= offset {
                partsNext = nil
                partsError = "Invalid MIME page from the server."
            } else {
                partsNext = page.nextOffset
            }
            partsLoaded = true
        }
    }

    @MainActor private func loadOptions() async {
        await perform {
            options = try await server.unsubscribeOptions(messageID)
            optionsLoaded = true
        }
    }

    @MainActor private func perform(_ action: () async throws -> Void) async {
        busy = true
        error = nil
        defer { busy = false }
        do { try await action() } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure); return }
            self.error = error.localizedDescription
        }
    }
}

/// The one-line recipient summary under a message header: "to you, Camille +1".
enum RecipientSummary {
    /// The bare lowercase address of "Name <a@b>" or "a@b".
    static func bareAddress(_ recipient: String) -> String {
        let trimmed = recipient.trimmingCharacters(in: .whitespaces)
        if let open = trimmed.firstIndex(of: "<"), let close = trimmed.lastIndex(of: ">"), open < close {
            return trimmed[trimmed.index(after: open)..<close].trimmingCharacters(in: .whitespaces).lowercased()
        }
        return trimmed.lowercased()
    }

    /// Names the reader's own identities as "you" (listed first), then up to `limit - 1` other
    /// names, and counts the rest as "+N". `me` holds lowercase addresses.
    static func text(to: [String], cc: [String], me: Set<String>, limit: Int = 2) -> String {
        let all = to + cc
        guard !all.isEmpty else { return "" }
        let mine = all.contains { me.contains(bareAddress($0)) }
        let others = all.filter { !me.contains(bareAddress($0)) }.map(MailStyle.displayName)
        var names: [String] = mine ? ["you"] : []
        names += others.prefix(max(limit - names.count, 0))
        let rest = all.count - (mine ? all.filter { me.contains(bareAddress($0)) }.count : 0) - (names.count - (mine ? 1 : 0))
        var line = "to " + names.joined(separator: ", ")
        if rest > 0 { line += " +\(rest)" }
        return line
    }
}
