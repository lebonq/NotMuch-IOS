import SwiftUI

/// Compact reply field under the last message (QuickReply mock). It runs the composer pipeline:
/// reply draft, text at the cursor rule, save, pre-send checks, send, undo banner.
struct QuickReplyBar: View {
    let server: MailServer
    let message: OpenedMail
    let account: String?
    let offline: Bool
    let onSessionExpired: (MailError) -> Void
    /// Opens a saved draft in the full composer.
    let onOpenDraft: (String) -> Void
    /// Opens the plain composer when nothing was typed.
    let onCompose: (String, String) -> Void

    @FocusState private var focused: Bool
    @State private var text = ""
    @State private var replyAll = false
    @State private var busy = false
    @State private var error: String?
    @State private var prefs = CompositionPreferences()
    @State private var held: Draft?
    @State private var check: SendCheck?
    @State private var sent: Draft?
    @State private var undoDeadline: Date?
    @State private var expandAfterSheet = false

    private var expanded: Bool { focused || !text.isEmpty }

    private var caption: String {
        QuickReplyRules.caption(name: message.summary.senderName, address: message.summary.sender, replyAll: replyAll)
    }

    private var reason: String? { QuickReplyRules.blockedReason(offline: offline, busy: busy) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error {
                Text(error).font(.system(size: 13)).foregroundStyle(Color.nmError)
                if let held {
                    Button("Open draft") { onOpenDraft(held.id) }.font(.system(size: 13, weight: .medium))
                }
            }
            if let sent { sentRow(sent) }
            if let reason {
                Text(reason).font(.system(size: 12)).foregroundStyle(Color.nmMuted)
            }
            if expanded {
                Text(caption).font(.system(size: 12)).foregroundStyle(Color.nmMuted)
                    .accessibilityIdentifier("quick-reply-caption")
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField(expanded ? "Message" : "Reply to \(message.summary.senderName)\u{2026}",
                          text: $text, axis: .vertical)
                    .lineLimit(1...(expanded ? 5 : 1))
                    .font(.system(size: 15))
                    .focused($focused)
                    .disabled(busy || offline)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .frame(minHeight: 44)
                    // A light tint only: the field sits on the glass panel and must let the mail show through.
                    .background(Color.nmText.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityLabel("Quick reply")
                    .accessibilityIdentifier("quick-reply-field")
                if expanded {
                    Button { Task { await expand() } } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 44)
                    }
                    .disabled(busy || offline)
                    .accessibilityLabel("Open in composer")
                    Button { Task { await submit() } } label: {
                        Image(systemName: "paperplane.fill").frame(width: 44, height: 44)
                    }
                    .disabled(!QuickReplyRules.canSend(text: text, offline: offline, busy: busy))
                    .accessibilityLabel("Send quick reply")
                }
            }
            if expanded {
                Picker("Reply to", selection: $replyAll) {
                    Text("Reply").tag(false)
                    Text("Reply all").tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(busy)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        // A floating Liquid Glass panel inset like the action bar below it, so the mail stays
        // visible through it instead of being cut off by an opaque strip.
        .glassSurface(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
        .task { prefs = await CompositionPreferences.load(from: server) }
        .sheet(item: $check, onDismiss: afterSheet) { item in
            SendCheckSheet(
                check: item,
                onBack: { expandAfterSheet = true; check = nil },
                onFix: { _ in expandAfterSheet = true; check = nil },
                onSend: {
                    let draft = held
                    let preflight = item.preflight
                    check = nil
                    if let draft { Task { await deliver(draft, preflight) } }
                }
            )
            .nmSheetChrome()
        }
    }

    private func sentRow(_ draft: Draft) -> some View {
        HStack(spacing: 10) {
            if draft.cancellable {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let left = undoDeadline.map { UndoWindow.remaining(until: $0) }
                    Button(left.map { "Undo send (\($0) s)" } ?? "Undo send") { Task { await undo(draft) } }
                        .font(.system(size: 14, weight: .semibold))
                        .frame(minHeight: 44)
                        .disabled(busy)
                }
            } else {
                Label("Reply sent", systemImage: "checkmark")
                    .font(.system(size: 13)).foregroundStyle(Color.nmMuted)
            }
            Spacer()
        }
        .task(id: undoDeadline) {
            guard let deadline = undoDeadline else { return }
            try? await Task.sleep(for: .seconds(max(deadline.timeIntervalSinceNow, 0) + 0.5))
            guard !Task.isCancelled else { return }
            undoDeadline = nil
            if let latest: Draft = try? await server.get(["drafts", draft.id]) { sent = latest }
        }
    }

    private func afterSheet() {
        guard expandAfterSheet else { return }
        expandAfterSheet = false
        if let held { onOpenDraft(held.id); text = ""; self.held = nil }
    }

    /// Creates the reply draft holding the typed text, saved on the server.
    @MainActor private func makeDraft() async throws -> Draft {
        let target = ComposeTarget(
            mode: QuickReplyRules.mode(replyAll: replyAll), messageID: message.id, account: account
        )
        let latest = await CompositionPreferences.load(from: server)
        prefs = latest
        var draft = try await server.prepare(target).draft
        let arranged = ReplyBody.arrange(draft.fields.body, below: latest.replyBelow)
        draft.fields.body = ReplyBody.insert(
            text.trimmingCharacters(in: .whitespacesAndNewlines), into: arranged.body, below: arranged.below
        )
        return try await server.saveDraft(draft)
    }

    @MainActor private func expand() async {
        guard !busy else { return }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            onCompose(QuickReplyRules.mode(replyAll: replyAll), message.id)
            return
        }
        await run {
            let draft = try await makeDraft()
            text = ""
            focused = false
            onOpenDraft(draft.id)
        }
    }

