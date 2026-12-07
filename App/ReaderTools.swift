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

// MARK: Sheet

/// Headers, MIME structure and unsubscribe options of one message. Every section pages
/// explicitly; an unsubscribe link opens only after the user confirms it.
struct MessageDetailsView: View {
    let server: MailServer
    let messageID: String
    let hasUnsubscribe: Bool
    let onSessionExpired: (MailError) -> Void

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

    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let error { Text(error).foregroundStyle(.red) }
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
                await loadHeaders(more: false)
                await loadParts(more: false)
                if hasUnsubscribe { await loadOptions() }
            }
        }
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
