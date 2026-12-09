import CryptoKit
import SwiftUI

// MARK: Contracts

struct PhysicalCopy: Decodable, Identifiable, Hashable {
    let copyId: String
    let messageId: String
    let size: Int
    let label: String
    var id: String { copyId }
}

struct MailFolder: Decodable, Identifiable, Hashable {
    let id: String
    let label: String
}

struct CopyReference: Codable, Hashable {
    let messageId: String
    let copyId: String
}

/// The exact physical move the user reviewed. Never contains a server path.
struct MoveRequest: Codable, Equatable {
    let copies: [CopyReference]
    let kind: String
    let destinationId: String
    let expectedRevision: String

    init(copies: [CopyReference], destinationID: String, revision: String) {
        self.copies = copies
        kind = "move"
        destinationId = destinationID
        expectedRevision = revision
    }
}

struct MovePreview: Decodable {
    let token: String
    let expiresInSeconds: Int
    let irreversible: Bool
}

private struct MoveApply: Encodable {
    let token: String
    let confirm = true
    let acknowledgeExpunge = false
    let operation: MoveRequest
}

struct FileOperation: Decodable {
    struct Item: Decodable, Hashable {
        let copyId: String
        let messageId: String
        let state: String
        let error: String?
    }

    struct Outcome: Decodable {
        let items: [Item]?
        let totalItems: Int?
        let nextOffset: Int?
    }

    let id: String
    let kind: String
    let state: String
    let result: Outcome?
    let error: String?

    var pending: Bool { ["accepted", "running"].contains(state) }

    /// A reminder clears automatically only when the operation succeeded and every
    /// selected copy, and nothing else, reports `done` without an error.
    func provesCompletion(of request: MoveRequest, items: [Item]) -> Bool {
        guard state == "succeeded", items.count == request.copies.count else { return false }
        let selected = Set(request.copies)
        let reported = Set(items.map { CopyReference(messageId: $0.messageId, copyId: $0.copyId) })
        return reported == selected && items.allSatisfy { $0.state == "done" && $0.error == nil }
    }
}

/// A physical operation accepted by this device, kept until its outcome is reviewed.
struct FileOperationReceipt: Codable, Identifiable {
    let id: String
    let request: MoveRequest
    let destinationLabel: String
    let createdAt: Date
}

/// Receipts stored per server and login, persisted before the request is sent.
struct FileOperationReview {
    private let key: String

    init(origin: URL, login: String) {
        let identity = Data((origin.absoluteString + "\n" + login).utf8)
        key = "file-operation-review." + SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
    }

    func receipts() -> [FileOperationReceipt] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([FileOperationReceipt].self, from: data)) ?? []
    }

    func add(_ receipt: FileOperationReceipt) throws {
        try store(receipts() + [receipt])
    }

    func remove(_ id: String) {
        try? store(receipts().filter { $0.id != id })
    }

    private func store(_ receipts: [FileOperationReceipt]) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(receipts), forKey: key)
    }
}

extension MailServer {
    func fileOperationReview() async throws -> FileOperationReview {
        struct Session: Decodable { let login: String }
        let session: Session = try await get(["session"])
        return FileOperationReview(origin: origin, login: session.login)
    }

    func copies(of messageID: String) async throws -> (copies: [PhysicalCopy], revision: String) {
        struct Copies: Decodable { let copies: [PhysicalCopy] }
        let (data, response) = try await request(["messages", messageID, "copies"])
        guard let revision = response.value(forHTTPHeaderField: "X-Db-Revision"), !revision.isEmpty else {
            throw MailError("The server did not return a mail revision. Reload and try again.")
        }
        return (try Self.decode(Copies.self, from: data).copies, revision)
    }

    func mailFolders() async throws -> [MailFolder] {
        struct Page: Decodable { let folders: [MailFolder]; let nextOffset: Int? }
        var folders: [MailFolder] = []
        var offset = 0
        for _ in 0..<100 {
            let (data, _) = try await request(["mail-folders"], query: [
                .init(name: "limit", value: "100"), .init(name: "offset", value: String(offset))
            ])
            let page = try Self.decode(Page.self, from: data)
            folders += page.folders
            guard let next = page.nextOffset else { return folders }
            guard next > offset else { throw MailError("Invalid mail folder page.") }
            offset = next
        }
        throw MailError("Too many mail folders to list.")
    }

    /// The configuration version (`ETag` of the management resource) for `If-Match`.
    func configurationVersion() async throws -> String {
        let (_, response) = try await request(["rules"])
        guard let version = response.value(forHTTPHeaderField: "ETag"), !version.isEmpty else {
            throw MailError("The server configuration version is missing. Reload and try again.")
        }
        return version
    }

