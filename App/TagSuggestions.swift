import SwiftUI

/// Pure logic for `tag:` autocomplete on the Search screen.
enum TagSuggestions {
    struct Token: Equatable {
        /// Index in the query where the token starts (before `-` / `tag:`).
        let start: String.Index
        let negated: Bool
        /// What was typed after `tag:`, unquoted.
        let prefix: String
    }

    struct Suggestion: Equatable {
        let name: String
        let count: Int
    }

    struct Result: Equatable {
        let items: [Suggestion]
        /// Number of labels matching before the cap.
        let matched: Int
        /// Total number of known labels.
        let total: Int
        var capped: Bool { matched > items.count }
    }

    static let maxRows = 20
    static let accessoryCount = 5

    /// The last whitespace-delimited (quote-aware) word of `query`, split into start, `-` and the rest.
    static func lastWord(in query: String) -> (start: String.Index, negated: Bool, rest: Substring) {
        var start = query.startIndex
        var inQuote = false
        var index = query.startIndex
        while index < query.endIndex {
            let ch = query[index]
            if ch == "\"" { inQuote.toggle() }
            else if ch.isWhitespace && !inQuote { start = query.index(after: index) }
            index = query.index(after: index)
        }
        var rest = query[start...]
        var negated = false
        if rest.hasPrefix("-") { negated = true; rest = rest.dropFirst() }
        return (start, negated, rest)
    }

    /// Strips one pair of quotes (and unescapes `""`) from a typed operator value.
    static func unquote(_ raw: Substring) -> String {
        var value = String(raw)
        if value.hasPrefix("\"") {
            value = String(value.dropFirst())
            if value.hasSuffix("\"") { value = String(value.dropLast()) }
            value = value.replacingOccurrences(of: "\"\"", with: "\"")
        }
        return value
    }

    /// The `tag:<prefix>` or `-tag:<prefix>` token being typed at the end of `query`, if any.
    static func activeToken(in query: String) -> Token? {
        let word = lastWord(in: query)
        guard word.rest.lowercased().hasPrefix("tag:") else { return nil }
        return Token(start: word.start, negated: word.negated, prefix: unquote(word.rest.dropFirst(4)))
    }

    /// Case-insensitive contains, most used first; ties: prefix matches, then name.
    static func rank(names: [String], counts: [String: Int], prefix: String) -> Result {
        let needle = prefix.lowercased()
        let all = Set(names)
        let matches = all.filter { needle.isEmpty || $0.lowercased().contains(needle) }
        func starts(_ name: String) -> Bool { needle.isEmpty || name.lowercased().hasPrefix(needle) }
        let sorted = matches.sorted { a, b in
            let ca = counts[a] ?? 0, cb = counts[b] ?? 0
            if ca != cb { return ca > cb }
            let pa = starts(a), pb = starts(b)
            if pa != pb { return pa }
            return a < b
        }
        let items = sorted.prefix(maxRows).map { Suggestion(name: $0, count: counts[$0] ?? 0) }
        return Result(items: Array(items), matched: matches.count, total: all.count)
    }

    /// Replaces the active token with `tag:<name> `, keeping the rest of the query.
    static func replace(_ token: Token, in query: String, with name: String) -> String {
        String(query[..<token.start]) + (token.negated ? "-" : "") + "tag:" + LabelContract.quoted(name) + " "
    }

    static func header(_ result: Result) -> String {
        result.capped
            ? "\(result.items.count) most used labels of \(result.matched)"
            : "Labels \u{00B7} \(result.items.count)"
    }

    /// The typed part rendered bold inside the name.
    static func highlighted(_ name: String, prefix: String) -> AttributedString {
        var text = AttributedString(name)
        if !prefix.isEmpty, let range = text.range(of: prefix, options: .caseInsensitive) {
            text[range].font = .system(size: 15, weight: .bold)
        }
        return text
    }

    /// Request bodies for `POST /search/metadata`, at most 100 labels each.
    static func countsBodies(names: [String]) throws -> [Data] {
        let valid = names.filter { name in
            !name.isEmpty && name.utf8.count <= 200
                && !name.unicodeScalars.contains { $0.properties.generalCategory == .control }
        }
        return try stride(from: 0, to: valid.count, by: 100).map { offset in
            let slice = Array(valid[offset..<min(offset + 100, valid.count)])
            let body: [String: Any] = ["account": NSNull(), "queries": [[String: String]](), "labels": slice]
            return try JSONSerialization.data(withJSONObject: body)
        }
    }

    struct LabelCounts: Decodable {
        struct Entry: Decodable {
            let name: String
            let total: Int?
        }
        let labels: [Entry]
    }
}

extension TagBadge {
    /// The label's colour (configured or generated), as a plain swatch colour.
    var swatch: Color {
        let rgb = resolvedColor
        return Color(
            red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
            blue: Double(rgb & 255) / 255
        )
    }
}
