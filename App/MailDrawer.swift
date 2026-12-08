import SwiftUI

/// Mailboxes and accounts, shown as a left side panel over the inbox.
struct MailDrawer: View {
    let accounts: [AccountSummary]
    let mailboxes: [Mailbox]
    let folders: [Mailbox]
    let selectedAccount: String?
    let currentQuery: String
    /// Unread messages by mailbox query; rows without an entry show no number.
    var counts: [String: Int] = [:]
    var tagColors: [String: String] = [:]
    let canCompose: Bool
    let reviewCount: Int
    let syncText: String
    var syncFailed = false
    var onSync: (() -> Void)?
    let onSelectAccount: (String?) -> Void
    let onChoose: (Mailbox) -> Void
    let onOutbox: () -> Void
    let onSettings: () -> Void
    let onClose: () -> Void

    private func dismiss() { onClose() }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Mailboxes").font(.headline).foregroundStyle(Color.nmText)
                Spacer()
                Button { onClose() } label: {
                    Image(systemName: "xmark").font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.nmMuted)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Close mailboxes")
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    SectionHeader("Accounts")
                    accountRow(title: "All accounts", value: nil)
                    ForEach(accounts) { account in
                        accountRow(title: account.name, value: account.name)
                    }
                    SectionHeader("Mailboxes")
                    ForEach(mailboxes) { box in
                        mailboxRow(box, systemImage: "tray")
                    }
                    if !folders.isEmpty {
                        SectionHeader("Smart folders")
                        ForEach(folders) { box in
                            mailboxRow(box, systemImage: "bookmark", dots: true)
                        }
                    }
                    if canCompose {
                        SectionHeader("Outgoing")
                        outboxRow
                    }
                    SectionHeader("Tools")
                    toolRow("Contacts", systemImage: "person.2")
                    toolRow("Accounts", systemImage: "person.crop.circle")
                    toolRow("Settings", systemImage: "gearshape")
                }
            }
            syncFooter
        }
        .background(Color.nmBackground)
    }

    /// One line of sync state; tapping opens the sync and connection sheet.
    @ViewBuilder private var syncFooter: some View {
        Divider()
        Button {
            dismiss()
            onSync?()
        } label: {
            HStack(spacing: 8) {
                Circle().fill(syncFailed ? Color.nmError : Color.nmOK).frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(syncText).font(.system(size: 13))
                    .foregroundStyle(syncFailed ? Color.nmError : Color.nmMuted)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 11)).foregroundStyle(Color.nmFaint)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows sync and connection status")
    }

    private func accountRow(title: String, value: String?) -> some View {
        Button {
            onSelectAccount(value)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                InitialsAvatar(name: title, size: 26)
                Text(title).font(.system(size: 14)).foregroundStyle(Color.nmText)
                if value != nil {
                    Circle().fill(MailStyle.accountColor(title)).frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .nmSelectedPill(selectedAccount == value)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selectedAccount == value ? .isSelected : [])
    }

    /// Smart folders that are exactly one `tag:X` get that tag's colour as a dot.
    private func folderDot(_ box: Mailbox, enabled: Bool) -> Color? {
        guard enabled, let tag = TagChips.exactTag(inQuery: box.query) else { return nil }
        return TagBadge(name: tag, override: tagColors[tag]).swatch
    }

    private func mailboxRow(_ box: Mailbox, systemImage: String, dots: Bool = false) -> some View {
        let selected = box.query == currentQuery
        return Button {
            onChoose(box)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .foregroundStyle(selected ? Color.accentColor : Color.nmMuted)
                    .frame(width: 28)
                Text(box.name).font(.system(size: 14)).foregroundStyle(Color.nmText)
                Spacer()
                if let dot = folderDot(box, enabled: dots) {
                    Circle().fill(dot).frame(width: 9, height: 9).accessibilityHidden(true)
                }
                if let unread = counts[box.query], unread > 0 {
                    Text("\(unread)")
                        .font(.system(size: 13, weight: selected ? .semibold : .regular).monospacedDigit())
                        .foregroundStyle(selected ? Color.accentColor : Color.nmMuted)
                        .accessibilityLabel("\(unread) unread")
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .nmSelectedPill(selected)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var outboxRow: some View {
        Button {
            dismiss()
            onOutbox()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "tray.and.arrow.up")
                    .foregroundStyle(Color.nmMuted)
                    .frame(width: 28)
                Text("Drafts and outbox").font(.system(size: 14)).foregroundStyle(Color.nmText)
                Spacer()
                if reviewCount > 0 {
                    Text("\(reviewCount) to review")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.nmWarn)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.nmWarnSoft, in: Capsule())
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func toolRow(_ title: String, systemImage: String) -> some View {
        Button {
            dismiss()
            onSettings()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .foregroundStyle(Color.nmMuted)
                    .frame(width: 28)
                Text(title).font(.system(size: 14)).foregroundStyle(Color.nmText)
                Spacer()
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
