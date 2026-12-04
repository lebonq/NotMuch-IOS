import SwiftUI

/// Mailboxes and accounts, presented as a sheet from the inbox's leading button.
struct MailDrawer: View {
    let accounts: [AccountSummary]
    let mailboxes: [Mailbox]
    let folders: [Mailbox]
    let selectedAccount: String?
    let currentQuery: String
    let canCompose: Bool
    let reviewCount: Int
    let syncText: String
    let onSelectAccount: (String?) -> Void
    let onChoose: (Mailbox) -> Void
    let onOutbox: () -> Void
    let onSettings: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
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
                            mailboxRow(box, systemImage: "bookmark")
                        }
                    }
                    if canCompose {
                        outboxRow
                    }
                    SectionHeader("Tools")
                    toolRow("Contacts", systemImage: "person.2")
                    toolRow("Accounts", systemImage: "person.crop.circle")
                    toolRow("Settings", systemImage: "gearshape")
                }
            }
            .background(Color.nmBackground)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                StatusStrip(text: syncText, trailing: nil, ok: true)
            }
            .navigationTitle("Mailboxes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func accountRow(title: String, value: String?) -> some View {
        Button {
            onSelectAccount(value)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                InitialsAvatar(name: title, size: 28)
                Text(title).font(.system(size: 15)).foregroundStyle(Color.nmText)
                Spacer()
                if selectedAccount == value {
                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func mailboxRow(_ box: Mailbox, systemImage: String) -> some View {
        let selected = box.query == currentQuery
        return Button {
            onChoose(box)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .foregroundStyle(selected ? Color.accentColor : Color.nmMuted)
                    .frame(width: 28)
                Text(box.name).font(.system(size: 15)).foregroundStyle(Color.nmText)
                Spacer()
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(selected ? Color.nmAccentSoft : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
                Text("Drafts and outbox").font(.system(size: 15)).foregroundStyle(Color.nmText)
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
                Text(title).font(.system(size: 15)).foregroundStyle(Color.nmText)
                Spacer()
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
