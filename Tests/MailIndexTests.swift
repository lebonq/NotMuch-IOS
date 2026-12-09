import Darwin
import Foundation
import XCTest
@testable import NotMuchRustIOS

final class MailIndexTests: XCTestCase {
    private let server = MailServer(origin: URL(string: "https://mail.example.test")!, token: "fixture")
    private func wire(_ json: String) throws -> MailIndexReply {
        try MailServer.decode(MailIndexReply.self, from: Data(json.utf8))
    }
    private func row(_ id: String, date: String, accounts: String = #"["Personal"]"#) -> String {
        """
        {"id":"\(id)","thread_id":"thread","sender":"sender@example.test","sender_name":"Sender",
         "subject":"\(id)","date":"\(date)","tags":["inbox","unread"],"accounts":\(accounts)}
        """
    }

    func testInterruptedSnapshotResumesAndPausingRejectsInFlightPage() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try wire("""
            {"status":"page","store":"first","cursor":"start","total":2,"next":"a",
             "messages":[\(row("a", date: "2020-01-01"))]}
            """)
        let second = try wire("""
            {"status":"page","store":"first","cursor":"start","total":2,
             "messages":[\(row("b", date: "2019-01-01", accounts: "[]"))]}
            """)
        let writer = MailIndex(root: root)
        let empty = try await writer.checkpoint(server)
        _ = try await writer.apply(first, server: server, expected: empty)
        let restarted = MailIndex(root: root)
        let partial = try await restarted.checkpoint(server)
        XCTAssertEqual(partial.next, "a")
        let hidden = try await restarted.page(server, scope: SearchScope(), offset: 0, limit: 1, edits: [])
        XCTAssertNil(hidden)
        _ = try await restarted.setMode(.paused, server: server)
        let late = try await restarted.apply(second, server: server, expected: partial)
        XCTAssertFalse(late)
        _ = try await restarted.setMode(.enabled, server: server)
        let resume = try await restarted.checkpoint(server)
        _ = try await restarted.apply(second, server: server, expected: resume)
        let page = try await restarted.page(server, scope: SearchScope(), offset: 1, limit: 1, edits: [])
        XCTAssertEqual(page?.rows.map(\.id), ["b"])
        let account = try await restarted.page(server, scope: SearchScope(query: "*", account: "Personal"), offset: 0, limit: 10, edits: [])
        XCTAssertEqual(account?.rows.map(\.id), ["a"])
        let queued = JournalEntry(id: "edit", path: ["tags"], ids: ["a"], add: ["later"], remove: ["inbox"],
            observed: [:], threads: [:], subjects: [:], label: "Archive", createdAt: Date(), store: "first")
        let inbox = try await restarted.page(server, scope: SearchScope(), offset: 0, limit: 10, edits: [queued])
        XCTAssertEqual(inbox?.rows.map(\.id), ["b"])
        let label = try await restarted.page(server, scope: SearchScope(query: "tag:later"), offset: 0, limit: 10, edits: [queued])
        XCTAssertEqual(label?.rows.map(\.id), ["a"])

        let live = try await restarted.checkpoint(server)
        let expired = try wire(#"{"status":"reset","store":"first"}"#)
        _ = try await restarted.apply(expired, server: server, expected: live)
        let retained = try await restarted.status(server)
        XCTAssertEqual(retained.saved, 2)
        let rebuilding = try await restarted.checkpoint(server)
        let replaced = try wire(#"{"status":"reset","store":"replacement"}"#)
        _ = try await restarted.apply(replaced, server: server, expected: rebuilding)
        let invalidated = try await restarted.status(server)
        XCTAssertEqual(invalidated.saved, 0)
        let cleared = try await restarted.setMode(.off, server: server)
        XCTAssertEqual(cleared.mode, .off)
        XCTAssertEqual(cleared.saved, 0)
    }
    func testHundredThousandSummaryStorageAndOldestPage() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = MailIndex(root: root)
        let total = 100_000
        let formatter = ISO8601DateFormatter()
        for offset in stride(from: 0, to: total, by: 200) {
            let entries = (offset..<offset + 200).map { number in
                row(String(format: "%06d", number),
                    date: formatter.string(from: Date(timeIntervalSince1970: Double(number))))
            }.joined(separator: ",")
            let nextID = String(format: "%06d", offset + 199)
            let next = offset + 200 < total ? #""\#(nextID)""# : "null"
            let reply = try wire("""
                {"status":"page","store":"fixture","cursor":"start","total":\(total),
                 "next":\(next),"messages":[\(entries)]}
                """)
            let checkpoint = try await index.checkpoint(server)
            _ = try await index.apply(reply, server: server, expected: checkpoint)
        }
        let status = try await index.status(server)
        XCTAssertEqual(status.saved, total)
        let oldest = try await index.page(server, scope: SearchScope(query: "*"), offset: total - 1, limit: 1, edits: [])
        XCTAssertEqual(oldest?.rows.map(\.id), ["000000"])
        var memory = rusage()
        XCTAssertEqual(getrusage(RUSAGE_SELF, &memory), 0)
        print("OfflineMailPerformance count=\(status.saved) storage_bytes=\(status.bytes) peak_rss_bytes=\(memory.ru_maxrss)")
        let cleared = try await index.setMode(.off, server: server)
        XCTAssertEqual(cleared.saved, 0)
        XCTAssertLessThan(cleared.bytes, status.bytes)
    }

}
