import SwiftUI

/// Pure logic for `from:` / `to:` autocomplete on the Search screen.
enum CorrespondentSuggestions {
    enum Direction: String, Equatable {
        case from, to

        var serverTitle: String { self == .from ? "Received from" : "Sent to" }
    }

    struct Token: Equatable {
        let start: String.Index
        let negated: Bool
        let direction: Direction
        /// What was typed after the operator, unquoted.
        let prefix: String
    }

    struct Row: Equatable, Identifiable {
        let name: String?
        let address: String
        let count: Int?
        let last: Date?
        var id: String { address.lowercased() }
        var title: String { (name?.isEmpty == false ? name : nil) ?? address }
        /// The address on a second line, only when a name is shown above it.
        var subtitle: String? { name?.isEmpty == false ? address : nil }
    }

    struct Result: Equatable {
        let contacts: [Row]
        let server: [Row]
        var all: [Row] { contacts + server }
        var isEmpty: Bool { contacts.isEmpty && server.isEmpty }
    }

    struct Correspondent: Decodable, Equatable {
        let name: String?
        let address: String
        let count: Int
        let last: Int
    }

    struct Response: Decodable {
        let correspondents: [Correspondent]
    }

    static let feature = "correspondents"
    static let maxRows = 20
    static let accessoryCount = 5

    // MARK: Token

    static func activeToken(in query: String) -> Token? {
        let word = TagSuggestions.lastWord(in: query)
        let lower = word.rest.lowercased()
        let direction: Direction
        if lower.hasPrefix("from:") { direction = .from }
        else if lower.hasPrefix("to:") { direction = .to }
        else { return nil }
        let operatorLength = direction.rawValue.count + 1
        return Token(
            start: word.start, negated: word.negated, direction: direction,
            prefix: TagSuggestions.unquote(word.rest.dropFirst(operatorLength))
        )
    }

    static func replace(_ token: Token, in query: String, with address: String) -> String {
        String(query[..<token.start]) + (token.negated ? "-" : "") + token.direction.rawValue + ":"
            + LabelContract.quoted(address) + " "
    }

    // MARK: Server lookup

    /// Same key means same lookup: used for debouncing and the cache.
    static func lookupKey(direction: Direction, text: String) -> String {
        direction.rawValue + "\u{1F}" + text.lowercased()
    }

    /// `POST /correspondents` body, or nil when the server would reject the text.
    static func requestBody(direction: Direction, text: String) -> Data? {
        guard text.utf8.count <= 200,
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
        let body: [String: Any] = [
            "account": NSNull(), "direction": direction.rawValue, "text": text, "limit": maxRows,
        ]
        return try? JSONSerialization.data(withJSONObject: body)
    }

    static func decode(_ data: Data) -> [Correspondent]? {
        (try? JSONDecoder().decode(Response.self, from: data))?.correspondents
    }

    // MARK: Merging

    /// Address book entries whose name or any address contains `text` (case-insensitive),
    /// then the server rows without those addresses, at most `maxRows` in all.
    static func merge(book: ContactBook?, server: [Correspondent], text: String) -> Result {
        let needle = text.lowercased()
        let known = Dictionary(
            server.map { ($0.address.lowercased(), $0) }, uniquingKeysWith: { first, _ in first }
        )
        var seen = Set<String>()
        var contacts: [Row] = []
        for entry in book?.entries ?? [] {
            let addresses = [entry.email] + (entry.additionalEmails ?? [])
            let nameMatches = needle.isEmpty || entry.name.lowercased().contains(needle)
            for address in addresses where !address.isEmpty {
                guard nameMatches || address.lowercased().contains(needle),
                      seen.insert(address.lowercased()).inserted else { continue }
                let hit = known[address.lowercased()]
                contacts.append(Row(
                    name: entry.name.isEmpty ? nil : entry.name, address: address,
                    count: hit?.count, last: hit.map { Date(timeIntervalSince1970: TimeInterval($0.last)) }
                ))
            }
        }
        // Most used first, the rest by name.
        contacts = contacts.enumerated().sorted { a, b in
            let ca = a.element.count ?? -1, cb = b.element.count ?? -1
            if ca != cb { return ca > cb }
            let na = a.element.title.lowercased(), nb = b.element.title.lowercased()
            return na != nb ? na < nb : a.offset < b.offset
        }.map(\.element)
        contacts = Array(contacts.prefix(maxRows))

        var rows: [Row] = []
        for item in server where rows.count + contacts.count < maxRows {
            guard seen.insert(item.address.lowercased()).inserted else { continue }
            rows.append(Row(
                name: item.name, address: item.address, count: item.count,
                last: Date(timeIntervalSince1970: TimeInterval(item.last))
            ))
        }
        return Result(contacts: contacts, server: rows)
    }

