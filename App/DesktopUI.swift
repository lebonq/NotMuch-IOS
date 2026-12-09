import SwiftUI

extension Color {
    static let nmBackground = Color("NMBackground")
    static let nmPanel = Color("NMPanel")
    /// Unread row tint of the desktop list: #E8F1F9 light, #1E2A37 dark.
    static let nmUnreadRow = Color("NMUnreadRow")
    static let nmRaised = Color("NMRaised")
    static let nmLine = Color("NMLine")
    static let nmDivider = Color("NMDivider")
    static let nmText = Color("NMText")
    static let nmSecondary = Color("NMSecondary")
    static let nmMuted = Color("NMMuted")
    static let nmFaint = Color("NMFaint")
    static let nmAccentSoft = Color("NMAccentSoft")
    static let nmOK = Color("NMOK")
    static let nmWarn = Color("NMWarn")
    static let nmWarnSoft = Color("NMWarnSoft")
    static let nmError = Color("NMError")
    static let nmStatusBar = Color("NMStatusBar")
}

/// Small bold caps title above a group of rows; 14pt leading inset like the rows.
struct SectionHeader: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title.uppercased())
            .font(.system(size: 12, weight: .bold))
            .tracking(0.5)
            .foregroundStyle(Color.nmMuted)
            .padding(.top, 8)
            .padding(.bottom, 3)
            .padding(.leading, 14)
            .padding(.trailing, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MailRow: View {
    let sender: String
    let date: String
    let subject: String
    let unread: Bool
    var thread: String? = nil
    let labels: [String]
    let tagColors: [String: String]
    var attachment: Bool = false
    var hiddenTags: Set<String> = []
    /// Tag of the mailbox being viewed: it would repeat on every row.
    var viewingTag: String?

    init(sender: String, date: String, subject: String, unread: Bool, thread: String? = nil,
         labels: [String], tagColors: [String: String], attachment: Bool = false,
         hiddenTags: Set<String> = [], viewingTag: String? = nil) {
        self.hiddenTags = hiddenTags
        self.viewingTag = viewingTag
        self.sender = sender
        self.date = date
        self.subject = subject
        self.unread = unread
        self.thread = thread
        self.labels = labels
        self.tagColors = tagColors
        self.attachment = attachment
    }

    var body: some View {
        let userLabels = TagChips.visible(labels, hidden: hiddenTags, viewing: viewingTag)
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(sender)
                        .font(.system(size: 15, weight: unread ? .semibold : .regular))
                        .lineLimit(1)
                    Spacer()
                    Text(date)
                        .font(.system(size: 12, weight: unread ? .bold : .regular).monospacedDigit())
                        .foregroundStyle(unread ? Color.accentColor : Color.nmMuted)
                }
                HStack {
                    Text(subject)
                        .font(.system(size: 13))
                        .foregroundStyle(unread ? Color.nmText : Color.nmMuted)
                        .lineLimit(1)
                    if let thread {
                        Text(thread)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.accentColor)
                    }
                    Spacer(minLength: 4)
                    if attachment {
                        Image(systemName: "paperclip")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.nmMuted)
                    }
                    if !userLabels.isEmpty {
                        TagChipRow(tags: userLabels, tagColors: tagColors)
                    }
                }
            }
        }
        .padding(.vertical, 7)
        .padding(.leading, 10)
        .padding(.trailing, 14)
        .background(unread ? Color.nmUnreadRow : Color.clear)
        .accessibilityElement(children: .combine)
    }
}

struct StatusStrip: View {
    let text: String
    let trailing: String?
    let ok: Bool

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Color.nmDivider).frame(height: 1)
            HStack(spacing: 7) {
                Circle().fill(ok ? Color.nmOK : Color.nmWarn).frame(width: 7, height: 7)
                Text(text).font(.system(size: 12)).foregroundStyle(Color.nmMuted).lineLimit(1)
                Spacer()
                if let trailing {
                    Text(trailing).font(.system(size: 12)).foregroundStyle(Color.nmMuted)
                }
            }
            .padding(.horizontal, 14)
            .frame(maxHeight: .infinity)
        }
        .frame(height: 28)
        .background(Color.nmStatusBar)
    }
}

struct DecisionBanner: View {
    let text: String
    let action: String
    let onTap: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
            Text(text)
                .font(.system(size: 13))
                .lineLimit(1)
                .accessibilityLabel(text)
            Spacer(minLength: 4)
            Button(action: onTap) {
                Text("\(action) \u{203A}").font(.system(size: 13, weight: .semibold))
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .foregroundStyle(Color.nmWarn)
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background(Color.nmWarnSoft)
    }
}

struct KeyValueRow: View {
    let title: String
    var value: String? = nil
    var systemImage: String? = nil

    init(title: String, value: String? = nil, systemImage: String? = nil) {
        self.title = title
        self.value = value
        self.systemImage = systemImage
    }

    var body: some View {
        HStack(spacing: 10) {
            if let systemImage {
                Image(systemName: systemImage).foregroundStyle(Color.nmMuted)
            }
            Text(title).font(.system(size: 15))
            Spacer()
            if let value {
                Text(value).font(.system(size: 14)).foregroundStyle(Color.nmMuted)
            }
        }
        .frame(minHeight: 40)
    }
}

enum MailSections {
    static func section(for date: Date?, now: Date, calendar: Calendar) -> String {
        guard let date else { return "OLDER" }
        if calendar.isDate(date, inSameDayAs: now) { return "TODAY" }
        if let y = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: y) { return "YESTERDAY" }
        return "OLDER"
    }

    static func group<T>(_ items: [T], date: (T) -> Date?, now: Date, calendar: Calendar) -> [(title: String, items: [T])] {
        var result: [(title: String, items: [T])] = []
        for item in items {
            let title = section(for: date(item), now: now, calendar: calendar)
            if let last = result.last, last.title == title {
                result[result.count - 1].items.append(item)
            } else {
                result.append((title: title, items: [item]))
            }
        }
        return result
    }
}

extension View {
    /// Desktop ground colour behind lists/forms (replaces system black/grey).
    func nmScreenBackground() -> some View {
        self
            .scrollContentBackground(.hidden)
            .background(Color.nmBackground.ignoresSafeArea())
    }
}

extension View {
    /// Boxed text input: raised fill + 1pt line stroke so it reads as tappable.
    func nmField() -> some View {
        self
            .foregroundStyle(Color.nmText)
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .background(Color.nmRaised, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.nmLine, lineWidth: 1))
    }

    /// Compact bordered button look for secondary actions (apply to a Button's label content).
    func nmSecondaryButton() -> some View {
        self
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 10)
            .frame(minHeight: 32)
            .background(Color.nmRaised, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.nmLine, lineWidth: 1))
    }

    /// Field inside a List/Form row: strips the row chrome so only the box shows.
    func nmListField() -> some View {
        self
            .nmField()
            .listRowInsets(EdgeInsets(top: 4, leading: 14, bottom: 4, trailing: 14))
            .listRowBackground(Color.nmBackground)
    }
}
