import CryptoKit
import Foundation

actor ConversationCache {
    static let shared = ConversationCache()
    private var invalidated: Set<String> = []
    /// Decoded saved conversations, reused while their file is unchanged.
    private var decoded: [URL: (date: Date, conversation: MailConversation)] = [:]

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

    /// Every conversation saved on this iPhone, newest first. A file that cannot be read is
    /// skipped and counted, so one damaged copy does not hide the others.
    func saved(session: String) throws -> (conversations: [MailConversation], unreadable: Int) {
        var conversations: [MailConversation] = []
        var unreadable = 0
        var kept: [URL: (date: Date, conversation: MailConversation)] = [:]
        for entry in try files(session: session) {
            if let memo = decoded[entry.url], memo.date == entry.date {
                conversations.append(memo.conversation)
                kept[entry.url] = memo
                continue
            }
            do {
                let conversation = try MailServer.decode(MailConversation.self, from: Data(contentsOf: entry.url))
                conversations.append(conversation)
                kept[entry.url] = (entry.date, conversation)
            } catch {
                unreadable += 1
            }
        }
        decoded = kept
        return (conversations, unreadable)
    }

    // MARK: Listings and catalog for offline mailboxes

    /// Remembers which mail the server listed for a view. With `complete`, the listing
    /// replaces the remembered one; otherwise it is added in front of it.
    func remember(listing ids: [String], complete: Bool, key: String, session: String) throws {
        guard !invalidated.contains(hash(session)) else { return }
        var all = listings(session: session)
        var merged = ids
        if !complete {
            let fresh = Set(ids)
            merged += (all[key] ?? []).filter { !fresh.contains($0) }
        }
        all[key] = Array(merged.prefix(Self.maxRemembered))
        // Keep the most recently used views only.
        var order = UserDefaults.standard.stringArray(forKey: listingOrderKey(session)) ?? []
        order.removeAll { $0 == key }
        order.insert(key, at: 0)
        for stale in order.dropFirst(Self.maxListings) { all[stale] = nil }
        order = Array(order.prefix(Self.maxListings))
        UserDefaults.standard.set(order, forKey: listingOrderKey(session))
        try write(all, name: "listings.json", session: session)
    }

    func remembered(key: String, session: String) -> Set<String> {
        Set(listings(session: session)[key] ?? [])
    }

    func storeCatalog(_ catalog: OfflineCatalog, session: String) throws {
        guard !invalidated.contains(hash(session)) else { return }
        try write(catalog, name: "catalog.json", session: session)
    }

    func catalog(session: String) -> OfflineCatalog? {
        read(OfflineCatalog.self, name: "catalog.json", session: session)
    }

    private static let maxRemembered = 5000
    private static let maxListings = 40

    private func listings(session: String) -> [String: [String]] {
        read([String: [String]].self, name: "listings.json", session: session) ?? [:]
    }

    private func listingOrderKey(_ session: String) -> String { "offline-listing-order." + hash(session) }

    private func write<T: Encodable>(_ value: T, name: String, session: String) throws {
        let directory = indexDirectory(for: session)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: directory.appending(path: name), options: [.atomic, .completeFileProtection])
    }

    private func read<T: Decodable>(_ type: T.Type, name: String, session: String) -> T? {
        guard let data = try? Data(contentsOf: indexDirectory(for: session).appending(path: name)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    func invalidate(session: String) throws {
        invalidated.insert(hash(session))
        try clear(session: session)
    }

    func clear(session: String) throws {
        decoded = [:]
        UserDefaults.standard.removeObject(forKey: listingOrderKey(session))
        for url in [directory(for: session), indexDirectory(for: session)] where FileManager.default.fileExists(atPath: url.path) {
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

    /// Listings and catalog live beside, not inside, the conversation folder, whose every
    /// file is a saved conversation.
    private func indexDirectory(for session: String) -> URL {
        URL.cachesDirectory.appending(path: "NotMuchOfflineIndex").appending(path: hash(session))
    }

    private func hash(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
