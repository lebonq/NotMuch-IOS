import SwiftUI

// Sync and connection status: the models for GET /sync/status, the wording derived from them
// (kept free of views so it can be tested) and the sheet opened from the Inbox caption and the
// drawer footer.

struct SyncStatus: Decodable, Equatable {
    struct Outcome: Decodable, Equatable {
        let account: String
        var error: String?
        var status: String?
        /// RFC 3339 UTC; absent on older servers, and empty after a server restart until the next success.
        var lastSuccessAt: String?
        var finishedAt: String?

        var failed: Bool {
            if let error, !error.isEmpty { return true }
            return status == "failed" || status == "error"
        }
        var lastSuccess: Date? { SyncTime.parse(lastSuccessAt) }
        var finished: Date? { SyncTime.parse(finishedAt) }
    }

    let enabled: Bool
    let running: Bool
    var activeSource: String?
    var waiting: Int?
    var nextDueSeconds: Int?
    var meteredPaused: Bool?
    var error: String?
    var runId: String?
    var state: String?
    let outcomes: [Outcome]
    var configurationVersion: String?

    var failedAccounts: [String] { outcomes.filter(\.failed).map(\.account) }
    var hasFailure: Bool { !failedAccounts.isEmpty || !(error ?? "").isEmpty }
    func outcome(for account: String) -> Outcome? { outcomes.first { $0.account == account } }
}

struct SyncRequest: Encodable {
    let account: String?
    let expectedConfigVersion: String?
}

struct SyncCancelRequest: Encodable {
    let runId: String
}

enum SyncTime {
    /// Seconds-precision RFC 3339 such as `2026-12-08T10:00:00Z`; empty or malformed text is nil.
    static func parse(_ text: String?) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }
}

/// What the app knows about reaching the server.
enum SyncConnection: Equatable {
    case online
    case livePaused
    case offline(since: Date?)
    case unreachable
}

struct SyncLine: Equatable {
    let text: String
    let failed: Bool
}

