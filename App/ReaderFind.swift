import SwiftUI

// MARK: Find in message

/// State of the reader's find bar, shared by the bar and the message it searches.
/// The message view reports `count`; the bar steps `current` (zero-based).
@MainActor final class ReaderFind: ObservableObject {
    @Published var query = ""
    @Published var current = 0
    @Published var count = 0
    /// A scroll request for the reader column: bump `scrollRequest`, the reader scrolls to `scrollID`.
    @Published var scrollRequest = 0
    var scrollID = ""

    func step(forward: Bool) { current = TextFind.step(current: current, count: count, forward: forward) }

    func reset() {
        query = ""
        current = 0
        count = 0
    }

    func requestScroll(to id: String) {
        scrollID = id
        scrollRequest += 1
    }
}

enum TextFind {
    struct Hit: Equatable {
        let line: Int
        let location: Int
        let length: Int
    }

    /// Case- and diacritic-insensitive, non-overlapping matches, line by line (a query never
    /// spans a line break). `location` and `length` are UTF-16 offsets within the line.
    static func hits(in text: String, query: String) -> [Hit] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return [] }
        var result: [Hit] = []
        for (index, line) in text.components(separatedBy: "\n").enumerated() {
            let value = line as NSString
            var from = 0
            while from < value.length {
                let range = value.range(
                    of: needle, options: [.caseInsensitive, .diacriticInsensitive],
                    range: NSRange(location: from, length: value.length - from)
                )
                guard range.location != NSNotFound, range.length > 0 else { break }
                result.append(Hit(line: index, location: range.location, length: range.length))
                from = range.location + range.length
            }
        }
        return result
    }

    static func step(current: Int, count: Int, forward: Bool) -> Int {
        guard count > 0 else { return 0 }
        return ((current + (forward ? 1 : -1)) % count + count) % count
    }

    /// "2 of 7", or "No matches" for a non-empty query without hits.
    static func summary(current: Int, count: Int, query: String) -> String {
        if query.trimmingCharacters(in: .whitespaces).isEmpty { return "" }
        return count == 0 ? "No matches" : "\(min(max(current, 0), count - 1) + 1) of \(count)"
    }
}

/// The text of a message with every match highlighted and the current one in amber.
struct FindHighlightedText: View {
    let text: String
    let query: String
    let current: Int
    let anchorPrefix: String

    var body: some View {
        let hits = TextFind.hits(in: text, query: query)
        let lines = text.components(separatedBy: "\n")
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                Text(attributed(line, index: index, hits: hits))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id("\(anchorPrefix)\(index)")
            }
        }
        .textSelection(.enabled)
    }

    private func attributed(_ line: String, index: Int, hits: [TextFind.Hit]) -> AttributedString {
        var value = AttributedString(line.isEmpty ? " " : line)
        guard !line.isEmpty else { return value }
        for (position, hit) in hits.enumerated() where hit.line == index {
            guard let range = Range<AttributedString.Index>(NSRange(location: hit.location, length: hit.length), in: value) else { continue }
            let active = position == current
            value[range].backgroundColor = active ? Color(red: 0.95, green: 0.70, blue: 0.36) : Color.accentColor.opacity(0.28)
            if active { value[range].foregroundColor = .black }
        }
        return value
    }
}

/// Field, match count, previous/next and Done; it replaces the action bar while open.
struct FindBar: View {
    @ObservedObject var find: ReaderFind
    let onDone: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(Color.nmFaint)
                TextField("Find in message", text: $find.query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .focused($focused)
                    .onSubmit { find.step(forward: true); focused = true }
                Text(TextFind.summary(current: find.current, count: find.count, query: find.query))
                    .font(.system(size: 13).monospacedDigit())
                    .foregroundStyle(Color.nmMuted)
                    .lineLimit(1)
                    .accessibilityIdentifier("find-count")
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            Button { find.step(forward: false) } label: {
                Image(systemName: "chevron.up").frame(width: 40, height: 44).contentShape(Rectangle())
            }
            .disabled(find.count == 0)
            .accessibilityLabel("Previous match")
            Button { find.step(forward: true) } label: {
                Image(systemName: "chevron.down").frame(width: 40, height: 44).contentShape(Rectangle())
            }
            .disabled(find.count == 0)
            .accessibilityLabel("Next match")
            Button("Done", action: onDone).frame(minHeight: 44).padding(.horizontal, 6)
        }
        .foregroundStyle(Color.nmText)
        .padding(.horizontal, 10)
        .glassSurface(in: Capsule())
        .glassGroup()
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .onAppear { focused = true }
        .onChange(of: find.query) { _, _ in find.current = 0 }
    }
}

// MARK: Unread filter

enum ConversationFilter {
    /// The ids to show. "Unread" lists messages tagged `unread` and always keeps the open one.
    static func visibleIDs(_ items: [(id: String, unread: Bool)], unreadOnly: Bool, openID: String) -> [String] {
        items.filter { !unreadOnly || $0.unread || $0.id == openID }.map(\.id)
    }
}
