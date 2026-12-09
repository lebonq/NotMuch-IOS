import CryptoKit
import Foundation
import SQLite3

struct MailIndexEntry: Decodable, Sendable {
    let summary: MailSummary
    let accounts: [String]

    private enum Keys: String, CodingKey { case accounts }
    init(from decoder: Decoder) throws {
        summary = try MailSummary(from: decoder)
        accounts = try decoder.container(keyedBy: Keys.self).decode([String].self, forKey: .accounts)
    }
}

struct MailIndexReply: Decodable, Sendable {
    enum Status: String, Decodable, Sendable { case page, reset }
    struct Change: Decodable, Sendable {
        enum Kind: String, Decodable, Sendable { case upsert, remove }
        let kind: Kind
        let id: String
        let entry: MailIndexEntry?
        private enum Keys: String, CodingKey { case kind, id }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            kind = try fields.decode(Kind.self, forKey: .kind)
            id = try fields.decode(String.self, forKey: .id)
            entry = kind == .upsert ? try MailIndexEntry(from: decoder) : nil
        }
    }

    let status: Status
    let store: String
    let cursor: String?
    let total: Int?
    let next: String?
    let messages: [MailIndexEntry]?
    let more: Bool?
    let changes: [Change]?
}

enum MailIndexMode: Int, Sendable { case enabled, paused, off }

struct MailIndexStatus: Sendable {
    var mode: MailIndexMode = .enabled
    var saved = 0
    var downloaded = 0
    var total = 0
    var bytes = 0
    var synced: Date?
    var rebuilding = false
}

struct MailIndexCheckpoint: Equatable, Sendable {
    var mode: MailIndexMode = .enabled
    var generation = 0
    var store: String?
    var live: String?
    var staging: String?
    var next: String?
    var total = 0
    var synced: Date?
}

struct MailIndexPage: Sendable {
    let rows: [MailboxRow]
    let store: String
    let total: Int
}