    @MainActor private func submit() async {
        guard QuickReplyRules.canSend(text: text, offline: offline, busy: busy) else { return }
        await run {
            let draft = try await makeDraft()
            // The field empties only once the draft holds the text, so a double tap cannot send twice.
            held = draft
            text = ""
            focused = false
            do {
                let checked = try await server.preflight(draft)
                let assessment = PreflightAssessment.assess(checked.questions)
                if case .clear = assessment {
                    try await send(draft, checked)
                } else {
                    check = SendCheck(assessment: assessment, preflight: checked)
                }
            } catch {
                throw Self.afterDraftSaved(error)
            }
        }
    }

    /// The field is already empty when a check or the send fails, so say where the text is.
    /// A delivery that could not be confirmed is left as the server-side review text says:
    /// it may have been sent.
    static func afterDraftSaved(_ error: Error) -> Error {
        guard let failure = error as? MailError else {
            return MailError("Not sent. Your reply is saved as a draft. \(error.localizedDescription)")
        }
        if failure.expired || failure.code == "delivery_unconfirmed" { return failure }
        return MailError(
            "Not sent. Your reply is saved as a draft. \(failure.message)",
            status: failure.status, code: failure.code
        )
    }

    @MainActor private func deliver(_ draft: Draft, _ preflight: Preflight) async {
        await run {
            do { try await send(draft, preflight) } catch { throw Self.afterDraftSaved(error) }
        }
    }

    @MainActor private func send(_ draft: Draft, _ preflight: Preflight) async throws {
        let submitted = try await server.sendDraft(draft, preflight: preflight)
        let latest = await CompositionPreferences.load(from: server)
        let window = UndoWindow.bannerSeconds(setting: latest.undoSendSeconds, cancellable: submitted.cancellable)
        undoDeadline = window > 0 ? Date().addingTimeInterval(Double(window)) : nil
        sent = submitted
        held = nil
    }

    @MainActor private func undo(_ draft: Draft) async {
        await run {
            let back = try await server.cancelQueued(draft)
            undoDeadline = nil
            sent = nil
            held = back
            error = "Sending cancelled. The reply is back in your drafts."
        }
    }

    @MainActor private func run(_ action: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { try await action() }
        catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure); return }
            self.error = error.localizedDescription
        }
    }
}
