import Foundation
import XCTest
@testable import NotMuchRustIOS

final class SyncStatusTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    private let gb = Locale(identifier: "en_GB")

    private func decode(_ json: String) throws -> SyncStatus {
        try MailServer.decode(SyncStatus.self, from: Data(json.utf8))
    }

    func testDecodesWithoutNewTimestamps() throws {
        let status = try decode("""
        {"enabled":true,"running":false,"active_source":null,"waiting":0,"next_due_seconds":300,
         "metered_paused":false,"error":null,"run_id":null,"state":"idle",
         "outcomes":[{"account":"work","error":null,"status":"ok"}]}
        """)
        XCTAssertEqual(status.outcomes.count, 1)
        XCTAssertNil(status.outcomes[0].lastSuccess)
        XCTAssertNil(status.outcomes[0].finished)
        XCTAssertFalse(status.hasFailure)
    }

    func testDecodesTimestampsAndEmptyLastSuccess() throws {
        let status = try decode("""
        {"enabled":true,"running":false,"waiting":0,"metered_paused":false,"outcomes":[
         {"account":"a","status":"ok","last_success_at":"2026-12-08T10:00:00Z","finished_at":"2026-12-08T10:00:05Z"},
         {"account":"b","status":"failed","error":"boom","last_success_at":""}]}
        """)
        XCTAssertEqual(status.outcomes[0].lastSuccess, Date(timeIntervalSince1970: 1_796_724_000))
        XCTAssertEqual(status.outcomes[0].finished, Date(timeIntervalSince1970: 1_796_724_005))
        XCTAssertNil(status.outcomes[1].lastSuccess)
        XCTAssertEqual(status.failedAccounts, ["b"])
    }

    func testCaptionStates() {
        let last = Date(timeIntervalSince1970: 1_796_724_120) // 10:02 UTC
        func caption(error: String? = nil, offline: Bool = false, loading: Bool = false, failed: Bool = false, last: Date? = nil) -> (text: String, ok: Bool) {
            SyncText.caption(error: error, offline: offline, loading: loading, liveWarning: false,
                             syncFailed: failed, lastSync: last, timeZone: utc, locale: gb)
        }
        XCTAssertEqual(caption().text, "ready")
        XCTAssertEqual(caption(last: last).text, "synced 10:02")
        XCTAssertTrue(caption(last: last).ok)
        XCTAssertEqual(caption(loading: true).text, "syncing\u{2026}")
        XCTAssertEqual(caption(failed: true, last: last).text, "Sync failed")
        XCTAssertFalse(caption(failed: true, last: last).ok)
        XCTAssertEqual(caption(offline: true).text, "offline \u{00B7} saved on this iPhone")
        XCTAssertEqual(caption(error: "bad").text, "bad")
    }

    func testFooterStates() throws {
        let idle = try decode(#"{"enabled":true,"running":false,"outcomes":[{"account":"work","last_success_at":"2026-12-08T14:02:00Z"}]}"#)
        let running = try decode(#"{"enabled":true,"running":true,"active_source":"work","outcomes":[]}"#)
        let failed = try decode(#"{"enabled":true,"running":false,"outcomes":[{"account":"perso","status":"failed","error":"x"}]}"#)
        func footer(_ status: SyncStatus?, offline: Bool = false) -> SyncLine {
            SyncText.footer(status: status, offline: offline, lastSync: nil, timeZone: utc, locale: gb)
        }
        XCTAssertEqual(footer(idle).text, "Synced 14:02")
        XCTAssertEqual(footer(running).text, "Syncing work\u{2026}")
        XCTAssertEqual(footer(failed), SyncLine(text: "Sync failed: perso", failed: true))
        XCTAssertEqual(footer(idle, offline: true).text, "Offline")
        XCTAssertEqual(footer(nil).text, "Ready")
    }

    func testOverallAndConnectionText() throws {
        XCTAssertEqual(try SyncText.overall(decode(#"{"enabled":true,"running":false,"next_due_seconds":290,"outcomes":[]}"#)),
                       "Idle \u{00B7} next sync in 5 min")
        XCTAssertEqual(try SyncText.overall(decode(#"{"enabled":true,"running":true,"active_source":"work","outcomes":[]}"#)),
                       "Running \u{00B7} work")
        XCTAssertEqual(try SyncText.overall(decode(#"{"enabled":true,"running":false,"metered_paused":true,"outcomes":[]}"#)),
                       "Paused on a metered connection")
        XCTAssertEqual(try SyncText.overall(decode(#"{"enabled":true,"running":false,"waiting":2,"outcomes":[]}"#)),
                       "Waiting \u{00B7} 2 queued")
        XCTAssertEqual(SyncText.connection(.offline(since: Date(timeIntervalSince1970: 1_796_724_120)), timeZone: utc, locale: gb),
                       "Offline since 10:02")
        XCTAssertEqual(SyncText.connection(.unreachable), "Server unreachable")
    }

    func testLastSyncedWording() {
        let now = Date(timeIntervalSince1970: 1_796_731_200) // 12:00 UTC
        XCTAssertEqual(SyncText.lastSynced(now.addingTimeInterval(-10), now: now, timeZone: utc, locale: gb), "Last synced just now")
        XCTAssertEqual(SyncText.lastSynced(Date(timeIntervalSince1970: 1_796_724_120), now: now, timeZone: utc, locale: gb),
                       "Last synced 10:02")
    }
}

final class LabelRuleAndPairingTests: XCTestCase {
    func testRuleRows() throws {
        let data = Data(#"{"work":[{"query":"from:ci@x","tag":"builds"},{"prefix":"[list]","tag":"lists"}],"perso":[]}"#.utf8)
        let rules = try LabelRule.decode(data)
        XCTAssertEqual(rules["work"]?[0].condition, "from:ci@x")
        XCTAssertEqual(rules["work"]?[0].effect, "adds builds")
        XCTAssertEqual(rules["work"]?[1].condition, "Subject starts with \"[list]\" (legacy)")
        XCTAssertEqual(rules["perso"]?.count, 0)
    }

    func testPairingGrantAndCountdown() throws {
        let json = #"{"code":"K7MP4QXD","url":"https://mail.example/#pair=K7MP4QXD","expires_at":"2026-12-08T10:05:00Z","qr_svg":"<svg/>"}"#
        let grant = try MailServer.decode(PairingGrant.self, from: Data(json.utf8))
        XCTAssertEqual(grant.qrPayload, "https://mail.example/#pair=K7MP4QXD")
        XCTAssertEqual(PairingFormat.displayCode(grant.code), "K7MP-4QXD")
        let expiry = try XCTUnwrap(grant.expires)
        XCTAssertEqual(PairingFormat.remaining(until: expiry, now: expiry.addingTimeInterval(-272)), "Expires in 4:32")
        XCTAssertEqual(PairingFormat.remaining(until: expiry, now: expiry.addingTimeInterval(-5)), "Expires in 0:05")
        XCTAssertEqual(PairingFormat.remaining(until: expiry, now: expiry), "Expired")
        XCTAssertNotNil(QRCode.image(for: grant.qrPayload))
    }
}