    func previewMove(_ move: MoveRequest, configuration: String) async throws -> MovePreview {
        let (data, _) = try await request(
            ["file-operations", "preview"], method: "POST", body: Self.json(move), headers: ["If-Match": configuration]
        )
        return try Self.decode(MovePreview.self, from: data)
    }

    /// Persists the receipt, sends the move once, and returns the operation if the
    /// response arrived. A lost response leaves the receipt for review: never resend.
    func applyMove(
        _ move: MoveRequest, preview: MovePreview, configuration: String, destinationLabel: String
    ) async throws -> FileOperationReceipt {
        let review = try await fileOperationReview()
        let receipt = FileOperationReceipt(
            id: UUID().uuidString.lowercased(), request: move, destinationLabel: destinationLabel, createdAt: Date()
        )
        try review.add(receipt)
        do {
            _ = try await request(
                ["file-operations"], method: "POST",
                body: Self.json(MoveApply(token: preview.token, operation: move)),
                headers: ["If-Match": configuration, "Idempotency-Key": receipt.id]
            )
        } catch let failure as MailError where failure.status.map({ (400..<500).contains($0) }) == true && failure.status != 409 {
            // The server refused before accepting; nothing was moved.
            review.remove(receipt.id)
            throw failure
        } catch let failure as MailError where failure.isConflict {
            // A conflict (such as a stale preview) is safe to forget only when the server
            // holds no operation under this key; otherwise the outcome needs review.
            do {
                _ = try await request(["operations", receipt.id])
            } catch let lookup as MailError where lookup.status == 404 {
                review.remove(receipt.id)
            } catch {}
            throw failure
        }
        return receipt
    }

    /// Reads the operation and every result page, waiting while it runs (bounded).
    func fileOperationOutcome(_ id: String, polls: Int = 60) async throws -> (FileOperation, [FileOperation.Item]) {
        for poll in 0..<polls {
            if poll > 0 { try await Task.sleep(for: .seconds(1)) }
            let first = try await operationPage(id, offset: 0)
            if first.pending { continue }
            var items = first.result?.items ?? []
            var next = first.result?.nextOffset
            while let offset = next {
                let page = try await operationPage(id, offset: offset)
                items += page.result?.items ?? []
                guard let following = page.result?.nextOffset, following > offset else { break }
                next = following
            }
            return (first, items)
        }
        throw MailError("The move is still running. Review it later in Settings.")
    }

    private func operationPage(_ id: String, offset: Int) async throws -> FileOperation {
        let (data, _) = try await request(["operations", id], query: [
            .init(name: "offset", value: String(offset)), .init(name: "limit", value: "100")
        ])
        return try Self.decode(FileOperation.self, from: data)
    }
}

// MARK: Move flow

/// A folder label split into an account caption and folder name ("Personal/Projects" becomes
/// account "Personal", name "Projects"). Labels without a separator have no account.
struct FolderLabel: Equatable {
    let account: String?
    let name: String

    init(_ label: String) {
        let parts = label.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count == 2 {
            account = parts[0]
            name = parts[1]
        } else {
            account = nil
            name = label
        }
    }

    /// "Personal / Projects", for confirmations.
    var display: String { account.map { "\($0) / \(name)" } ?? name }
}

/// Moves physical copies of one message. Copies start unchecked; any change to the
/// copies or destination discards the preview, and only a reviewed preview can be applied.
struct MoveMailView: View {
    let server: MailServer
    let messageID: String
    let subject: String
    let onSessionExpired: (MailError) -> Void
    let onFinished: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var copies: [PhysicalCopy] = []
    @State private var revision: String?
    @State private var folders: [MailFolder] = []
    @State private var configuration: String?
    @State private var checked: Set<String> = []
    @State private var destination: MailFolder?
    @State private var folderFilter = ""
    @State private var preview: MovePreview?
    @State private var previewedAt: Date?
    @State private var confirm = false
    @State private var busy = false
    @State private var error: String?
    @State private var outcome: (FileOperation, [FileOperation.Item])?
    @State private var receipt: FileOperationReceipt?

