import SwiftUI

/// Pure label-edit logic: which labels to add and remove to turn `initial` into `current`.
/// `partial` names labels that start on only some of the messages (whole-conversation scope):
/// they read as mixed until tapped, and the first tap puts them on every message.
struct LabelEdit: Equatable {
    let initial: Set<String>
    let partial: Set<String>
    private(set) var current: Set<String>
    private var forced: Set<String> = []

    init(initial: Set<String>, partial: Set<String> = []) {
        self.initial = initial
        self.partial = partial.intersection(initial)
        self.current = initial
    }

    func isOn(_ name: String) -> Bool { current.contains(name) }

    func state(_ name: String) -> TriState {
        guard current.contains(name) else { return .off }
        return partial.contains(name) && !forced.contains(name) ? .mixed : .on
    }

    mutating func toggle(_ name: String) {
        if partial.contains(name) {
            if current.contains(name), !forced.contains(name) {
                forced.insert(name)
            } else if forced.contains(name) {
                forced.remove(name)
                current.remove(name)
            } else {
                current.insert(name)
            }
            return
        }
        if current.contains(name) { current.remove(name) } else { current.insert(name) }
    }

    /// Takes a label off every message, as the removable chips do.
    mutating func remove(label name: String) {
        current.remove(name)
        forced.remove(name)
    }

    var add: [String] { current.subtracting(initial).union(forced).sorted() }
    var remove: [String] { initial.subtracting(current).sorted() }
    var changeCount: Int { add.count + remove.count }
}

/// Pending changes for the batch label sheet, where each label starts off, on or mixed across the
/// selected messages. When the selection's tags are unknown every label starts off and a tap
/// cycles add, remove, unchanged so removal stays possible.
struct BatchLabelEdit: Equatable {
    let selection: [Set<String>]
    private(set) var target: [String: TriState] = [:]

    init(selection: [Set<String>] = []) { self.selection = selection }

    private var known: Bool { !selection.isEmpty }

    func initial(_ name: String) -> TriState { TriState.compute(tag: name, in: selection) }
    func state(_ name: String) -> TriState { target[name] ?? initial(name) }

    mutating func tap(_ name: String) {
        let next: TriState
        if known {
            next = state(name).toggled
        } else {
            switch state(name) {
            case .off: next = .on
            case .on: next = .mixed
            case .mixed: next = .off
            }
        }
        if next == initial(name) { target[name] = nil } else { target[name] = next }
    }

    var add: [String] {
        target.filter { $0.value == .on && initial($0.key) != .on }.map(\.key).sorted()
    }
    var remove: [String] {
        target.filter { known ? $0.value == .off : $0.value == .mixed }.map(\.key).sorted()
    }
    var changeCount: Int { add.count + remove.count }
}

/// Sheet for editing the labels of one message or of the whole conversation. Every tag,
/// inbox included, is an ordinary label here; labels already applied are listed first.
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
        _edit = State(initialValue: LabelEdit(initial: Set(messageTags)))
    }

    private func makeEdit(whole: Bool) -> LabelEdit {
        guard whole else { return LabelEdit(initial: Set(messageTags)) }
        let union = Set(conversationTags.flatMap { $0 })
        let partial = union.filter { name in conversationTags.contains { !$0.contains(name) } }
        return LabelEdit(initial: union, partial: Set(partial))
    }

    private var initialSet: Set<String> { edit.initial }

    private var allNames: Set<String> {
        initialSet.union(knownLabels).union(created)
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    private func matches(_ name: String) -> Bool {
        trimmedQuery.isEmpty || name.localizedCaseInsensitiveContains(trimmedQuery)
    }

    private var applied: [String] { edit.initial.filter(matches).sorted() }
    private var other: [String] { allNames.subtracting(edit.initial).filter(matches).sorted() }

    private var canCreate: Bool {
        !trimmedQuery.isEmpty
            && !allNames.contains(trimmedQuery)
    }

    private func count(_ name: String) -> Int? {
        guard wholeConversation else { return nil }
        return conversationTags.filter { $0.contains(name) }.count
    }

    private var currentLabels: [String] { edit.current.sorted() }

    private func dot(_ name: String) -> Color {
        MailStyle.color(hex: TagBadge(name: name, override: tagColors[name]).resolvedColor)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Cancel") { dismiss() }
                    .foregroundStyle(Color.nmMuted)
                    .frame(minWidth: 60, minHeight: 44, alignment: .leading)
                Spacer()
                Text("Labels")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.nmText)
                Spacer()
                Button(applyTitle) {
                    onApply(wholeConversation, edit.add, edit.remove)
                    dismiss()
                }
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(edit.changeCount > 0 ? Color.accentColor : Color.nmFaint)
                .disabled(edit.changeCount == 0)
                .frame(minWidth: 60, minHeight: 44, alignment: .trailing)
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            Picker("Scope", selection: $wholeConversation) {
                Text("This message").tag(false)
                Text("Whole conversation (\(conversationTags.count))").tag(true)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .onChange(of: wholeConversation) { _, _ in
                edit = makeEdit(whole: wholeConversation)
            }
            TextField("Search or create a label", text: $query)
                .font(.system(size: 15))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .nmField()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            if !currentLabels.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(currentLabels, id: \.self) { name in
                            Button { edit.remove(label: name) } label: {
                                HStack(spacing: 4) {
                                    TagBadge(name: name, override: tagColors[name])
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(Color.nmMuted)
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(name)")
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }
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
                                Text("Create new label “\(trimmedQuery)”").foregroundStyle(Color.nmText)
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if !applied.isEmpty {
                        SectionHeader("Applied")
                        ForEach(applied, id: \.self) { row($0) }
                    }
                    if !other.isEmpty {
                        if trimmedQuery.isEmpty {
                            SectionHeader("Other")
                        } else {
                            matchingHeader
                        }
                        ForEach(other, id: \.self) { row($0) }
                    }
                }
            }
        }
        .background(Color.nmBackground)
    }

    /// "Matching labels" with the typed text in bold, so searching reads differently from creating.
    private var matchingHeader: some View {
        (Text("Matching labels · ").foregroundStyle(Color.nmMuted)
            + Text(trimmedQuery).bold().foregroundStyle(Color.nmText))
            .font(.system(size: 12))
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 4)
    }

    private var applyTitle: String {
        let n = edit.changeCount
        return n == 0 ? "Apply" : "Apply · \(n)"
    }

    private func row(_ name: String) -> some View {
        HStack(spacing: 0) {
            TriStateCheckRow(name: name, dot: dot(name), state: edit.state(name)) { edit.toggle(name) }
            if let n = count(name) {
                Text("\(n)")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.nmMuted)
                    .padding(.trailing, 14)
            }
        }
    }
}
