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
