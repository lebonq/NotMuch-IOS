import SwiftUI

/// Shared look borrowed from the PWA (web/src/lib/format.ts, systemTags.ts).
enum MailStyle {
    /// Tags with built-in meaning; never shown as user label chips.
    static let systemTags: Set<String> = ["inbox", "unread", "sent", "draft", "trash", "junk", "flagged", "muted"]

    static func userTags(_ tags: [String]) -> [String] { tags.filter { !systemTags.contains($0) } }

    static func parse(_ value: String?) -> Date? {
        guard let value else { return nil }
        let full = ISO8601DateFormatter()
        if let date = full.date(from: value) { return date }
        full.formatOptions.insert(.withFractionalSeconds)
        return full.date(from: value)
    }

    /// List date: time today, "Yesterday", else "18 Nov".
    static func listDate(_ value: String?, now: Date = .now, calendar: Calendar = .current) -> String {
        guard let date = parse(value) else { return "" }
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }

    /// Reader header date: "Mon 18 Nov, 10:42".
    static func longDate(_ value: String?) -> String {
        guard let date = parse(value) else { return value ?? "" }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
    }

    static func initials(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let letters = cleaned.split(whereSeparator: \.isWhitespace).prefix(2).compactMap(\.first)
        return letters.isEmpty ? "?" : String(letters).uppercased()
    }
}

/// Initials on a soft accent disc, as on PWA rows, contacts and accounts.
struct InitialsAvatar: View {
    let name: String
    var size: CGFloat = 36
    var dimmed = false

    var body: some View {
        Text(MailStyle.initials(name))
            .font(.system(size: size * 0.36, weight: .semibold))
            .foregroundStyle(dimmed ? Color.secondary : Color.accentColor)
            .frame(width: size, height: size)
            .background(Color.accentColor.opacity(dimmed ? 0.08 : 0.16), in: Circle())
            .accessibilityHidden(true)
    }
}

extension MailStyle {
    /// "To: Alex, Sam · Cc: Robin": display names only, so the folded line stays short.
    static func recipientSummary(to: [String], cc: [String]) -> String {
        var parts: [String] = []
        if !to.isEmpty { parts.append("To: " + to.map(displayName).joined(separator: ", ")) }
        if !cc.isEmpty { parts.append("Cc: " + cc.map(displayName).joined(separator: ", ")) }
        return parts.joined(separator: " \u{00B7} ")
    }

    /// "Alex Martin <alex@example.test>" -> "Alex Martin"; a bare address stays as it is.
    static func displayName(_ address: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        guard let open = trimmed.firstIndex(of: "<") else { return trimmed }
        let name = trimmed[..<open].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
        if !name.isEmpty { return name }
        return trimmed[trimmed.index(after: open)...].trimmingCharacters(in: CharacterSet(charactersIn: "> "))
    }
}

extension MailStyle {
    /// ui/src/style.rs LABEL_SWATCHES.
    static let labelSwatches: [UInt32] = [
        0xE5484D, 0xF76B15, 0xE2A336, 0xA3B83B, 0x46A758, 0x12A594,
        0x00A2C7, 0x3E7BFA, 0x6E56CF, 0xAB4ABA, 0xD6409F, 0x8D8D86,
    ]

    /// Index into `labelSwatches`: FNV-1a 64 over the UTF-8 name, modulo 12 (style::account_color).
    static func accountSwatchIndex(_ name: String) -> Int {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in name.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
        }
        return Int(hash % UInt64(labelSwatches.count))
    }

    static func accountHex(_ name: String) -> UInt32 { labelSwatches[accountSwatchIndex(name)] }

    static func accountColor(_ name: String) -> Color { color(hex: accountHex(name)) }

    static func color(hex rgb: UInt32) -> Color {
        Color(
            red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
            blue: Double(rgb & 255) / 255
        )
    }
}

/// Where the Mail tab opens: the `list-start` setting.
enum ListStart: Equatable {
    case inbox
    case lastSearch
    case smartFolder(String)

    static let defaultsKey = "list-start"
    static let lastSearchKey = "last-search-query"
    static let storageKey = defaultsKey
    static let lastSearchQueryKey = lastSearchKey
    static let inboxQuery = "tag:inbox"
    private static let folderPrefix = "smart-folder:"

    init(stored: String) { self = Self.parse(stored) }

    /// The `list-start` value that round-trips through `parse`.
    var stored: String {
        switch self {
        case .inbox: return "inbox"
        case .lastSearch: return "last-search"
        case .smartFolder(let name): return Self.folderPrefix + name
        }
    }

    /// Unknown or empty values mean the inbox.
    static func parse(_ raw: String?) -> ListStart {
        guard let raw else { return .inbox }
        if raw == "last-search" { return .lastSearch }
        let prefix = "smart-folder:"
        if raw.hasPrefix(prefix) {
            let name = String(raw.dropFirst(prefix.count))
            return name.isEmpty ? .inbox : .smartFolder(name)
        }
        return .inbox
    }

    /// The query to open, falling back to the inbox when the search or folder is missing.
    func query(lastSearch: String?, folders: [Mailbox]) -> String {
        switch self {
        case .inbox:
            return Self.inboxQuery
        case .lastSearch:
            let text = (lastSearch ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? Self.inboxQuery : text
        case .smartFolder(let name):
            return folders.first(where: { $0.name == name })?.query ?? Self.inboxQuery
        }
    }
}

/// Selection shortcuts over the loaded rows.
enum RowSelection {
    static func unread(_ rows: [MailboxRow]) -> Set<String> { Set(rows.filter(\.unread).map(\.id)) }
    static func read(_ rows: [MailboxRow]) -> Set<String> { Set(rows.filter { !$0.unread }.map(\.id)) }
}
