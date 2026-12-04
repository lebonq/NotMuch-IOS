import SwiftUI

struct ConversationReader: View {
    let server: MailServer
    let selected: MailSummary
    let tagColors: [String: String]

    @State private var conversation: MailConversation?
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(subject).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    if let error {
                        Text(error).foregroundStyle(.red)
                        Button("Retry") { Task { await load() } }
                    }
                    if let conversation {
                        if conversation.skipped > 0 {
                            Text("Unreadable messages: \(conversation.skipped)")
                                .foregroundStyle(.secondary)
                        }
                        if !conversation.messages.contains(where: { $0.id == selected.id }) {
                            Text("The selected message is no longer available.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(conversation.messages) { message in
                            ReaderCard(message: message, tagColors: tagColors, expanded: message.id == selected.id)
                                .id(message.id)
                        }
                    } else if error == nil {
                        ProgressView("Opening conversation")
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)
                .padding()
                .frame(maxWidth: .infinity)
            }
            .onChange(of: conversation != nil) { _, loaded in
                if loaded { scroll.scrollTo(selected.id, anchor: .top) }
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Conversation")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private var subject: String {
        let value = conversation?.subject ?? selected.subject
        return value.isEmpty ? "(No subject)" : value
    }

    @MainActor private func load() async {
        guard conversation == nil, !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            conversation = try await server.conversation(id: selected.threadId)
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

private struct ReaderCard: View {
    let message: OpenedMail
    let tagColors: [String: String]
    @State private var expanded: Bool
    @State private var showFullBody = false

    init(message: OpenedMail, tagColors: [String: String], expanded: Bool) {
        self.message = message
        self.tagColors = tagColors
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 12) {
                recipients
                if !message.summary.tags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(message.summary.tags, id: \.self) { tag in
                                TagBadge(name: tag, override: tagColors[tag])
                            }
                        }
                    }
                }
                ForEach(message.details.attachments) { attachment in
                    Label {
                        VStack(alignment: .leading) {
                            Text(attachment.name.isEmpty ? "Attachment" : attachment.name)
                            Text("\(attachment.mimeType) · \(attachment.size.formatted(.byteCount(style: .file)))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "paperclip")
                    }
                }
                Divider()
                if let failure = message.details.bodyError {
                    Text(failure).foregroundStyle(.red)
                }
                let body = showFullBody ? message.body : message.foldedBody
                if !body.isEmpty {
                    Text(body).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if message.details.bodyError == nil && message.hiddenLines == 0 {
                    Text("No message text").foregroundStyle(.secondary)
                }
                if message.hiddenLines > 0 {
                    Button(showFullBody ? "Hide quoted text" : "Show quoted text") {
                        showFullBody.toggle()
                    }
                }
            }
            .padding(.top, 12)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Text(String(sender.prefix(1)).uppercased())
                    .font(.subheadline.bold())
                    .frame(width: 34, height: 34)
                    .background(Color.accentColor.opacity(0.15), in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(sender).font(.headline)
                    if let date = message.summary.date {
                        Text(date).font(.caption).foregroundStyle(.secondary)
                    }
                    if !expanded && !message.foldedBody.isEmpty {
                        Text(message.foldedBody).font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .foregroundStyle(.primary)
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private var sender: String {
        let summary = message.summary
        if !summary.senderName.isEmpty { return summary.senderName }
        return summary.sender.isEmpty ? "Unknown sender" : summary.sender
    }

    @ViewBuilder private var recipients: some View {
        if !message.details.to.isEmpty || !message.details.cc.isEmpty {
            DisclosureGroup {
                if !message.summary.sender.isEmpty { Text("From: \(message.summary.sender)") }
                if !message.details.to.isEmpty { Text("To: \(message.details.to.joined(separator: ", "))") }
                if !message.details.cc.isEmpty { Text("Cc: \(message.details.cc.joined(separator: ", "))") }
            } label: {
                Text(message.details.to.isEmpty ? "Recipients" : "To: \(message.details.to.joined(separator: ", "))")
                    .lineLimit(1)
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
    }
}