enum SyncText {
    static func clock(_ date: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func lastSynced(
        _ date: Date, now: Date = Date(), timeZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        if now.timeIntervalSince(date) < 60 { return "Last synced just now" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        if calendar.isDate(date, inSameDayAs: now) {
            return "Last synced " + clock(date, timeZone: timeZone, locale: locale)
        }
        let day = DateFormatter()
        day.locale = locale
        day.timeZone = timeZone
        day.setLocalizedDateFormatFromTemplate("MMMd")
        return "Last synced " + day.string(from: date) + ", " + clock(date, timeZone: timeZone, locale: locale)
    }

    static func nextSync(seconds: Int) -> String {
        if seconds < 60 { return "next sync in under a minute" }
        let minutes = (seconds + 59) / 60
        if minutes >= 120 { return "next sync in \(minutes / 60) h" }
        return "next sync in \(minutes) min"
    }

    /// The overall state line of the sheet.
    static func overall(_ status: SyncStatus) -> String {
        if !status.enabled { return "Sync is off" }
        if status.running {
            if let source = status.activeSource, !source.isEmpty { return "Running \u{00B7} \(source)" }
            return "Running"
        }
        if status.meteredPaused == true { return "Paused on a metered connection" }
        if let waiting = status.waiting, waiting > 0 { return "Waiting \u{00B7} \(waiting) queued" }
        if let next = status.nextDueSeconds { return "Idle \u{00B7} " + nextSync(seconds: next) }
        return "Idle"
    }

    static func connection(_ state: SyncConnection, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        switch state {
        case .online: return "Online"
        case .livePaused: return "Online \u{00B7} live updates paused"
        case .offline(let since?): return "Offline since " + clock(since, timeZone: timeZone, locale: locale)
        case .offline(nil): return "Offline"
        case .unreachable: return "Server unreachable"
        }
    }

    /// Newest success reported by the server, else the app's own last refresh.
    static func lastSuccess(of status: SyncStatus?, fallback: Date?) -> Date? {
        let reported = status?.outcomes.compactMap(\.lastSuccess).max()
        return reported ?? fallback
    }

    /// The caption under the Inbox title. Failure only changes the text and tint, like desktop's red Sync state.
    static func caption(
        error: String?, offline: Bool, loading: Bool, liveWarning: Bool, syncFailed: Bool, lastSync: Date?,
        timeZone: TimeZone = .current, locale: Locale = .current
    ) -> (text: String, ok: Bool) {
        if let error { return (error, false) }
        if offline { return (loading ? "connecting\u{2026}" : "offline \u{00B7} saved on this iPhone", loading) }
        if liveWarning { return ("offline", false) }
        if syncFailed { return ("Sync failed", false) }
        if loading { return ("syncing\u{2026}", true) }
        if let lastSync { return ("synced " + clock(lastSync, timeZone: timeZone, locale: locale), true) }
        return ("ready", true)
    }

    /// The one-line footer of the drawer.
    static func footer(
        status: SyncStatus?, offline: Bool, lastSync: Date?,
        timeZone: TimeZone = .current, locale: Locale = .current
    ) -> SyncLine {
        if offline { return SyncLine(text: "Offline", failed: false) }
        if let status {
            if status.running {
                if let source = status.activeSource, !source.isEmpty {
                    return SyncLine(text: "Syncing \(source)\u{2026}", failed: false)
                }
                return SyncLine(text: "Syncing\u{2026}", failed: false)
            }
            let failed = status.failedAccounts
            if !failed.isEmpty { return SyncLine(text: "Sync failed: " + failed.joined(separator: ", "), failed: true) }
            if status.hasFailure { return SyncLine(text: "Sync failed", failed: true) }
        }
        if let last = lastSuccess(of: status, fallback: lastSync) {
            return SyncLine(text: "Synced " + clock(last, timeZone: timeZone, locale: locale), failed: false)
        }
        return SyncLine(text: status == nil ? "Ready" : "Sync idle", failed: false)
    }
}

struct SyncStatusSheet: View {
    let server: MailServer
    let canSync: Bool
    let connection: SyncConnection
    let accountNames: [String]
    let appLastSync: Date?
    let initial: SyncStatus?
    let onStatus: (SyncStatus) -> Void
    let onSessionExpired: (MailError) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var status: SyncStatus?
    @State private var error: String?
    @State private var unreachable = false
    @State private var busy = false

    private var shownConnection: SyncConnection { unreachable ? .unreachable : connection }

    private var rowNames: [String] {
        var names = accountNames
        for outcome in status?.outcomes ?? [] where !names.contains(outcome.account) { names.append(outcome.account) }
        return names
    }

    var body: some View {
        NavigationStack {
            List {
                if let error {
                    Text(error).foregroundStyle(Color.nmError).listRowBackground(Color.nmPanel)
                }
                Section(header: SectionHeader("Connection")) {
                    HStack {
                        Circle().fill(shownConnection == .online ? Color.nmOK : Color.nmWarn)
                            .frame(width: 8, height: 8).accessibilityHidden(true)
                        Text(SyncText.connection(shownConnection))
                    }
                }
                .listRowBackground(Color.nmPanel)
                Section(header: SectionHeader("Sync")) {
                    if let status {
                        HStack {
                            if status.running { ProgressView().controlSize(.small) }
                            Text(SyncText.overall(status))
                        }
                        if let failure = status.error, !failure.isEmpty {
                            Text(failure).font(.footnote).foregroundStyle(Color.nmError)
                        }
                    } else {
                        Text("Status not loaded").foregroundStyle(Color.nmMuted)
                    }
                    if canSync {
                        HStack {
                            Button { Task { await start(account: nil) } } label: { Text("Sync now").frame(minHeight: 44) }
                                .disabled(busy || status?.running == true)
                            Spacer()
                            if status?.running == true, status?.runId != nil {
                                Button(role: .destructive) { Task { await cancel() } } label: {
                                    Text("Cancel").frame(minHeight: 44)
                                }
                                .disabled(busy)
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .listRowBackground(Color.nmPanel)
                if !rowNames.isEmpty {
                    Section(header: SectionHeader("Mail accounts")) {
                        ForEach(rowNames, id: \.self) { name in accountRow(name) }
                    }
                    .listRowBackground(Color.nmPanel)
                }
            }
            .nmScreenBackground()
            .navigationTitle("Sync and connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .refreshable { await refresh() }
        }
        .task {
            if status == nil { status = initial }
            await refresh()
        }
        .task(id: status?.running) {
            // Poll only while a run is in progress and the sheet is open.
            guard status?.running == true else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { return }
                await refresh()
                if status?.running != true { return }
            }
        }
    }

    private func accountRow(_ name: String) -> some View {
        let outcome = status?.outcome(for: name)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle().fill(MailStyle.accountColor(name)).frame(width: 9, height: 9).accessibilityHidden(true)
                Text(name).font(.system(size: 15, weight: .semibold))
                Spacer()
                if canSync, status?.running != true {
                    Button { Task { await start(account: name) } } label: {
                        Text("Sync").frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .disabled(busy)
                }
            }
            if let outcome, outcome.failed {
                Text("Failed").font(.system(size: 13, weight: .medium)).foregroundStyle(Color.nmError)
                if let text = outcome.error, !text.isEmpty {
                    DisclosureGroup("Details") {
                        Text(text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    }
                    .font(.system(size: 13))
                }
            } else if let date = outcome?.lastSuccess ?? outcome?.finished {
                Text(SyncText.lastSynced(date)).font(.system(size: 13)).foregroundStyle(Color.nmMuted)
            } else {
                Text("Not synced yet").font(.system(size: 13)).foregroundStyle(Color.nmMuted)
            }
        }
        .padding(.vertical, 2)
    }

    @MainActor private func apply(_ fresh: SyncStatus) {
        status = fresh
        unreachable = false
        onStatus(fresh)
    }

    @MainActor private func refresh() async {
        do {
            apply(try await server.get(["sync", "status"]))
            error = nil
        } catch {
            if Task.isCancelled { return }
            present(error)
        }
    }

    @MainActor private func start(account: String?) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let input = SyncRequest(account: account, expectedConfigVersion: status?.configurationVersion)
            let (data, _) = try await server.request(
                ["sync"], method: "POST", body: MailServer.json(input),
                headers: ["Idempotency-Key": UUID().uuidString.lowercased()]
            )
            apply(try MailServer.decode(SyncStatus.self, from: data))
            error = nil
        } catch { present(error) }
    }

    @MainActor private func cancel() async {
        guard !busy, let runId = status?.runId else { return }
        busy = true
        defer { busy = false }
        do {
            _ = try await server.request(
                ["sync", "cancel"], method: "POST", body: MailServer.json(SyncCancelRequest(runId: runId)),
                headers: ["Idempotency-Key": UUID().uuidString.lowercased()]
            )
            apply(try await server.get(["sync", "status"]))
            error = nil
        } catch { present(error) }
    }

    @MainActor private func present(_ failure: Error) {
        if let failure = failure as? MailError, failure.expired { onSessionExpired(failure); return }
        if failure is URLError { unreachable = true }
        error = failure.localizedDescription
    }
}