    // MARK: Display

    /// Up to two letters: first letters of the first and last name word, else the address.
    static func initials(name: String?, address: String) -> String {
        let words = (name ?? "").split(whereSeparator: { $0.isWhitespace || $0 == "," }).filter {
            $0.first?.isLetter == true || $0.first?.isNumber == true
        }
        if let first = words.first?.first {
            if words.count > 1, let last = words.last?.first { return String(first).uppercased() + String(last).uppercased() }
            return String(first).uppercased()
        }
        let local = address.first(where: { $0.isLetter || $0.isNumber })
        return local.map { String($0).uppercased() } ?? "?"
    }

    /// "Today", "Yesterday", or "6 Nov" (with the year when it is not this one).
    static func dateLabel(_ date: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = calendar.component(.year, from: date) == calendar.component(.year, from: now)
            ? "d MMM" : "d MMM yyyy"
        return formatter.string(from: date)
    }

    /// "3 · Today", or nil when the address is not in the server results.
    static func trailing(_ row: Row, now: Date, calendar: Calendar) -> String? {
        guard let count = row.count, let last = row.last else { return nil }
        return "\(count) \u{00B7} " + dateLabel(last, now: now, calendar: calendar)
    }
}

/// Initials in a circle coloured from a stable hash of the lowercase address.
struct CorrespondentAvatar: View {
    let row: CorrespondentSuggestions.Row
    var size: CGFloat = 24

    var body: some View {
        Text(CorrespondentSuggestions.initials(name: row.name, address: row.address))
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(TagBadge(name: row.address.lowercased(), override: nil).swatch, in: Circle())
            .accessibilityHidden(true)
    }
}

/// The two sections of the suggestion list.
struct CorrespondentRows: View {
    let result: CorrespondentSuggestions.Result
    let direction: CorrespondentSuggestions.Direction
    let onPick: (CorrespondentSuggestions.Row) -> Void

    var body: some View {
        if !result.contacts.isEmpty {
            header("Contacts \u{00B7} \(result.contacts.count)")
            ForEach(result.contacts) { row in line(row) }
        }
        if !result.server.isEmpty {
            header("\(direction.serverTitle) \u{00B7} \(result.server.count)")
            ForEach(result.server) { row in line(row) }
        }
    }

    private func header(_ title: String) -> some View {
        SectionHeader(title)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.nmBackground)
    }

    private func line(_ row: CorrespondentSuggestions.Row) -> some View {
        Button { onPick(row) } label: {
            HStack(spacing: 12) {
                CorrespondentAvatar(row: row, size: 36)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.title)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color.nmText)
                        .lineLimit(1)
                    if let subtitle = row.subtitle {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.nmMuted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if let text = CorrespondentSuggestions.trailing(row, now: Date(), calendar: .current) {
                    Text(text)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(Color.nmMuted)
                        .lineLimit(1)
                }
            }
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14))
        .listRowBackground(Color.nmBackground)
    }
}

/// Capsules for the keyboard accessory bar.
struct CorrespondentCapsules: View {
    let rows: [CorrespondentSuggestions.Row]
    let onPick: (CorrespondentSuggestions.Row) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(rows) { row in
                    Button { onPick(row) } label: {
                        HStack(spacing: 5) {
                            CorrespondentAvatar(row: row, size: 16)
                            Text(row.title).font(.system(size: 13)).foregroundStyle(Color.nmText).lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.nmRaised, in: Capsule())
                        .overlay(Capsule().stroke(Color.nmLine, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}
