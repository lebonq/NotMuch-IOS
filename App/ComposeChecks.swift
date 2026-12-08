import SwiftUI

// MARK: - Pre-send checks

/// What the user can do to resolve a confirmation question.
enum PreflightFix: Equatable {
    case addSubject
    case addAttachment

    var title: String {
        switch self {
        case .addSubject: "Add subject"
        case .addAttachment: "Add attachment"
        }
    }
}

struct PreflightFinding: Identifiable, Equatable {
    let message: String
    let blocking: Bool
    let fix: PreflightFix?
    var id: String { message }
}

/// Classifies `POST /drafts/{id}/preflight` questions the same way for the composer and the quick reply.
enum PreflightAssessment: Equatable {
    /// Nothing to ask: go to the normal review.
    case clear
    /// Only confirmations: the user may send anyway.
    case confirm([PreflightFinding])
    /// At least one blocking question: no send.
    case blocked([PreflightFinding])

    static func assess(_ questions: [Preflight.Question]) -> PreflightAssessment {
        let findings = questions.map {
            PreflightFinding(
                message: $0.message, blocking: $0.blocking ?? !$0.confirmation, fix: fix(for: $0.message)
            )
        }
        if findings.isEmpty { return .clear }
        return findings.contains(where: \.blocking) ? .blocked(findings) : .confirm(findings)
    }

    /// The server words its checks as "no subject" / "attached ... no files"; map them to actions.
    static func fix(for message: String) -> PreflightFix? {
        let text = message.lowercased()
        if text.contains("subject") { return .addSubject }
        if text.contains("attach") { return .addAttachment }
        return nil
    }

    var findings: [PreflightFinding] {
        switch self {
        case .clear: []
        case .confirm(let list), .blocked(let list): list
        }
    }
}

/// One pending confirmation, shown as a sheet.
struct SendCheck: Identifiable {
    let id = UUID()
    let assessment: PreflightAssessment
    let preflight: Preflight
}

/// "Before you send" sheet from the SendCheck mock. The safe path is the prominent button.
struct SendCheckSheet: View {
    let check: SendCheck
    let onBack: () -> Void
    let onFix: (PreflightFix) -> Void
    let onSend: () -> Void

    private var blocked: Bool {
        if case .blocked = check.assessment { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(blocked ? "This message can't be sent yet" : "Before you send")
                .font(.system(size: 18, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            ForEach(check.assessment.findings) { finding in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: finding.blocking ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(finding.blocking ? Color.nmError : Color.nmWarn)
                        Text(finding.message).font(.system(size: 15)).foregroundStyle(Color.nmText)
                    }
                    if let fix = finding.fix {
                        Button(fix.title) { onFix(fix) }
                            .font(.system(size: 14, weight: .medium))
                            .frame(minHeight: 44, alignment: .leading)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.nmWarnSoft, in: RoundedRectangle(cornerRadius: 10))
            }
            Spacer(minLength: 0)
            Button(action: onBack) {
                Text("Back to message").frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            if !blocked {
                Button(action: onSend) {
                    Text("Send anyway").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(16)
        .background(Color.nmBackground.ignoresSafeArea())
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Composition settings, pure helpers

/// Autosave interval from `composition.autosave_seconds`; 0 (or less) switches it off.
enum AutosavePolicy {
    static func interval(_ seconds: Int) -> Duration? {
        seconds > 0 ? .seconds(seconds) : nil
    }
}

/// The in-app undo banner follows the server's `undo_send_seconds`.
enum UndoWindow {
    /// Seconds the banner stays up: 0 means no banner (the server sends at once).
    static func bannerSeconds(setting: Int, cancellable: Bool) -> Int {
        cancellable ? max(setting, 0) : 0
    }

    static func remaining(until deadline: Date, now: Date = Date()) -> Int {
        max(Int(deadline.timeIntervalSince(now).rounded(.up)), 0)
    }
}

/// Reply body assembly for Settings > Composing > "Reply below".
enum ReplyBody {
    static func isReply(_ mode: String) -> Bool { mode.lowercased().hasPrefix("reply") }

    /// The server returns replies as "\n\n<attribution + quote>". With `below` the quote moves to the top
    /// and the writing space follows it; otherwise the body is untouched. Returns whether it moved.
    static func arrange(_ body: String, below: Bool) -> (body: String, below: Bool) {
        guard below, body.hasPrefix("\n\n") else { return (body, false) }
        let quoted = body.trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
        return (quoted + "\n\n", true)
    }

    /// Puts quick-reply text where the cursor would be: above the quote, or after it when `below`.
    static func insert(_ text: String, into body: String, below: Bool) -> String {
        if body.isEmpty { return text }
        return below ? body + text : text + body
    }
}

/// Why Send is disabled, shown beside the button. `nil` means it can be tapped.
enum SendGate {
    static func reason(
        busy: Bool, hasConflict: Bool, editable: Bool, status: String, recipients: String
    ) -> String? {
        if busy { return nil }
        if hasConflict { return "Resolve the conflict first" }
        if !editable { return "Already \(status)" }
        if recipients.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Add a recipient" }
        return nil
    }
}

/// Quick reply rules: what is sent, to whom, and when the Send button works.
enum QuickReplyRules {
    static func mode(replyAll: Bool) -> String { replyAll ? "reply_all" : "reply" }

    static func caption(name: String, address: String, replyAll: Bool) -> String {
        let who = name.trimmingCharacters(in: .whitespaces).isEmpty ? address : name
        return replyAll ? "Reply all, starting with \(who)" : "Reply to \(who)"
    }

    /// Reason Send cannot be used even with text; `nil` when only the text is missing or all is fine.
    static func blockedReason(offline: Bool, busy: Bool) -> String? {
        if offline { return "Replies need a connection" }
        return nil
    }

    static func canSend(text: String, offline: Bool, busy: Bool) -> Bool {
        !offline && !busy && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Chips and the text field wrap onto new rows; the last subview (the field) fills what is left of its row.
struct RecipientFlow: Layout {
    var spacing: CGFloat = 6
    var minimumField: CGFloat = 120

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        var frames: [CGRect] = []
        for (index, view) in subviews.enumerated() {
            var size = view.sizeThatFits(.unspecified)
            let isField = index == subviews.count - 1
            let wanted = isField ? max(size.width, minimumField) : min(size.width, width)
            if x > 0, x + wanted > width {
                x = 0; y += rowHeight + spacing; rowHeight = 0
            }
            size.width = isField ? max(width - x, minimumField) : wanted
            if width.isFinite { size.width = min(size.width, width) }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (CGSize(width: width.isFinite ? width : widest, height: y + rowHeight), frames)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews: subviews)
        for (view, frame) in zip(subviews, result.frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       proposal: ProposedViewSize(frame.size))
        }
    }
}

/// Bottom confirmation with a custom cancel title (the shared sheet always says "Cancel").
struct ComposeConfirmSheet: View {
    let title: String
    var message: String? = nil
    let primaryTitle: String
    let cancelTitle: String
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 20, weight: .bold)).foregroundStyle(Color.nmText)
            if let message {
                Text(message).font(.system(size: 14)).foregroundStyle(Color.nmMuted)
            }
            Button(action: onConfirm) {
                Text(primaryTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(Color.nmError, in: RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            Button(cancelTitle, action: onCancel)
                .font(.system(size: 16))
                .foregroundStyle(Color.nmMuted)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .padding(.horizontal, 20)
        .padding(.top, 24)
        .padding(.bottom, 8)
    }
}