/// Each actor operation opens a short-lived SQLite connection. Network
/// delivery runs outside the actor and every page commits with its checkpoint.
actor MailIndex {
    static let shared = MailIndex()
    private let root: URL

    init(root: URL = ConversationCache.base.appending(path: "MailList")) {
        self.root = root
    }

    private func file(_ server: MailServer) -> URL {
        let identity = server.origin.absoluteString + "\u{0}" + server.token
        let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appending(path: key + ".sqlite")
    }

    private func open(_ server: MailServer) throws -> MailIndexDB {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var folder = root
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try folder.setResourceValues(attributes)
        let db = try MailIndexDB(file(server))
        try db.run("""
            PRAGMA busy_timeout=5000;
            PRAGMA auto_vacuum=FULL;
            PRAGMA secure_delete=ON;
            CREATE TABLE IF NOT EXISTS checkpoint(
              singleton INTEGER PRIMARY KEY CHECK(singleton=1), mode INTEGER, generation INTEGER,
              store TEXT, live TEXT, staging TEXT, next TEXT, total INTEGER, synced INTEGER
            );
            INSERT OR IGNORE INTO checkpoint VALUES(1,0,0,NULL,NULL,NULL,NULL,0,NULL);
            CREATE TABLE IF NOT EXISTS summaries(
              staged INTEGER NOT NULL, id TEXT NOT NULL, date TEXT NOT NULL,
              sender TEXT NOT NULL, subject TEXT NOT NULL, accounts TEXT NOT NULL,
              tags TEXT NOT NULL, summary TEXT NOT NULL, PRIMARY KEY(staged,id)
            ) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS summary_date ON summaries(staged,date,id);
            """)
        return db
    }

    func checkpoint(_ server: MailServer) throws -> MailIndexCheckpoint {
        try checkpoint(open(server))
    }

    func status(_ server: MailServer) throws -> MailIndexStatus {
        guard FileManager.default.fileExists(atPath: file(server).path) else { return MailIndexStatus() }
        let db = try open(server)
        let state = try checkpoint(db)
        let saved = try db.count("SELECT count(*) FROM summaries WHERE staged=0")
        let staged = state.staging != nil
        let bytes = ["", "-journal", "-wal", "-shm"].reduce(0) { count, suffix in
            let url = URL(fileURLWithPath: file(server).path + suffix)
            return count + ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return try MailIndexStatus(mode: state.mode, saved: saved,
            downloaded: staged ? db.count("SELECT count(*) FROM summaries WHERE staged=1") : saved,
            total: state.total, bytes: bytes, synced: state.synced, rebuilding: staged)
    }

    func setMode(_ mode: MailIndexMode, server: MailServer) throws -> MailIndexStatus {
        let db = try open(server)
        try db.transaction {
            try db.execute("UPDATE checkpoint SET mode=?,generation=generation+1", [String(mode.rawValue)])
            if mode == .off {
                try db.run("""
                    DELETE FROM summaries;
                    UPDATE checkpoint SET store=NULL,live=NULL,staging=NULL,next=NULL,total=0,synced=NULL;
                    """)
            }
        }
        return try status(server)
    }

    /// Returns true if there is another page. Mode changes increment the
    /// generation, making an in-flight reply ineligible for publication.
    func apply(_ reply: MailIndexReply, server: MailServer, expected: MailIndexCheckpoint) throws -> Bool {
        try Task.checkCancellation()
        let db = try open(server)
        return try db.transaction {
            guard try checkpoint(db) == expected, expected.mode == .enabled else { return false }
            if reply.store != expected.store {
                try db.run("DELETE FROM summaries; UPDATE checkpoint SET synced=NULL;")
                try db.execute("UPDATE checkpoint SET store=?", [reply.store])
            }
            if reply.status == .reset {
                try db.run("""
                    DELETE FROM summaries WHERE staged=1;
                    UPDATE checkpoint SET live=NULL,staging=NULL,next=NULL,total=0;
                    """)
                return true
            }
            guard let cursor = reply.cursor, cursor != "" else { throw invalidPage }
            if let messages = reply.messages, let total = reply.total {
                guard expected.staging == nil || expected.staging == cursor else { throw invalidPage }
                for entry in messages { try upsert(entry, staged: true, db: db) }
                try db.execute("UPDATE checkpoint SET staging=?,next=?,total=?", [cursor, reply.next, String(total)])
                if reply.next != nil { return true }
                guard try db.count("SELECT count(*) FROM summaries WHERE staged=1") == total else { throw invalidPage }
                try db.run("DELETE FROM summaries WHERE staged=0; UPDATE summaries SET staged=0 WHERE staged=1;")
                try db.run("UPDATE checkpoint SET live=staging,staging=NULL,next=NULL,synced=unixepoch();")
                return true
            }
            guard let changes = reply.changes, let more = reply.more, expected.live != nil, expected.store == reply.store else {
                throw invalidPage
            }
            for change in changes {
                if let entry = change.entry { try upsert(entry, staged: false, db: db) }
                else { try db.execute("DELETE FROM summaries WHERE staged=0 AND id=?", [change.id]) }
            }
            try db.execute("UPDATE checkpoint SET live=?,synced=CASE WHEN CAST(? AS INTEGER)=1 THEN synced ELSE unixepoch() END",
                [cursor, more ? "1" : "0"])
            return more
        }
    }

    private var invalidPage: MailError { MailError("The server returned an incomplete offline mail list. Retry the download.") }

    private func checkpoint(_ db: MailIndexDB) throws -> MailIndexCheckpoint {
        var result = MailIndexCheckpoint()
        try db.query("SELECT mode,generation,store,live,staging,next,total,synced FROM checkpoint", []) { row in
            result = MailIndexCheckpoint(mode: MailIndexMode(rawValue: Int(row.int(0))) ?? .enabled,
                generation: Int(row.int(1)), store: row.text(2), live: row.text(3), staging: row.text(4),
                next: row.text(5), total: Int(row.int(6)), synced: row.text(7).map { _ in Date(timeIntervalSince1970: Double(row.int(7))) })
        }
        return result
    }

    private func upsert(_ entry: MailIndexEntry, staged: Bool, db: MailIndexDB) throws {
        let message = entry.summary
        try db.execute("INSERT OR REPLACE INTO summaries VALUES (?,?,?,?,?,?,?,?)", [
            staged ? "1" : "0", message.id, message.date ?? "", message.senderName, message.subject,
            try json(entry.accounts), try json(message.tags), try json(message)
        ])
    }

    private func json<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    func page(_ server: MailServer, scope: SearchScope, offset: Int, limit: Int, edits: [JournalEntry]) throws -> MailIndexPage? {
        var values: [String?] = [scope.account, scope.account]
        guard let filter = OfflineQuery.parse(scope.query).listFilter(values: &values) else {
            throw MailError("Connect to the server to run this search.")
        }
        guard FileManager.default.fileExists(atPath: file(server).path) else { return nil }
        let db = try open(server)
        let state = try checkpoint(db)
        guard let store = state.store, state.synced != nil else { return nil }
        try db.run("CREATE TEMP TABLE pending(id TEXT PRIMARY KEY, tags TEXT NOT NULL) WITHOUT ROWID;")
        var changes: [String: [JournalEntry]] = [:]
        for edit in edits where edit.store == store {
            for id in edit.ids { changes[id, default: []].append(edit) }
        }
        for (id, entries) in changes {
            var tags: [String]?
            try db.query("SELECT tags FROM summaries WHERE staged=0 AND id=?", [id]) { row in
                if let value = row.text(0) { tags = try JSONDecoder().decode([String].self, from: Data(value.utf8)) }
            }
            if let tags {
                let pending = entries.reduce(tags) { $1.apply(to: $0, of: id) }
                try db.execute("INSERT INTO pending VALUES (?,?)", [id, try json(pending)])
            }
        }
        let condition = """
            FROM summaries s LEFT JOIN pending p ON p.id=s.id WHERE s.staged=0
            AND (? IS NULL OR EXISTS (SELECT 1 FROM json_each(s.accounts) WHERE value=?)) AND (\(filter))
            """
        let order: String
        switch scope.order {
        case .date: order = "s.date DESC"
        case .correspondent: order = "s.sender COLLATE NOCASE ASC"
        case .subject: order = "s.subject COLLATE NOCASE ASC"
        }
        let total = try db.count("SELECT count(*) \(condition)", values)
        var rows: [MailboxRow] = []
        try db.query("SELECT s.summary,p.tags \(condition) ORDER BY \(order),s.id LIMIT ? OFFSET ?",
                     values + [String(limit), String(offset)]) { row in
            guard let data = row.text(0) else { throw invalidPage }
            let message = try JSONDecoder().decode(MailSummary.self, from: Data(data.utf8))
            let tags = try row.text(1).map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? message.tags
            let shown = MailSummary(id: message.id, threadId: message.threadId, subject: message.subject,
                sender: message.sender, senderName: message.senderName, date: message.date, tags: tags, snippet: nil)
            rows.append(MailboxRow(id: message.id, message: shown, count: nil, unread: tags.contains("unread")))
        }
        return MailIndexPage(rows: rows, store: store, total: total)
    }
}

extension OfflineQuery {
    fileprivate func listFilter(values: inout [String?]) -> String? {
        switch self {
        case .all: return "1"
        case .term(let field, let value):
            guard field == "tag" || field == "is", !value.isEmpty, !value.contains("*") else { return nil }
            values.append(value)
            return "EXISTS (SELECT 1 FROM json_each(COALESCE(p.tags,s.tags)) WHERE value=?)"
        case .not(let query):
            return query.listFilter(values: &values).map { "NOT (\($0))" }
        case .and(let left, let right), .or(let left, let right):
            guard let a = left.listFilter(values: &values), let b = right.listFilter(values: &values) else { return nil }
            if case .and = self { return "(\(a)) AND (\(b))" }
            return "(\(a)) OR (\(b))"
        case .unknown: return nil
        }
    }
}

private struct MailIndexRow {
    let statement: OpaquePointer
    func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
    func text(_ column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }
}

private final class MailIndexDB {
    let handle: OpaquePointer

    init(_ url: URL) throws {
        var database: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil)
        guard let database, code == SQLITE_OK else {
            if let database { sqlite3_close(database) }
            throw MailError("Could not open offline mail storage. Free space and retry.")
        }
        handle = database
    }

    deinit { sqlite3_close(handle) }

    private func failure() -> MailError {
        if sqlite3_errcode(handle) == SQLITE_FULL {
            return MailError("Offline mail ran out of storage. Free space and retry.")
        }
        return MailError("Offline mail storage error: \(String(cString: sqlite3_errmsg(handle)))")
    }

    func run(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    func query(_ sql: String, _ values: [String?], _ receive: (MailIndexRow) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let column = Int32(index + 1)
            let result = value?.withCString { sqlite3_bind_text(statement, column, $0, -1, transient) }
                ?? sqlite3_bind_null(statement, column)
            guard result == SQLITE_OK else { throw failure() }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return
            case SQLITE_ROW: try receive(MailIndexRow(statement: statement))
            default: throw failure()
            }
        }
    }

    func count(_ sql: String, _ values: [String?] = []) throws -> Int {
        var count = 0
        try query(sql, values) { count = Int($0.int(0)) }
        return count
    }

    func execute(_ sql: String, _ values: [String?]) throws {
        try query(sql, values) { _ in }
    }

    func transaction<T>(_ work: () throws -> T) throws -> T {
        try run("BEGIN IMMEDIATE")
        do {
            let result = try work()
            try run("COMMIT")
            return result
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }
}
