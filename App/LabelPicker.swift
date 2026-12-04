import SwiftUI

/// Pure label-edit logic: which labels to add and remove to turn `initial` into `current`.
struct LabelEdit: Equatable {
    let initial: Set<String>
    private(set) var current: Set<String>

    init(initial: Set<String>) {
        self.initial = initial
        self.current = initial
    }

    func isOn(_ name: String) -> Bool { current.contains(name) }

    mutating func toggle(_ name: String) {
        if current.contains(name) { current.remove(name) } else { current.insert(name) }
    }

    var add: [String] { current.subtracting(initial).sorted() }
    var remove: [String] { initial.subtracting(current).sorted() }
    var changeCount: Int { add.count + remove.count }
}

/// Sheet for editing the labels of one message or of the whole conversation.
struct LabelPicker: View {
    let messageTags: [String]
    let conversationTags: [[String]]
    let knownLabels: [String]
    let tagColors: [String: String]
    /// (whole conversation, labels to add, labels to remove)
    let onApply: (Bool, [String], [String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var wholeConversation = false
    @State private var edit: LabelEdit
    @State private var query = ""
    @State private var created: Set<String> = []

    init(
        messageTags: [String], conversationTags: [[String]], knownLabels: [String],
        tagColors: [String: String], onApply: @escaping (Bool, [String], [String]) -> Void
    ) {
        self.messageTags = messageTags
        self.conversationTags = conversationTags
        self.knownLabels = knownLabels
        self.tagColors = tagColors
        self.onApply = onApply
        _edit = State(initialValue: LabelEdit(initial: Set(MailStyle.userTags(messageTags))))
    }

    private var initialSet: Set<String> {
        if wholeConversation { return Set(conversationTags.flatMap { MailStyle.userTags($0) }) }
        return Set(MailStyle.userTags(messageTags))
    }

    private var allNames: Set<String> {
        initialSet.union(knownLabels.filter { !MailStyle.systemTags.contains($0) }).union(created)
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    private func matches(_ name: String) -> Bool {
        trimmedQuery.isEmpty || name.localizedCaseInsensitiveContains(trimmedQuery)
    }

    private var applied: [String] { edit.initial.filter(matches).sorted() }
    private var other: [String] { allNames.subtracting(edit.initial).filter(matches).sorted() }

    private var canCreate: Bool {
        !trimmedQuery.isEmpty
            && !MailStyle.systemTags.contains(trimmedQuery)
            && !allNames.contains(trimmedQuery)
    }

    private var systemPresent: [String] {
        let all = conversationTags.flatMap { $0 } + messageTags
        return Array(Set(all).intersection(MailStyle.systemTags)).sorted()
    }

    private func count(_ name: String) -> Int? {
        guard wholeConversation else { return nil }
        return conversationTags.filter { $0.contains(name) }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Labels")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.nmText)
                .padding(.top, 16)
            Picker("Scope", selection: $wholeConversation) {
                Text("This message").tag(false)
                Text("Whole conversation (\(conversationTags.count))").tag(true)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .onChange(of: wholeConversation) { _, _ in
                edit = LabelEdit(initial: initialSet)
            }
            TextField("Find or create a label", text: $query)
                .font(.system(size: 15, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(10)
                .background(Color.nmPanel, in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if canCreate {
                        Button {
                            created.insert(trimmedQuery)
                            edit.toggle(trimmedQuery)
                            query = ""
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "plus.circle").foregroundStyle(Color.accentColor)
                                Text("Create “\(trimmedQuery)”").foregroundStyle(Color.nmText)
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if !applied.isEmpty {
                        SectionHeader("Applied")
                        ForEach(applied, id: \.self) { row($0) }
                    }
                    if !other.isEmpty {
                        SectionHeader("Other")
                        ForEach(other, id: \.self) { row($0) }
                    }
                    if !systemPresent.isEmpty {
                        Text("System: " + systemPresent.joined(separator: " · "))
                            .font(.footnote)
                            .foregroundStyle(Color.nmMuted)
                            .padding(.horizontal, 14)
                            .padding(.top, 12)
                    }
                }
            }
            Divider()
            HStack(spacing: 12) {
                Button("Cancel") { dismiss() }
                    .frame(maxWidth: .infinity, minHeight: 44)
                Button(applyTitle) {
                    onApply(wholeConversation, edit.add, edit.remove)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(edit.changeCount == 0)
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(Color.nmBackground)
    }

    private var applyTitle: String {
        let n = edit.changeCount
        return n == 0 ? "Apply" : "Apply \(n) \(n == 1 ? "change" : "changes")"
    }

    private func row(_ name: String) -> some View {
        Button {
            edit.toggle(name)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: edit.isOn(name) ? "checkmark.square.fill" : "square")
                    .font(.system(size: 20))
                    .foregroundStyle(edit.isOn(name) ? Color.accentColor : Color.nmFaint)
                TagBadge(name: name, override: tagColors[name])
                Spacer()
                if let n = count(name) {
                    Text("\(n)")
                        .font(.system(size: 13))
                        .foregroundStyle(Color.nmMuted)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityValue(edit.isOn(name) ? "Selected" : "Not selected")
    }
}
