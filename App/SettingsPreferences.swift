import SwiftUI

// MARK: - Accent

/// The five accent colours of the app (`@AppStorage("accent-color")`, default teal).
enum AccentChoice: String, CaseIterable, Identifiable {
    case teal, blue, violet, amber, rose

    static let storageKey = "accent-color"
    static let `default` = AccentChoice.teal

    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    /// Parses the stored string; unknown or empty values fall back to teal.
    init(stored: String) { self = AccentChoice(rawValue: stored) ?? .teal }

    /// sRGB bytes of the shade used on a dark or light interface.
    func rgb(dark: Bool) -> (Int, Int, Int) {
        switch (self, dark) {
        case (.teal, true): return (0x67, 0xC9, 0xBE)
        case (.teal, false): return (0x00, 0x67, 0x60)
        case (.blue, true): return (110, 155, 255)
        case (.blue, false): return (36, 86, 196)
        case (.violet, true): return (196, 155, 255)
        case (.violet, false): return (108, 64, 180)
        case (.amber, true): return (242, 179, 91)
        case (.amber, false): return (138, 86, 0)
        case (.rose, true): return (242, 139, 145)
        case (.rose, false): return (170, 40, 60)
        }
    }

    private func uiColor(dark: Bool) -> UIColor {
        let (r, g, b) = rgb(dark: dark)
        return UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }

    /// Adapts to the current light or dark interface style.
    var color: Color {
        Color(uiColor: UIColor { traits in uiColor(dark: traits.userInterfaceStyle == .dark) })
    }
}

// MARK: - List start

/// Where the mail list opens (`@AppStorage("list-start")`).
enum ListStart: Equatable {
    case inbox
    case lastSearch
    case smartFolder(String)

    static let storageKey = "list-start"
    static let lastSearchQueryKey = "last-search-query"
    private static let folderPrefix = "smart-folder:"

    init(stored: String) {
        if stored == "last-search" { self = .lastSearch }
        else if stored.hasPrefix(Self.folderPrefix), stored.count > Self.folderPrefix.count {
            self = .smartFolder(String(stored.dropFirst(Self.folderPrefix.count)))
        } else { self = .inbox }
    }

    var stored: String {
        switch self {
        case .inbox: return "inbox"
        case .lastSearch: return "last-search"
        case .smartFolder(let name): return Self.folderPrefix + name
        }
    }
}

// MARK: - Composition preferences

/// Composition settings with the server defaults applied. Read by the compose screens;
/// `GET /preferences` → `composition`, decoded as `ComposeContent`.
struct CompositionPreferences: Equatable {
    var undoSendSeconds = 0
    var replyBelow = false
    var autosaveSeconds = 15
    var attachmentReminder = true
    var warnEmptySubject = true

    static let undoSendChoices: [(seconds: Int, label: String)] = [
        (0, "Off"), (5, "5 seconds"), (10, "10 seconds"), (30, "30 seconds"),
    ]
    static let autosaveChoices = [5, 10, 15, 30, 60, 120, 300]

    init() {}

    init(_ content: ComposeContent?) {
        undoSendSeconds = content?.undoSendSeconds ?? 0
        replyBelow = content?.replyBelow ?? false
        autosaveSeconds = content?.autosaveSeconds ?? 15
        attachmentReminder = content?.attachmentReminder ?? true
        warnEmptySubject = content?.warnEmptySubject ?? true
    }

    /// Fetches the current values; defaults when the server is unreachable.
    static func load(from server: MailServer) async -> CompositionPreferences {
        let document: MailPreferences? = try? await server.get(["preferences"])
        return CompositionPreferences(document?.composition)
    }

    /// Same labels as the desktop (`interval_label`).
    static func intervalLabel(_ seconds: Int) -> String {
        if seconds >= 3600 && seconds % 3600 == 0 { return "\(seconds / 3600) h" }
        if seconds >= 60 && seconds % 60 == 0 { return "\(seconds / 60) min" }
        return "\(seconds) s"
    }

    func patch(from saved: CompositionPreferences) -> CompositionPatch {
        CompositionPatch(
            autosaveSeconds: autosaveSeconds == saved.autosaveSeconds ? nil : autosaveSeconds,
            undoSendSeconds: undoSendSeconds == saved.undoSendSeconds ? nil : undoSendSeconds,
            replyBelow: replyBelow == saved.replyBelow ? nil : replyBelow,
            attachmentReminder: attachmentReminder == saved.attachmentReminder ? nil : attachmentReminder,
            warnEmptySubject: warnEmptySubject == saved.warnEmptySubject ? nil : warnEmptySubject
        )
    }
}

