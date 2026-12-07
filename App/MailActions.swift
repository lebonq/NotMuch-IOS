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
    private enum Change: String, CaseIterable {
        case keep = "Keep", add = "Add", remove = "Remove"
    }

    let labels: [String]
    var tagColors: [String: String] = [:]
    let onApply: ([String], [String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var changes: [String: Change] = [:]
    @State private var newLabel = ""

    private func changeRow(_ label: String) -> some View {
        let current = changes[label, default: .keep]
        return HStack(spacing: 8) {
            TagBadge(name: label, override: tagColors[label])
            Spacer(minLength: 8)
            Picker(label, selection: Binding(
                get: { changes[label, default: .keep] },
                set: { changes[label] = $0 }
            )) {
                ForEach(Change.allCases, id: \.self) { change in
                    Text(change.rawValue).tag(change)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 180)
            .accessibilityLabel(label)
            .accessibilityValue(current.rawValue)
        }
        .listRowBackground(Color.nmPanel)
        .listRowInsets(EdgeInsets(top: 4, leading: 14, bottom: 4, trailing: 14))
    }

    var body: some View {
        NavigationStack {
            List {
                let userLabels = labels.filter { !MailStyle.systemTags.contains($0) }
                let systemLabels = labels.filter { MailStyle.systemTags.contains($0) }
                Section {
                    ForEach(userLabels, id: \.self) { changeRow($0) }
                    TextField("New label", text: $newLabel)
                        .font(.system(size: 15))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .nmListField()
                } header: {
                    SectionHeader("Labels")
                }
                if !systemLabels.isEmpty {
                    Section {
                        ForEach(systemLabels, id: \.self) { changeRow($0) }
                    } header: {
                        SectionHeader("System")
                    }
                }
            }
            .listStyle(.plain)
            .environment(\.defaultMinListHeaderHeight, 0)
            .nmScreenBackground()
            .navigationTitle("Labels")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        var add = changes.filter { $0.value == .add }.map(\.key)
                        if !trimmed.isEmpty { add.append(trimmed) }
                        let remove = changes.filter { $0.value == .remove && $0.key != trimmed }.map(\.key)
                        onApply(Array(Set(add)).sorted(), remove.sorted())
                        dismiss()
                    }
                    .disabled(trimmed.isEmpty && changes.values.allSatisfy { $0 == .keep })
                }
            }
        }
    }

    private var trimmed: String { newLabel.trimmingCharacters(in: .whitespacesAndNewlines) }
}
