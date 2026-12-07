import Foundation

struct RecipientInput {
    struct Match {
        let name: String
        let address: String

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
                result.append(Match(name: name, address: joined))
            }
            if result.count == 8 { break }
        }
        return result
    }
}