/// Body fragments of `PUT /preferences`: nil fields are omitted, so only changed keys are sent.
struct CompositionPatch: Encodable, Equatable {
    var autosaveSeconds: Int?
    var undoSendSeconds: Int?
    var replyBelow: Bool?
    var attachmentReminder: Bool?
    var warnEmptySubject: Bool?

    var isEmpty: Bool { self == CompositionPatch() }

    /// What "Reset settings" writes (core `CompositionConfig::default`).
    static let defaults = CompositionPatch(
        autosaveSeconds: 15, undoSendSeconds: 0, replyBelow: false,
        attachmentReminder: true, warnEmptySubject: true)
}

struct ReaderPatch: Encodable, Equatable {
    var remoteImages: String?
    var foldQuotes: Bool?
    var preferText: Bool?
    var markRead: String?
    var links: String?
    var senderAddress: Bool?

    var isEmpty: Bool { self == ReaderPatch() }

    static func diff(from saved: ReaderPreferences, to current: ReaderPreferences) -> ReaderPatch {
        ReaderPatch(
            remoteImages: current.remoteImages == saved.remoteImages ? nil : current.remoteImages,
            foldQuotes: current.foldQuotes == saved.foldQuotes ? nil : current.foldQuotes,
            preferText: current.preferText == saved.preferText ? nil : current.preferText,
            markRead: current.markRead == saved.markRead ? nil : current.markRead,
            senderAddress: current.senderAddress == saved.senderAddress ? nil : current.senderAddress
        )
    }

    /// What "Reset settings" writes (core reader defaults); trusted servers are left alone.
    static let defaults = ReaderPatch(
        remoteImages: "blocked", foldQuotes: false, preferText: false,
        markRead: "opened", links: "browser", senderAddress: false)
}

struct PreferencesPatch: Encodable, Equatable {
    var reader: ReaderPatch?
    var composition: CompositionPatch?

    var isEmpty: Bool { (reader?.isEmpty ?? true) && (composition?.isEmpty ?? true) }

    init(reader: ReaderPatch? = nil, composition: CompositionPatch? = nil) {
        self.reader = reader.flatMap { $0.isEmpty ? nil : $0 }
        self.composition = composition.flatMap { $0.isEmpty ? nil : $0 }
    }
}

// MARK: - Search

enum SettingsSection: String, CaseIterable {
    case server, lookAndFeel, composing, reading, sync, notifications, organisation, offline, contacts, backup

    /// Title plus the words people might type to find it.
    var keywords: [String] {
        switch self {
        case .server: return ["server", "sync now", "administrator"]
        case .lookAndFeel: return ["look and feel", "appearance", "theme", "dark", "light", "accent", "colour", "color", "list starts as", "start", "inbox"]
        case .composing: return ["composing", "undo send", "delay", "reply", "cursor", "quote", "autosave", "draft", "attachment reminder", "empty subject", "warn"]
        case .reading: return ["reading", "message format", "plain text", "fold", "quoted", "mark as read", "remote images", "sender address"]
        case .sync: return ["sync", "account", "synchronize"]
        case .notifications: return ["notifications", "alerts", "new mail"]
        case .organisation: return ["mail organisation", "labels", "tags", "colours", "smart folders", "moves"]
        case .offline: return ["offline", "download", "cache"]
        case .contacts: return ["contacts", "accounts", "identities", "sending", "people", "groups"]
        case .backup: return ["backup", "export", "reset", "restore", "defaults"]
        }
    }

    func matches(_ query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return needle.isEmpty || keywords.contains { $0.lowercased().contains(needle) }
    }

    static func visible(for query: String) -> Set<SettingsSection> {
        Set(allCases.filter { $0.matches(query) })
    }
}

// MARK: - Backup

enum SettingsBackup {
    static func fileName(date: Date, calendar: Calendar = Calendar(identifier: .gregorian)) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "notmuch-settings-%04d-%02d-%02d.json", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// `local` holds the device keys: `mail-appearance`, `accent-color`, `list-start`, `offline-policy`.
    static func document(serverPreferences: Data?, local: [String: Any], date: Date) throws -> Data {
        var root: [String: Any] = [
            "format": "notmuch-settings",
            "version": 1,
            "exported_at": ISO8601DateFormatter().string(from: date),
            "local": local,
        ]
        if let serverPreferences,
           let object = try? JSONSerialization.jsonObject(with: serverPreferences) {
            root["server_preferences"] = object
        }
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }
}
