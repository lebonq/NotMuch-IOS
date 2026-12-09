import SwiftUI

enum MailAction: String, CaseIterable {
    case markRead = "mark_read"
    case markUnread = "mark_unread"
    case star, unstar, archive, junk, trash

    var title: String {
        switch self {
        case .markRead: "Mark read"
        case .markUnread: "Mark unread"
        case .star: "Star"
        case .unstar: "Remove star"
        case .archive: "Archive"
        case .junk: "Mark as junk"
        case .trash: "Move to Trash"
        }
    }

    var symbol: String {
        switch self {
        case .markRead: "envelope.open"
        case .markUnread: "envelope.badge"
        case .star, .unstar: "star"
        case .archive: "archivebox"
        case .junk: "exclamationmark.octagon"
        case .trash: "trash"
        }
    }
}

struct MessageMutation: Encodable {
    let ids: [String]
    let account: String?
    let q: String
    let expectedRevision: String
    var add: [String]? = nil
    var remove: [String]? = nil
}

struct MutationResult: Decodable {
    struct Update: Decodable {
        let id: String
        let errors: [String]
    }

    let updates: [Update]
    let undoToken: String?

    func issue(expected: [String]?) -> String? {
        let errors = updates.flatMap(\.errors)
        if !errors.isEmpty { return errors.joined(separator: "\n") }
        if let expected, Set(updates.map(\.id)) != Set(expected) {
            return "Some selected messages were no longer available. Review the refreshed list."
        }
        return nil
    }
}

extension MailServer {
    static func json<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(value)
    }

    static func operationHeaders(_ id: String) -> [String: String] {
        ["Idempotency-Key": id, "X-Durable-Operation": "true"]
    }

    func mutate(_ path: [String], body: Data? = nil, durable: Bool) async throws -> MutationResult {
        let id = UUID().uuidString.lowercased()
        do {
            let (data, _) = try await request(
                path, method: "POST", body: body, headers: durable ? Self.operationHeaders(id) : [:]
            )
            return try Self.decode(MutationResult.self, from: data)
        } catch let failure as MailError where failure.expired || (failure.status.map { $0 < 500 } ?? false) {
            throw failure
        } catch where OfflineJournal.isUnsent(error) {
            // Never reached the server: the caller may keep the change for later.
            throw error
        } catch {
            if durable {
                let operation: OperationStatus? = try? await get(["operations", id])
                if let operation {
                    throw MailError("Mail update status: \(operation.state). \(operation.error ?? "Review the refreshed messages before trying again.") Reference \(id).")
                }
                throw MailError("The mail update could not be confirmed. Refresh and review the messages before retrying. Reference \(id).")
            }
            throw error
        }
    }
}

struct OperationStatus: Decodable {
    let state: String
    let error: String?
}

struct LabelChangesView: View {
    let labels: [String]
    var tagColors: [String: String] = [:]
    /// Tags of each selected message. Empty when the caller does not know them: every label then
    /// starts off and a tap cycles add, remove, unchanged.
    var selectedTags: [Set<String>] = []
    let onApply: ([String], [String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var edit: BatchLabelEdit
    @State private var newLabel = ""
    @State private var query = ""

    init(
        labels: [String], tagColors: [String: String] = [:], selectedTags: [Set<String>] = [],
        onApply: @escaping ([String], [String]) -> Void
    ) {
        self.labels = labels
        self.tagColors = tagColors
        self.selectedTags = selectedTags
        self.onApply = onApply
        _edit = State(initialValue: BatchLabelEdit(selection: selectedTags))
    }

    private var trimmed: String { newLabel.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var pendingCount: Int {
        edit.changeCount + (trimmed.isEmpty || edit.add.contains(trimmed) ? 0 : 1)
    }

    private func dot(_ name: String) -> Color {
        MailStyle.color(hex: TagBadge(name: name, override: tagColors[name]).resolvedColor)
    }

    var body: some View {
        NavigationStack {
            List {
                let shown = LabelCatalog.filter(labels, query: query)
                Section {
                    ForEach(shown, id: \.self) { label in
                        TriStateCheckRow(name: label, dot: dot(label), state: edit.state(label)) {
                            edit.tap(label)
                        }
                        .listRowBackground(Color.nmPanel)
                        .listRowInsets(EdgeInsets())
                    }
                    TextField("New label", text: $newLabel)
                        .font(.system(size: 15))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .nmListField()
                } header: {
                    SectionHeader("Labels")
                }
            }
            .listStyle(.plain)
            .environment(\.defaultMinListHeaderHeight, 0)
            .nmScreenBackground()
            .navigationTitle("Labels")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search labels")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(pendingCount == 0 ? "Apply" : "Apply · \(pendingCount)") {
                        var add = edit.add
                        if !trimmed.isEmpty { add.append(trimmed) }
                        let remove = edit.remove.filter { $0 != trimmed }
                        onApply(Array(Set(add)).sorted(), remove)
                        dismiss()
                    }
                    .disabled(pendingCount == 0)
                }
            }
        }
    }
}
