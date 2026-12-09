import Foundation

/// Quick scope under the inbox search field: refines the current query without changing it.
enum ScopeChip: String, CaseIterable, Identifiable {
    case all, unread, attachment

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All"
        case .unread: "Unread"
        case .attachment: "Has attachment"
        }
    }

    /// notmuch term added to the base query; `nil` leaves it as it is.
    var term: String? {
        switch self {
        case .all: nil
        case .unread: "is:unread"
        case .attachment: "tag:attachment"
        }
    }

    /// The raw notmuch query narrowed to this chip. The base is kept verbatim inside parentheses.
    func refine(_ base: String) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let term else { return base }
        return trimmed.isEmpty || trimmed == "*" ? term : "(\(trimmed)) and \(term)"
    }
}

/// Optional message counts from `POST /search/metadata`: failures just leave numbers out.
enum MailCounts {
    struct Entry: Decodable {
        let name: String
        let total: Int?
        let unread: Int?
    }

    struct Response: Decodable {
        let queries: [Entry]
    }

    private static func body(queries: [String], account: String?) throws -> Data {
        let list = queries.enumerated().map { ["name": "q\($0.offset)", "query": $0.element] }
        let body: [String: Any] = [
            "account": account.map { $0 as Any } ?? NSNull(), "queries": list, "labels": [String]()
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// One request for the chip totals of `base`, in `ScopeChip.allCases` order.
    static func chipBody(base: String, account: String?) throws -> Data {
        try body(queries: ScopeChip.allCases.map { $0.refine(base) }, account: account)
    }

    /// Chip totals by chip, or empty when the answer does not line up with the request.
    static func chipTotals(_ response: Response) -> [ScopeChip: Int] {
        guard response.queries.count == ScopeChip.allCases.count else { return [:] }
        var result: [ScopeChip: Int] = [:]
        for (chip, entry) in zip(ScopeChip.allCases, response.queries) {
            if let total = entry.total { result[chip] = total }
        }
        return result
    }

    /// Request bodies for the unread count of each mailbox query, at most `chunk` queries each.
    static func unreadBodies(queries: [String], account: String?, chunk: Int = 25) throws -> [Data] {
        try stride(from: 0, to: queries.count, by: chunk).map { start in
            let slice = queries[start..<min(start + chunk, queries.count)]
            return try body(queries: slice.map { ScopeChip.unread.refine($0) }, account: account)
        }
    }

    /// Unread count by mailbox query for one chunk of `unreadBodies`.
    static func unreadByQuery(_ response: Response, queries: [String]) -> [String: Int] {
        guard response.queries.count == queries.count else { return [:] }
        var result: [String: Int] = [:]
        for (query, entry) in zip(queries, response.queries) {
            if let total = entry.total { result[query] = total }
        }
        return result
    }
}

/// The inbox header's second line: the mailbox's real totals, never the number of loaded rows.
enum MailboxSubtitle {
    /// "All accounts ▾ · 12 messages · 2 unread". Without known totals only the place shows;
    /// offline, the saved-mail count is labelled as saved ("12 saved").
    static func text(place: String, total: Int?, unread: Int?, offline: Bool, saved: Int) -> String {
        let head = "\(place) \u{25BE}"
        if offline { return "\(head) \u{00B7} \(saved) saved" }
        guard let total else { return head }
        var line = "\(head) \u{00B7} \(total) \(total == 1 ? "message" : "messages")"
        if let unread { line += " \u{00B7} \(unread) unread" }
        return line
    }
}