    var body: some View {
        NavigationStack {
            Form {
                if let error { Text(error).foregroundStyle(.red) }
                if let outcome { outcomeSection(outcome.0, items: outcome.1) }
                else if let receipt { Section("Move sent") { Text("Waiting for the server. Reference \(receipt.id).") } }
                else { selectionSections }
            }
            .listSectionSpacing(.compact)
            .environment(\.defaultMinListHeaderHeight, 0)
            .nmScreenBackground()
            .navigationTitle("Move to folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(outcome == nil && receipt == nil ? "Cancel" : "Done") {
                        if receipt != nil { onFinished() }
                        dismiss()
                    }
                }
                if outcome == nil, receipt == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Review") { Task { await makePreview() } }
                            .disabled(busy || checked.isEmpty || destination == nil)
                    }
                }
            }
            .bottomConfirmSheet(
                isPresented: $confirm,
                title: "Move \(checked.count) \(checked.count == 1 ? "copy" : "copies")?",
                primaryTitle: "Move \(checked.count) \(checked.count == 1 ? "copy" : "copies")",
                onConfirm: { Task { await apply() } }
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(copies.filter { checked.contains($0.id) }) { copy in
                        Text("\(FolderLabel(copy.label).display) \u{2192} \(FolderLabel(destination?.label ?? "?").display)")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color.nmText)
                    }
                }
            }
            .disabled(busy)
            .overlay { if busy { ProgressView() } }
            .task { await load() }
            .interactiveDismissDisabled(busy || (receipt != nil && outcome == nil))
        }
    }

    @ViewBuilder private var selectionSections: some View {
        Section {
            Text(subject.isEmpty ? "(No subject)" : subject).font(.system(size: 15, weight: .semibold))
                .listRowBackground(Color.nmPanel)
            ForEach(copies) { copy in
                let isChecked = checked.contains(copy.id)
                Button {
                    if isChecked { checked.remove(copy.id) } else { checked.insert(copy.id) }
                    preview = nil
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 22))
                            .foregroundStyle(isChecked ? Color.accentColor : Color.nmFaint)
                        folderText(copy.label, detail: copy.size.formatted(.byteCount(style: .file)))
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isChecked ? .isSelected : [])
                .listRowBackground(Color.nmPanel)
            }
        } header: {
            SectionHeader("Copies to move").listRowInsets(EdgeInsets())
        } footer: {
            Text("Labels and other copies stay unchanged. Choose each copy explicitly.")
                .font(.system(size: 12)).foregroundStyle(Color.nmMuted)
        }
        Section {
            TextField("Filter folders", text: $folderFilter)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(.system(size: 14))
                .nmListField()
            ForEach(filteredFolders) { folder in
                Button {
                    destination = folder
                    preview = nil
                } label: {
                    HStack(spacing: 12) {
                        folderText(folder.label, detail: nil)
                        Spacer()
                        if destination == folder {
                            Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(destination == folder ? .isSelected : [])
                .listRowBackground(Color.nmPanel)
            }
        } header: {
            SectionHeader("Destination").listRowInsets(EdgeInsets())
        }
        if let preview {
            Section("Reviewed move") {
                Text(confirmationText)
                Button("Move \(checked.count) \(checked.count == 1 ? "copy" : "copies")", role: .destructive) {
                    confirm = true
                }
                .disabled(preview.irreversible || expired)
                if expired { Text("This review expired. Review again.").foregroundStyle(.secondary) }
                if preview.irreversible { Text("The server marked this move irreversible; it is not offered here.").foregroundStyle(.red) }
            }
        }
    }

    /// 12pt account caption above a 16pt folder name; `detail` (a size) follows when given.
    private func folderText(_ label: String, detail: String?) -> some View {
        let parts = FolderLabel(label)
        return VStack(alignment: .leading, spacing: 1) {
            if let account = parts.account {
                Text(account).font(.system(size: 12)).foregroundStyle(Color.nmMuted)
            }
            Text(parts.name).font(.system(size: 16)).foregroundStyle(Color.nmText)
            if let detail {
                Text(detail).font(.system(size: 12)).foregroundStyle(Color.nmSecondary)
            }
        }
    }

    private var filteredFolders: [MailFolder] {
        let filter = folderFilter.trimmingCharacters(in: .whitespaces)
        return filter.isEmpty ? folders : folders.filter { $0.label.localizedCaseInsensitiveContains(filter) }
    }

    private var expired: Bool {
        guard let preview, let previewedAt else { return true }
        return Date().timeIntervalSince(previewedAt) >= Double(preview.expiresInSeconds)
    }

    private var confirmationText: String {
        let labels = copies.filter { checked.contains($0.id) }.map(\.label)
        return "Move \(labels.joined(separator: ", ")) to \(destination?.label ?? "?")."
    }

    private var request: MoveRequest? {
        guard let revision, let destination, !checked.isEmpty else { return nil }
        let selected = copies.filter { checked.contains($0.id) }
            .map { CopyReference(messageId: $0.messageId, copyId: $0.copyId) }
        return MoveRequest(copies: selected, destinationID: destination.id, revision: revision)
    }

    @ViewBuilder private func outcomeSection(_ operation: FileOperation, items: [FileOperation.Item]) -> some View {
        Section("Result: \(operation.state.replacingOccurrences(of: "_", with: " "))") {
            if let failure = operation.error { Text(failure).foregroundStyle(.red) }
            ForEach(items, id: \.self) { item in
                VStack(alignment: .leading) {
                    Text(copies.first { $0.copyId == item.copyId }?.label ?? item.copyId)
                    Text(item.state).font(.caption).foregroundStyle(item.state == "done" ? Color.secondary : Color.red)
                    if let failure = item.error { Text(failure).font(.caption).foregroundStyle(.red) }
                }
            }
            if let receipt, !operation.provesCompletion(of: receipt.request, items: items) {
                Text("Review the copies before moving them again. This move stays listed in Settings until you mark it reviewed.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @MainActor private func load() async {
        await perform {
            async let found = server.copies(of: messageID)
            async let list = server.mailFolders()
            async let version = server.configurationVersion()
            let (copyList, stamp) = try await found
            copies = copyList
            revision = stamp
            folders = try await list
            configuration = try await version
        }
    }

    @MainActor private func makePreview() async {
        await perform {
            guard let request, let configuration else { return }
            preview = try await server.previewMove(request, configuration: configuration)
            previewedAt = Date()
        }
    }

    @MainActor private func apply() async {
        await perform {
            guard let request, let preview, let configuration, let destination, !expired else {
                throw MailError("Preview the move again before confirming.")
            }
            let sent = try await server.applyMove(request, preview: preview, configuration: configuration, destinationLabel: destination.label)
            receipt = sent
            let result = try await server.fileOperationOutcome(sent.id)
            outcome = result
            if result.0.provesCompletion(of: request, items: result.1) {
                try await server.fileOperationReview().remove(sent.id)
            }
            onFinished()
        }
    }

    @MainActor private func perform(_ action: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { try await action() } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure); return }
            if Draft.conflict(error) == nil, (error as? MailError)?.isConflict == true {
                preview = nil
            }
            self.error = error.localizedDescription
        }
    }
}

/// Moves accepted by this device whose outcome still needs review.
struct FileOperationReviewView: View {
    let server: MailServer
    let onSessionExpired: (MailError) -> Void

    @State private var receipts: [FileOperationReceipt] = []
    @State private var outcomes: [String: (FileOperation, [FileOperation.Item])] = [:]
    @State private var error: String?

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            if receipts.isEmpty {
                NMStateCard(
                    systemImage: "checkmark.circle", title: "No moves to review",
                    message: "Moves sent from this device appear here until you mark them reviewed.", actions: []
                )
                .listRowBackground(Color.clear)
            }
            ForEach(receipts) { receipt in
                Section("To \(receipt.destinationLabel)") {
                    Text("\(receipt.request.copies.count) copies · \(receipt.createdAt.formatted(date: .abbreviated, time: .shortened))")
                    if let found = outcomes[receipt.id] {
                        Text("State: \(found.0.state)")
                        ForEach(found.1, id: \.self) { item in
                            Text("\(item.copyId): \(item.state)\(item.error.map { " — \($0)" } ?? "")").font(.caption)
                        }
                    }
                    Button("Check status") { Task { await check(receipt) } }
                    Button("Mark reviewed", role: .destructive) { Task { await clear(receipt) } }
                        .disabled(outcomes[receipt.id] == nil || outcomes[receipt.id]?.0.pending == true)
                }
            }
        }
        .listSectionSpacing(.compact)
        .environment(\.defaultMinListHeaderHeight, 0)
        .nmScreenBackground()
        .navigationTitle("Moves to review")
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() }
    }

    @MainActor private func reload() async {
        do { receipts = try await server.fileOperationReview().receipts() } catch { present(error) }
    }

    @MainActor private func check(_ receipt: FileOperationReceipt) async {
        error = nil
        do { outcomes[receipt.id] = try await server.fileOperationOutcome(receipt.id, polls: 1) }
        catch let failure as MailError where failure.status == 404 {
            error = "The server has no record of this move: it was not received. Check the copies before moving again."
        } catch { present(error) }
    }

    /// Clearing a reviewed reminder has no server side effect.
    @MainActor private func clear(_ receipt: FileOperationReceipt) async {
        do {
            try await server.fileOperationReview().remove(receipt.id)
            await reload()
        } catch { present(error) }
    }

    @MainActor private func present(_ failure: Error) {
        if let mailError = failure as? MailError, mailError.expired { onSessionExpired(mailError) }
        else { error = failure.localizedDescription }
    }
}
