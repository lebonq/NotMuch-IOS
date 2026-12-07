import Foundation

/// Evaluates a notmuch query against one saved message, without the server.
///
/// Results are three-valued: `true`/`false` when the saved copy decides the term, `nil`
/// when it cannot (unknown fields such as `folder:` or `path:`, unparseable dates). The
/// caller only shows a `nil` result when the server listed that mail for the same view.
indirect enum OfflineQuery: Equatable {
    case all
    case term(field: String?, value: String)
    case not(OfflineQuery)
    case and(OfflineQuery, OfflineQuery)
    case or(OfflineQuery, OfflineQuery)
    case unknown

    static func parse(_ text: String) -> OfflineQuery {
        var parser = Parser(tokens: tokenize(text))
        guard !parser.tokens.isEmpty else { return .all }
        let query = parser.parseOr()
        // Unbalanced parentheses or stray tokens: the query is not understood.
        return parser.atEnd ? query : .unknown
    }

    func matches(_ message: OfflineMessage, now: Date = Date(), calendar: Calendar = .current) -> Bool? {
        switch self {
        case .all:
            return true
        case .unknown:
            return nil
        case .not(let inner):
            return inner.matches(message, now: now, calendar: calendar).map { !$0 }
        case .and(let left, let right):
            let a = left.matches(message, now: now, calendar: calendar)
            if a == false { return false }
            let b = right.matches(message, now: now, calendar: calendar)
            if b == false { return false }
            return a == true && b == true ? true : nil
        case .or(let left, let right):
            let a = left.matches(message, now: now, calendar: calendar)
            if a == true { return true }
            let b = right.matches(message, now: now, calendar: calendar)
            if b == true { return true }
            return a == false && b == false ? false : nil
        case .term(let field, let value):
            return Self.match(field: field, value: value, message, now: now, calendar: calendar)
        }
    }

    private static func match(field: String?, value: String, _ message: OfflineMessage, now: Date, calendar: Calendar) -> Bool? {
        switch field {
        case "tag", "is":
            return value == "*" ? !message.tags.isEmpty : message.tags.contains(value)
        case "from":
            return contains([message.sender, message.senderName], value)
        case "to":
            return contains(message.recipients, value)
        case "subject":
            return contains([message.subject], value)
        case "body":
            return contains([message.body], value)
        case "id", "mid":
            return message.id == value
        case "thread":
            return message.threadId == value
        case "date":
            guard let date = message.date, let range = OfflineDate.range(value, now: now, calendar: calendar) else { return nil }
            return range.contains(date)
        case nil:
            if value == "*" { return true }
            return contains([message.subject, message.sender, message.senderName, message.body] + message.recipients, value)
        default:
            return nil
        }
    }

    /// Case-insensitive word or prefix match (`term*`), as notmuch's stemmed search
    /// finds more than a substring would miss; a substring is the closest local match.
    private static func contains(_ fields: [String], _ value: String) -> Bool {
        var needle = value
        if needle.hasSuffix("*") { needle.removeLast() }
        guard !needle.isEmpty else { return true }
        return fields.contains { $0.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    // MARK: Parsing

    private enum Token: Equatable {
        case open, close, word(String)
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var current = ""
        var quoted = false
        func flush() {
            if !current.isEmpty { tokens.append(.word(current)) }
            current = ""
        }
        for character in text {
            if character == "\"" {
                quoted.toggle()
                current.append(character)
            } else if quoted {
                current.append(character)
            } else if character == "(" || character == ")" {
                flush()
                tokens.append(character == "(" ? .open : .close)
            } else if character.isWhitespace {
                flush()
            } else {
                current.append(character)
            }
        }
        flush()
        return tokens
    }

    private struct Parser {
        let tokens: [Token]
        var index = 0

        var atEnd: Bool { index >= tokens.count }

        private func keyword(_ name: String) -> Bool {
            guard index < tokens.count, case .word(let word) = tokens[index] else { return false }
            return word.lowercased() == name
        }

        mutating func parseOr() -> OfflineQuery {
            var result = parseAnd()
            while keyword("or") {
                index += 1
                result = .or(result, parseAnd())
            }
            return result
        }

        mutating func parseAnd() -> OfflineQuery {
            var result = parseUnary()
            while !atEnd, tokens[index] != .close, !keyword("or") {
                if keyword("and") { index += 1 }
                result = .and(result, parseUnary())
            }
            return result
        }

        mutating func parseUnary() -> OfflineQuery {
            if keyword("not") {
                index += 1
                return .not(parseUnary())
            }
            guard index < tokens.count else { return .unknown }
            switch tokens[index] {
            case .open:
                index += 1
                let inner = parseOr()
                guard index < tokens.count, tokens[index] == .close else { return .unknown }
                index += 1
                return inner
            case .close:
                return .unknown
            case .word(let word):
                index += 1
                if word.lowercased() == "xor" || word.lowercased() == "near" || word.lowercased() == "adj" { return .unknown }
                if word.hasPrefix("-"), word.count > 1 { return .not(Self.term(String(word.dropFirst()))) }
                if word.hasPrefix("+"), word.count > 1 { return Self.term(String(word.dropFirst())) }
                return Self.term(word)
            }
        }

        static func term(_ word: String) -> OfflineQuery {
            if word == "*" { return .all }
            if let colon = word.firstIndex(of: ":"), !word.hasPrefix("\"") {
                let field = word[..<colon].lowercased()
                let value = unquote(String(word[word.index(after: colon)...]))
                guard !field.isEmpty, !value.isEmpty else { return .unknown }
                return .term(field: field, value: value)
            }
            let value = unquote(word)
            return value.isEmpty ? .unknown : .term(field: nil, value: value)
        }

        static func unquote(_ value: String) -> String {
            var text = value
            if text.hasPrefix("\"") { text.removeFirst() }
            if text.hasSuffix("\"") { text.removeLast() }
            return text
        }
    }
}

/// The fields of a saved message that a query can test.
struct OfflineMessage {
    let id: String
    let threadId: String
    let subject: String
    let sender: String
    let senderName: String
    let recipients: [String]
    let body: String
    let tags: [String]
    let date: Date?

    init(_ mail: OpenedMail) {
        let summary = mail.summary
        id = summary.id
        threadId = summary.threadId
        subject = summary.subject
        sender = summary.sender
        senderName = summary.senderName
        recipients = mail.details.to + mail.details.cc
        body = mail.body
        tags = summary.tags
        date = MailStyle.parse(summary.date)
    }

    init(id: String, threadId: String = "t", subject: String = "", sender: String = "", senderName: String = "",
         recipients: [String] = [], body: String = "", tags: [String] = [], date: Date? = nil) {
        self.id = id
        self.threadId = threadId
        self.subject = subject
        self.sender = sender
        self.senderName = senderName
        self.recipients = recipients
        self.body = body
        self.tags = tags
        self.date = date
    }
}

/// notmuch `date:` values: `A..B`, `A..`, `..B` or a single `A`, where each side is an
/// ISO day/month/year, `today`, `yesterday`, or a relative age such as `7d`, `2weeks`, `3M`.
enum OfflineDate {
    static func range(_ value: String, now: Date, calendar: Calendar) -> ClosedRange<Date>? {
        if let dots = value.range(of: "..") {
            let left = String(value[..<dots.lowerBound])
            let right = String(value[dots.upperBound...])
            let start = left.isEmpty ? Date.distantPast : bounds(left, now: now, calendar: calendar)?.lowerBound
            let end = right.isEmpty ? Date.distantFuture : bounds(right, now: now, calendar: calendar)?.upperBound
            guard let start, let end, start <= end else { return nil }
            return start...end
        }
        return bounds(value, now: now, calendar: calendar)
    }

    /// The whole period one date expression names.
    static func bounds(_ text: String, now: Date, calendar: Calendar) -> ClosedRange<Date>? {
        let value = text.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        switch value.lowercased() {
        case "now":
            return now...now
        case "today":
            return day(now, calendar)
        case "yesterday":
            return calendar.date(byAdding: .day, value: -1, to: now).flatMap { day($0, calendar) }
        default:
            break
        }
        if let relative = relative(value, now: now, calendar: calendar) { return relative...relative }
        let parts = value.split(separator: "-").map(String.init)
        guard (1...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              let year = Int(parts[0]), parts[0].count == 4 else { return nil }
        var start = DateComponents(year: year, month: 1, day: 1)
        let unit: Calendar.Component
        switch parts.count {
        case 1:
            unit = .year
        case 2:
            guard let month = Int(parts[1]), (1...12).contains(month) else { return nil }
            start.month = month
            unit = .month
        default:
            guard let month = Int(parts[1]), let dayNumber = Int(parts[2]), (1...12).contains(month), (1...31).contains(dayNumber) else { return nil }
            start.month = month
            start.day = dayNumber
            unit = .day
        }
        guard let first = calendar.date(from: start),
              let next = calendar.date(byAdding: unit, value: 1, to: first) else { return nil }
        return first...next.addingTimeInterval(-0.001)
    }

    private static func day(_ date: Date, _ calendar: Calendar) -> ClosedRange<Date>? {
        let start = calendar.startOfDay(for: date)
        guard let next = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
        return start...next.addingTimeInterval(-0.001)
    }

    /// `7d`, `2w`, `3M`, `1y`, `12h`, `5days`, `2weeks`, `3months`, `1year`: that long before now.
    private static func relative(_ value: String, now: Date, calendar: Calendar) -> Date? {
        let digits = value.prefix { $0.isNumber }
        guard !digits.isEmpty, let amount = Int(digits) else { return nil }
        let unit = String(value.dropFirst(digits.count))
        let component: Calendar.Component
        switch unit {
        case "h", "hour", "hours": component = .hour
        case "d", "day", "days": component = .day
        case "w", "week", "weeks": component = .weekOfYear
        case "M", "month", "months": component = .month
        case "y", "year", "years": component = .year
        default: return nil
        }
        return calendar.date(byAdding: component, value: -amount, to: now)
    }
}

/// Builds mailbox rows from the conversations saved on this iPhone, for a view whose
/// server cannot be reached.
enum OfflineMailbox {
    /// The key under which the server's listing for a view is remembered.
    static func key(_ scope: SearchScope) -> String {
        (scope.account ?? "") + "\u{1F}" + scope.query
    }

    /// Identifiers remembered for a listing: `m:` message IDs and `t:` thread IDs.
    static func remembered(_ rows: [MailboxRow]) -> [String] {
        rows.flatMap { ["m:" + $0.message.id, "t:" + $0.message.threadId] }
    }

    static func rows(
        _ conversations: [MailConversation], scope: SearchScope, remembered: Set<String>,
        membership: AccountMembership? = nil, now: Date = Date(), calendar: Calendar = .current
    ) -> [MailboxRow] {
        let query = OfflineQuery.parse(scope.query)
        var rows: [(row: MailboxRow, date: Date?)] = []
        for conversation in conversations {
            let messages = conversation.messages.map { (mail: $0, local: OfflineMessage($0)) }
            let results = messages.map { item -> Bool? in
                let result = query.matches(item.local, now: now, calendar: calendar)
                // An account's folder/query filter is the server's: the sync records which
                // messages of the period belong to each account; any other stays undecided.
                guard let account = scope.account, result == true else { return result }
                return membership?.contains(item.mail.id, account: account)
            }
            if scope.threaded {
                let listed = remembered.contains("t:" + conversation.id)
                    || messages.contains { remembered.contains("t:" + $0.mail.summary.threadId) }
                let shown = messages.indices.filter { results[$0] == true || (results[$0] == nil && listed) }
                guard let newest = shown.max(by: { (messages[$0].local.date ?? .distantPast) < (messages[$1].local.date ?? .distantPast) }) else { continue }
                let summary = messages[newest].mail.summary
                rows.append((
                    MailboxRow(
                        id: summary.threadId, message: summary, count: conversation.messages.count,
                        unread: conversation.messages.contains { $0.summary.tags.contains("unread") }
                    ),
                    messages[newest].local.date
                ))
            } else {
                for index in messages.indices {
                    let summary = messages[index].mail.summary
                    let listed = remembered.contains("m:" + summary.id)
                    guard results[index] == true || (results[index] == nil && listed) else { continue }
                    rows.append((
                        MailboxRow(id: summary.id, message: summary, count: nil, unread: summary.tags.contains("unread")),
                        messages[index].local.date
                    ))
                }
            }
        }
        var seen = Set<String>()
        let unique = rows.filter { seen.insert($0.row.id).inserted }
        switch scope.order {
        case .date:
            return unique.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }.map(\.row)
        case .correspondent:
            return unique.map(\.row).sorted { name($0).localizedCaseInsensitiveCompare(name($1)) == .orderedAscending }
        case .subject:
            return unique.map(\.row).sorted { $0.message.subject.localizedCaseInsensitiveCompare($1.message.subject) == .orderedAscending }
        }
    }

    private static func name(_ row: MailboxRow) -> String {
        row.message.senderName.isEmpty ? row.message.sender : row.message.senderName
    }

    /// Whether a failure means the server could not be reached, so saved mail should show.
    static func isUnreachable(_ error: Error) -> Bool {
        error is URLError
    }
}

/// Which messages of the synced period belong to each account, as the server listed them,
/// so account views work offline.
struct AccountMembership: Codable, Equatable {
    /// Every message of the period the sync listed.
    var checked: Set<String> = []
    /// Message IDs of the period per account.
    var members: [String: Set<String>] = [:]

    /// Whether a message belongs to an account; nil when the sync did not check it.
    func contains(_ id: String, account: String) -> Bool? {
        guard let list = members[account], checked.contains(id) else { return nil }
        return list.contains(id)
    }
}

/// Mailboxes, accounts and label colours from the last successful catalog load, so the
/// drawer and titles work without a connection.
struct OfflineCatalog: Codable {
    var accounts: [String]
    var mailboxes: [Mailbox]
    var folders: [Mailbox]
    var tagColors: [String: String]
    var reader: ReaderPreferences
    /// What the server allows (writes, durable operations), so offline changes stay possible.
    var capabilities: MailCapabilities?
    /// Every label the server listed, so label lists work offline. Nil in older saved catalogs.
    var labels: [String]?
}
