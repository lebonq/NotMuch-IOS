import SwiftUI

struct TagBadge: View {
    let name: String
    let override: String?
    /// Longest the chip grows before the name is cut with an ellipsis; nil lets it grow freely.
    var maxWidth: CGFloat?

    @Environment(\.colorScheme) private var colorScheme

    init(name: String, override: String?, maxWidth: CGFloat? = nil) {
        self.name = name
        self.override = override
        self.maxWidth = maxWidth
    }

    var body: some View {
        let rgb = resolvedColor
        let dark = colorScheme == .dark
        let black = TagChips.prefersBlackText(rgb: rgb, alpha: TagChips.fillAlpha, darkSurface: dark)

        Text(name)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(black ? Color.black : Color.white)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .frame(maxWidth: maxWidth)
            .background(swatch.opacity(TagChips.fillAlpha), in: Capsule())
    }

    var resolvedColor: UInt32 { configuredColor ?? generatedColor }

    private var configuredColor: UInt32? {
        guard let override else { return nil }
        let hex = override.hasPrefix("#") ? override.dropFirst() : override[...]
        guard [6, 8].contains(hex.utf8.count),
              hex.utf8.allSatisfy({ "0123456789abcdefABCDEF".utf8.contains($0) }) else {
            return nil
        }
        return UInt32(hex.prefix(6), radix: 16)
    }

    // Match core::TagColor::generate and the PWA over the UTF-8 bytes.
    private var generatedColor: UInt32 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in name.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
        }
        hash ^= hash >> 33
        hash = hash &* 0xff51afd7ed558ccd
        hash ^= hash >> 33
        func channel(_ shift: Int) -> UInt32 {
            48 + UInt32(((hash >> shift) & 255) * 175 / 255)
        }
        return channel(0) << 16 | channel(8) << 8 | channel(16)
    }

}

/// Desktop chip rules (ui/src/app/badges.rs, style.rs) as plain functions.
enum TagChips {
    /// Subdued translucent fill used by every chip.
    static let fillAlpha = 0.55
    /// Chips shown on a phone list row before the "+N" count.
    static let listLimit = 2

    /// Tags worth a chip: no `unread`, `attachment`, hidden tags or the tag of the viewed mailbox;
    /// each name once, in order.
    static func visible(_ tags: [String], hidden: Set<String> = [], viewing: String? = nil) -> [String] {
        var seen = Set<String>()
        return tags.filter { tag in
            guard tag != "unread", tag != "attachment", tag != viewing, !hidden.contains(tag) else { return false }
            return seen.insert(tag).inserted
        }
    }

    /// The first `limit` chips and how many more there are.
    static func split(_ tags: [String], limit: Int = listLimit) -> (shown: [String], more: Int) {
        let shown = Array(tags.prefix(max(0, limit)))
        return (shown, tags.count - shown.count)
    }

    /// The tag a query shows when it is exactly one `tag:X` term (spaces and parentheses around it
    /// allowed), else nil. Quoted names `tag:"a b"` are unquoted.
    static func exactTag(inQuery query: String) -> String? {
        let trimmed = query.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n()"))
        guard trimmed.lowercased().hasPrefix("tag:") else { return nil }
        var name = String(trimmed.dropFirst(4))
        if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") {
            name = String(name.dropFirst().dropLast())
        } else if name.contains(where: { $0 == " " || $0 == "(" || $0 == ")" || $0 == "\"" }) {
            return nil
        }
        return name.isEmpty ? nil : name
    }

    /// Larger WCAG contrast after compositing the translucent fill onto the surface, as
    /// `style::badge_foreground` does.
    static func prefersBlackText(rgb: UInt32, alpha: Double, darkSurface: Bool) -> Bool {
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        let surface: (Double, Double, Double) = darkSurface
            ? (0x15 / 255.0, 0x1C / 255.0, 0x25 / 255.0) : (1, 1, 1)
        func channel(_ shift: UInt32, _ under: Double) -> Double {
            linear(Double((rgb >> shift) & 255) / 255 * alpha + under * (1 - alpha))
        }
        let luminance = 0.2126 * channel(16, surface.0) + 0.7152 * channel(8, surface.1) + 0.0722 * channel(0, surface.2)
        return (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05)
    }
}

/// Chips of one list row: at most `limit`, then "+N". The reader passes no limit.
struct TagChipRow: View {
    let tags: [String]
    let tagColors: [String: String]
    var limit: Int? = TagChips.listLimit

    var body: some View {
        let parts = TagChips.split(tags, limit: limit ?? tags.count)
        HStack(spacing: 4) {
            ForEach(parts.shown, id: \.self) { tag in
                TagBadge(name: tag, override: tagColors[tag], maxWidth: 96)
            }
            if parts.more > 0 {
                Text("+\(parts.more)")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.nmMuted)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Labels: " + tags.joined(separator: ", "))
    }
}
