import Foundation

struct MailboxRow: Identifiable, Sendable {
    let id: String
    let message: MailSummary
    let count: Int?
    let unread: Bool
}

/// Search pages that all come from one database revision.
///
/// Pages from different revisions are never mixed: a row could appear twice or be
/// missed when mail moves between pages. `append` refuses such a page so the caller
/// restarts from the first page.
struct PagedResults {
    let threaded: Bool
    private(set) var rows: [MailboxRow] = []
    private(set) var skipped = 0
    private(set) var lastPage = -1
    private(set) var hasMore = false
    private(set) var revision: String?

    init(threaded: Bool) {
        self.threaded = threaded
    }

    /// Adds the next page. Returns false, leaving the results unchanged, when the page
    /// belongs to another revision or does not follow the last loaded page.
    mutating func append(_ snapshot: MailSnapshot) -> Bool {
        if let revision, revision != snapshot.revision { return false }
        guard snapshot.page.page == lastPage + 1 else { return false }
        revision = snapshot.revision
        let known = Set(rows.map(\.id))
        rows += Self.project(snapshot.page, threaded: threaded).filter { !known.contains($0.id) }
        skipped += snapshot.page.skipped
        lastPage = snapshot.page.page
        hasMore = (lastPage + 1) * snapshot.page.size < snapshot.page.total
        return true
    }

    /// Readable slots in server order. Unreadable slots keep their place in the page
    /// count but produce no row.
    static func project(_ page: MailPage, threaded: Bool) -> [MailboxRow] {
        let stats = Dictionary((page.threadStats ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return page.slots.compactMap { slot in
            guard slot.start >= 0, slot.start < slot.end, slot.end <= page.messages.count else { return nil }
            let message = page.messages[slot.start]
            let thread = threaded ? stats[message.threadId] : nil
            return MailboxRow(
                id: threaded ? message.threadId : message.id, message: message,
                count: thread?.messages,
                unread: thread.map { $0.unread > 0 } ?? message.tags.contains("unread")
            )
        }
    }
}

/// How many rows before the end of a mail list the next page starts loading.
enum MailboxPrefetch {
    static let distance = 25
}
