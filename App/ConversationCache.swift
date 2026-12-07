import CryptoKit
import SwiftUI

actor ConversationCache {
    static let shared = ConversationCache()
    private var invalidated: Set<String> = []

    /// Limits come from the offline policy saved for this session; recent-50 / 25 MB by default.
    func setLimits(entries: Int, bytes: Int, session: String) throws {
        UserDefaults.standard.set([entries, bytes], forKey: limitsKey(session))
    }

    func usage(session: String) throws -> (count: Int, bytes: Int) {
        let all = try files(session: session)
        return (all.count, all.reduce(0) { $0 + $1.size })
    }

    private func limits(session: String) -> (entries: Int, bytes: Int) {
        if let saved = UserDefaults.standard.array(forKey: limitsKey(session)) as? [Int], saved.count == 2 {
            return (saved[0], saved[1])
        }
        return (OfflinePolicy.recentEntries, OfflinePolicy.recentBytes)
    }

    private func limitsKey(_ session: String) -> String { "offline-limits." + hash(session) }

    func store(_ data: Data, threadID: String, session: String) throws {
        guard !invalidated.contains(hash(session)) else { return }
        let maxEntries = limits(session: session).entries
        let maxBytes = limits(session: session).bytes
        guard data.count <= maxBytes else { throw MailError("This conversation is too large to save offline.") }
        let directory = directory(for: session)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = file(threadID: threadID, session: session)
        try data.write(to: url, options: [.atomic, .completeFileProtection])

        var retainedBytes = 0
        for (index, entry) in try files(session: session).enumerated() {
            retainedBytes += entry.size
            if index >= maxEntries || retainedBytes > maxBytes {
                try FileManager.default.removeItem(at: entry.url)
            }
        }
    }

    func read(threadID: String, session: String) throws -> MailConversation? {
        let url = file(threadID: threadID, session: session)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try MailServer.decode(MailConversation.self, from: Data(contentsOf: url))
    }

    func recent(session: String) throws -> [MailConversation] {
        try files(session: session).map { try MailServer.decode(MailConversation.self, from: Data(contentsOf: $0.url)) }
    }

    func invalidate(session: String) throws {
        invalidated.insert(hash(session))
        try clear(session: session)
    }

    func clear(session: String) throws {
        let url = directory(for: session)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func files(session: String) throws -> [(url: URL, date: Date, size: Int)] {
        let root = directory(for: session)
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))
            .map { url in
                let values = try url.resourceValues(forKeys: keys)
                return (url: url, date: values.contentModificationDate ?? .distantPast, size: values.fileSize ?? 0)
            }
            .sorted { $0.date > $1.date }
    }

    private func file(threadID: String, session: String) -> URL {
        directory(for: session).appending(path: hash(threadID) + ".json")
    }

    private func directory(for session: String) -> URL {
        URL.cachesDirectory.appending(path: "NotMuchOffline").appending(path: hash(session))
    }

    private func hash(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct OfflineCopiesView: View {
    let server: MailServer
    let tagColors: [String: String]

    @State private var conversations: [MailConversation] = []
    @State private var error: String?
    @State private var loaded = false
    @State private var confirmClear = false

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            if !loaded { ProgressView() }
            else if conversations.isEmpty && error == nil {
                ContentUnavailableView("No saved conversations", systemImage: "tray")
            }
            ForEach(conversations) { conversation in
                if let message = conversation.messages.last?.summary {
                    NavigationLink(conversation.subject.isEmpty ? "(No subject)" : conversation.subject) {
                        ConversationReader(
                            server: server, selected: message, tagColors: tagColors,
                            onSessionExpired: { _ in }, onCompose: nil, cached: conversation
                        )
                    }
                }
            }
        }
        .navigationTitle("Offline copies")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .toolbar {
            Button("Clear", role: .destructive) { confirmClear = true }.disabled(conversations.isEmpty)
        }
        .confirmationDialog("Clear saved conversations from this iPhone?", isPresented: $confirmClear) {
            Button("Clear offline copies", role: .destructive) {
                Task {
                    do {
                        try await ConversationCache.shared.clear(session: server.token)
                        await load()
                    } catch { self.error = error.localizedDescription }
                }
            }
        }
    }

    @MainActor private func load() async {
        error = nil
        defer { loaded = true }
        do { conversations = try await ConversationCache.shared.recent(session: server.token) }
        catch { self.error = error.localizedDescription }
    }
}
