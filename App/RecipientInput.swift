import Foundation

struct RecipientInput {
    struct Match: Equatable {
        enum Kind: Equatable { case contact, group, history }

        let name: String
        let address: String
        var kind: Kind = .contact
        /// Messages exchanged, for suggestions from mail history.
        var count: Int?

        /// Number of addresses a group suggestion adds.
        var addressCount: Int { address.split(separator: ",").count }

        /// Full recipient text: `Name <address>`, or the bare address(es) for nameless contacts and groups.
        var recipient: String {
            guard !name.isEmpty, name != address, !address.contains(",") else { return address }
            let special = CharacterSet(charactersIn: ",;\"<>@()[]:\\")
            let shown = name.rangeOfCharacter(from: special) == nil
                ? name
                : "\"" + name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
            return "\(shown) <\(address)>"
        }
    }

    let prefix: String
    let query: String

    init(_ input: String) {
        var quoted = false
        var escaped = false
        var separator: String.Index?
        for index in input.indices {
            let character = input[index]
            if escaped {
                escaped = false
            } else if character == "\\" && quoted {
                escaped = true
            } else if character == "\"" {
                quoted.toggle()
            } else if character == "," && !quoted {
                separator = index
            }
        }
        let start = separator.map { input.index(after: $0) } ?? input.startIndex
        prefix = String(input[..<start])
        query = input[start...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Stored recipients string after the field reports `typed`. The field normally holds only `query`, but a
    /// focused UITextField can keep the text it had before a comma moved it into `prefix`; if the typed text
    /// still starts with that prefix, it is stripped so the same address is never appended twice.
    static func applying(typed: String, to stored: String) -> String {
        let input = RecipientInput(stored)
        var text = typed
        let committed = input.prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if !committed.isEmpty, text.hasPrefix(committed) {
            text.removeFirst(committed.count)
        }
        if input.prefix.isEmpty { return text }
        let glue = input.prefix.hasSuffix(" ") ? "" : " "
        return input.prefix + glue + text.drop(while: { $0 == " " })
    }

    func inserting(_ address: String) -> String {
        prefix + (prefix.isEmpty ? "" : " ") + address
    }

    /// Replaces the fragment being typed with the chosen recipient and leaves ", " ready for the next one.
    func inserting(_ match: Match) -> String {
        prefix + (prefix.isEmpty || prefix.hasSuffix(" ") ? "" : " ") + match.recipient + ", "
    }

    func matches(_ book: ContactBook) -> [Match] {
        guard !query.isEmpty else { return [] }
        var seen: Set<String> = []
        var result: [Match] = []
        for entry in book.entries {
            for address in [entry.email] + (entry.additionalEmails ?? []) {
                guard !address.isEmpty,
                      "\(entry.name) \(address)".localizedCaseInsensitiveContains(query),
                      seen.insert(address.lowercased()).inserted else { continue }
                result.append(Match(name: entry.name.isEmpty ? address : entry.name, address: address))
                if result.count == 8 { return result }
            }
        }
        for name in book.groups.keys.sorted() where name.localizedCaseInsensitiveContains(query) {
            guard let addresses = book.groups[name], !addresses.isEmpty else { continue }
            let joined = addresses.joined(separator: ", ")
            if seen.insert(joined.lowercased()).inserted {
                result.append(Match(name: name, address: joined, kind: .group))
            }
            if result.count == 8 { break }
        }
        return result
    }

    struct Section: Equatable {
        let title: String
        let matches: [Match]
    }

    /// Suggestions grouped like the desktop palette: Contacts, Groups, From your mail. At most `limit` rows.
    /// Groups and mail history keep up to two rows each so a long contact list cannot hide them.
    func sections(book: ContactBook?, history: [CorrespondentSuggestions.Correspondent], limit: Int = 6) -> [Section] {
        guard !query.isEmpty else { return [] }
        let found = book.map { matches($0) } ?? []
        let groups = Array(found.filter { $0.kind == .group }.prefix(2))
        var known = Set(found.flatMap { $0.address.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() } })
        let mail = CorrespondentSuggestions.merge(book: nil, server: history, text: query).server
            .filter { known.insert($0.address.lowercased()).inserted }
            .prefix(2)
            .map { Match(name: $0.title, address: $0.address, kind: .history, count: $0.count) }
        let room = max(limit - groups.count - mail.count, 2)
        let contacts = Array(found.filter { $0.kind == .contact }.prefix(room))
        var sections: [Section] = []
        if !contacts.isEmpty { sections.append(Section(title: "Contacts", matches: contacts)) }
        if !groups.isEmpty { sections.append(Section(title: "Groups", matches: groups)) }
        if !mail.isEmpty { sections.append(Section(title: "From your mail", matches: Array(mail))) }
        return sections
    }
}

/// Cc/Bcc collapsing: a collapsed section never drops its recipients, it only summarises them.
enum CopyFields {
    /// "Cc: Family · Bcc: —", or nil when both are empty. Names are shown instead of addresses where known.
    static func summary(cc: String, bcc: String) -> String? {
        let copies = QuoteFold.recipientTokens(cc)
        let blind = QuoteFold.recipientTokens(bcc)
        guard !copies.isEmpty || !blind.isEmpty else { return nil }
        return "Cc: \(brief(copies)) \u{00B7} Bcc: \(brief(blind))"
    }

    private static func brief(_ tokens: [String]) -> String {
        guard let first = tokens.first else { return "\u{2014}" }
        return tokens.count == 1 ? shortName(first) : "\(shortName(first)) +\(tokens.count - 1)"
    }

    /// `Name <a@x>` becomes `Name`; a bare address is kept.
    static func shortName(_ token: String) -> String {
        guard let open = token.lastIndex(of: "<"), token.hasSuffix(">") else { return token }
        let name = token[..<open].trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"")))
        return name.isEmpty ? String(token[token.index(after: open)..<token.index(before: token.endIndex)]) : name
    }
}
