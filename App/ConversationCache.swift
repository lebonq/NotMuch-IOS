import CryptoKit
import Foundation

/// What the period sync last left on this iPhone: the conversations it keeps (pinned) and
/// the server state it matched.
struct OfflineManifest: Codable, Equatable {
    struct Entry: Codable, Equatable {
        /// Changes when a message of the thread inside the period is added, removed or relabelled.
        var stamp: String
        /// Size of the saved conversation file.
        var bytes: Int
    }

    /// Pinned conversations by thread ID. They stay until they leave the period.
    var entries: [String: Entry] = [:]
    /// Database revision, period query and attachment choice of the last complete sync.
    var revision: String?
    var query: String?
    var attachments = false
}

/// Conversations and attachments saved on this iPhone, per server session.
///
/// Two kinds of conversation share one folder: those the period sync pins (kept while
/// they belong to the chosen period) and those opened recently, which are trimmed to the
/// newest `recentEntries` within `recentBytes`, attachments included.
actor ConversationCache {
    static let shared = ConversationCache()
    static let recentEntries = 50
    static let recentBytes = 25 * 1024 * 1024
    /// Larger attachments are never saved for offline reading.
    static let maxAttachmentBytes = 10 * 1024 * 1024

    private var invalidated: Set<String> = []
    /// Decoded saved conversations, reused while their file is unchanged.
    private var decoded: [URL: (date: Date, conversation: MailConversation)] = [:]
    /// Manifests in memory by session hash; `flush` writes them.
    private var manifests: [String: OfflineManifest] = [:]

    struct Usage {
        var conversations = 0
        var messages = 0
        var messageBytes = 0
        var attachments = 0
        var attachmentBytes = 0
    }

    func usage(session: String) throws -> Usage {
        let all = try files(session: session)
        let attachments = try attachmentFiles(session: session)
        var usage = Usage()
        usage.conversations = all.count
        usage.messageBytes = all.reduce(0) { $0 + $1.size }
        usage.attachments = attachments.count
        usage.attachmentBytes = attachments.reduce(0) { $0 + $1.size }
        for entry in all {
            if let cached = decoded[entry.url], cached.date == entry.date {
                usage.messages += cached.conversation.messages.count
            } else if let data = try? Data(contentsOf: entry.url),
                      let conversation = try? MailServer.decode(MailConversation.self, from: data) {
                usage.messages += conversation.messages.count
            }
        }
        return usage
    }

    /// Cache identities are per device session and notmuch database UUID.
    func observe(revision: String, session: String) throws {
        guard !invalidated.contains(hash(session)),
              let uuid = revision.split(separator: ":", maxSplits: 1).first.map(String.init) else { return }
        let previous = read(String.self, name: "database.json", session: session)
            ?? manifest(session: session).revision?.split(separator: ":", maxSplits: 1).first.map(String.init)
        if let previous, previous != uuid { try clear(session: session) }
        if previous != uuid || read(String.self, name: "database.json", session: session) == nil {
            try write(uuid, name: "database.json", session: session)
        }
    }

    // MARK: Conversations

    /// Saves a conversation the reader opened. A pinned conversation stays pinned; any other
    /// joins the recently opened ones.
    func store(_ data: Data, threadID: String, session: String) throws {
        guard !invalidated.contains(hash(session)) else { return }
        let pinned = manifest(session: session).entries[threadID] != nil
        guard pinned || data.count <= Self.recentBytes else {
            throw MailError("This conversation is too large to save offline.")
        }
        try writeConversation(data, threadID: threadID, session: session)
        if pinned {
            var current = manifest(session: session)
            current.entries[threadID]?.bytes = data.count
            manifests[hash(session)] = current
        }
        try trimRecent(session: session)
    }

    func hasConversation(threadID: String, session: String) -> Bool {
        FileManager.default.fileExists(atPath: file(threadID: threadID, session: session).path)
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

    // MARK: Period sync

    func manifest(session: String) -> OfflineManifest {
        let key = hash(session)
        if let cached = manifests[key] { return cached }
        let loaded = read(OfflineManifest.self, name: "manifest.json", session: session) ?? OfflineManifest()
        manifests[key] = loaded
        return loaded
    }

    /// Saves a conversation of the period and keeps it until it leaves the period.
    func pin(_ data: Data, threadID: String, stamp: String, session: String) throws {
        guard !invalidated.contains(hash(session)) else { return }
        try writeConversation(data, threadID: threadID, session: session)
        var current = manifest(session: session)
        current.entries[threadID] = .init(stamp: stamp, bytes: data.count)
        manifests[hash(session)] = current
    }

    /// Deletes conversations, with their attachments, and forgets their pins.
    func remove(threadIDs: [String], session: String) throws {
        var current = manifest(session: session)
        for threadID in threadIDs {
            current.entries[threadID] = nil
            let url = file(threadID: threadID, session: session)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            try removeAttachments(threadID: threadID, session: session)
        }
        manifests[hash(session)] = current
    }

    /// Without a period, pinned conversations become ordinary recent ones and are trimmed.
    func unpinAll(session: String) throws {
        manifests[hash(session)] = OfflineManifest()
        try flush(session: session)
        try trimRecent(session: session)
    }

    func setSyncState(revision: String?, query: String?, attachments: Bool, session: String) {
        var current = manifest(session: session)
        current.revision = revision
        current.query = query
        current.attachments = attachments
        manifests[hash(session)] = current
    }

    func flush(session: String) throws {
        guard !invalidated.contains(hash(session)) else { return }
        try write(manifest(session: session), name: "manifest.json", session: session)
    }

    /// Bytes a conversation's saved attachments take.
    func attachmentBytes(threadID: String, session: String) throws -> Int {
        let prefix = hash(threadID) + "_"
        return try attachmentFiles(session: session)
            .filter { $0.url.lastPathComponent.hasPrefix(prefix) }
            .reduce(0) { $0 + $1.size }
    }

    // MARK: Attachments

    func storeAttachment(_ data: Data, threadID: String, messageID: String, index: Int, session: String) throws {
        guard !invalidated.contains(hash(session)), data.count <= Self.maxAttachmentBytes else { return }
        let directory = attachmentDirectory(for: session)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: attachmentFile(threadID: threadID, messageID: messageID, index: index, session: session),
                       options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func attachment(threadID: String, messageID: String, index: Int, session: String) -> Data? {
        try? Data(contentsOf: attachmentFile(threadID: threadID, messageID: messageID, index: index, session: session))
    }

    func hasAttachment(threadID: String, messageID: String, index: Int, session: String) -> Bool {
        FileManager.default.fileExists(atPath: attachmentFile(threadID: threadID, messageID: messageID, index: index, session: session).path)
    }

    /// Indices of a message's attachments saved on this iPhone.
    func savedAttachments(threadID: String, messageID: String, session: String) -> Set<Int> {
        let prefix = hash(threadID) + "_" + hash(messageID) + "_"
        let names = (try? attachmentFiles(session: session).map(\.url.lastPathComponent)) ?? []
        return Set(names.filter { $0.hasPrefix(prefix) }.compactMap { Int($0.dropFirst(prefix.count)) })
    }

    /// Deletes the attachments of every pinned conversation, when attachments are turned off.
    func removePinnedAttachments(session: String) throws {
        for threadID in manifest(session: session).entries.keys {
            try removeAttachments(threadID: threadID, session: session)
        }
    }

    private func removeAttachments(threadID: String, session: String) throws {
        let prefix = hash(threadID) + "_"
        for entry in try attachmentFiles(session: session) where entry.url.lastPathComponent.hasPrefix(prefix) {
            try FileManager.default.removeItem(at: entry.url)
        }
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

    func storeMembership(_ membership: AccountMembership, session: String) throws {
        guard !invalidated.contains(hash(session)) else { return }
        try write(membership, name: "accounts.json", session: session)
    }

    func membership(session: String) -> AccountMembership? {
        read(AccountMembership.self, name: "accounts.json", session: session)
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
        try JSONEncoder().encode(value).write(to: directory.appending(path: name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func read<T: Decodable>(_ type: T.Type, name: String, session: String) -> T? {
        guard let data = try? Data(contentsOf: indexDirectory(for: session).appending(path: name)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    // MARK: Clearing

    func invalidate(session: String) throws {
        invalidated.insert(hash(session))
        try clear(session: session)
    }

    func clearContent(session: String) throws {
        decoded = [:]
        manifests[hash(session)] = nil
        let manifest = indexDirectory(for: session).appending(path: "manifest.json")
        let paths = [directory(for: session), attachmentDirectory(for: session), manifest]
        for url in paths where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    func clear(session: String) throws {
        try clearContent(session: session)
        UserDefaults.standard.removeObject(forKey: listingOrderKey(session))
        let index = indexDirectory(for: session)
        if FileManager.default.fileExists(atPath: index.path) {
            try FileManager.default.removeItem(at: index)
        }
    }

    // MARK: Files

    private func writeConversation(_ data: Data, threadID: String, session: String) throws {
        try FileManager.default.createDirectory(at: directory(for: session), withIntermediateDirectories: true)
        try data.write(to: file(threadID: threadID, session: session), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Keeps the newest recently opened conversations; pinned ones are not counted.
    private func trimRecent(session: String) throws {
        let pinned = Set(manifest(session: session).entries.keys.map(hash))
        var attachmentSizes: [String: Int] = [:]
        for entry in try attachmentFiles(session: session) {
            let owner = String(entry.url.lastPathComponent.prefix { $0 != "_" })
            attachmentSizes[owner, default: 0] += entry.size
        }
        var count = 0
        var bytes = 0
        for entry in try files(session: session) {
            let owner = entry.url.deletingPathExtension().lastPathComponent
            guard !pinned.contains(owner) else { continue }
            count += 1
            bytes += entry.size + attachmentSizes[owner, default: 0]
            if count > Self.recentEntries || bytes > Self.recentBytes {
                try FileManager.default.removeItem(at: entry.url)
                let prefix = owner + "_"
                for attachment in try attachmentFiles(session: session) where attachment.url.lastPathComponent.hasPrefix(prefix) {
                    try FileManager.default.removeItem(at: attachment.url)
                }
            }
        }
    }

    private func files(session: String) throws -> [(url: URL, date: Date, size: Int)] {
        try listing(directory(for: session))
    }

    private func attachmentFiles(session: String) throws -> [(url: URL, date: Date, size: Int)] {
        try listing(attachmentDirectory(for: session))
    }

    private func listing(_ root: URL) throws -> [(url: URL, date: Date, size: Int)] {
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

    private func attachmentFile(threadID: String, messageID: String, index: Int, session: String) -> URL {
        attachmentDirectory(for: session).appending(path: hash(threadID) + "_" + hash(messageID) + "_" + String(index))
    }

    private func directory(for session: String) -> URL {
        root(.conversations).appending(path: hash(session))
    }

    /// Listings, catalog and manifest live beside, not inside, the conversation folder,
    /// whose every file is a saved conversation.
    private func indexDirectory(for session: String) -> URL {
        root(.index).appending(path: hash(session))
    }

    private func attachmentDirectory(for session: String) -> URL {
        root(.attachments).appending(path: hash(session))
    }

    enum Folder: String, CaseIterable {
        case conversations = "Conversations", index = "Index", attachments = "Attachments"

        /// Where earlier versions kept it.
        var legacyName: String {
            switch self {
            case .conversations: return "NotMuchOffline"
            case .index: return "NotMuchOfflineIndex"
            case .attachments: return "NotMuchOfflineAttachments"
            }
        }
    }

    /// Application Support, which iOS never purges (Caches may be emptied when storage
    /// runs low, losing the chosen offline period). Excluded from backups: it is a copy of
    /// the server's mail.
    static let base = URL.applicationSupportDirectory.appending(path: "NotMuchOffline")
    private var prepared = false

    private func root(_ folder: Folder) -> URL {
        if !prepared {
            prepared = true
            Self.prepare()
        }
        return Self.base.appending(path: folder.rawValue)
    }

    /// Creates the folder, excludes it from backup and moves what earlier versions saved in
    /// Caches.
    static func prepare() {
        let manager = FileManager.default
        try? manager.createDirectory(at: base, withIntermediateDirectories: true)
        var url = base
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        for folder in Folder.allCases {
            let legacy = URL.cachesDirectory.appending(path: folder.legacyName)
            guard manager.fileExists(atPath: legacy.path) else { continue }
            let target = base.appending(path: folder.rawValue)
            if manager.fileExists(atPath: target.path) {
                try? manager.removeItem(at: legacy)
            } else if (try? manager.moveItem(at: legacy, to: target)) == nil {
                try? manager.removeItem(at: legacy)
            } else {
                // Readable by background refresh once the iPhone was unlocked after boot.
                let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
                if let files = manager.enumerator(at: target, includingPropertiesForKeys: nil) {
                    for case let file as URL in files {
                        try? manager.setAttributes(attributes, ofItemAtPath: file.path)
                    }
                }
            }
        }
    }

    private func hash(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
