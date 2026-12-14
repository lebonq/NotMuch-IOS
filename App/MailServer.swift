import Foundation
import Security
import os

struct MailServer: Codable, Sendable {
    static let cookieName = "__Host-notmuch-session"
    let origin: URL
    let token: String

    static func address(_ input: String, scanning: Bool = false) throws -> URL {
        guard var parts = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil,
              parts.path.isEmpty || parts.path == "/",
              scanning || parts.fragment == nil else {
            throw MailError("Enter the HTTPS address of your NotMuch Rust server.")
        }
        parts.scheme = "https"
        if parts.port == 443 { parts.port = nil }
        parts.path = ""
        parts.fragment = nil
        guard let url = parts.url else { throw MailError("The server address is invalid.") }
        return url
    }

    static func pairingCode(_ input: String) throws -> String {
        let compact = input.filter { !$0.isWhitespace && $0 != "-" }
        let alphabet = "23456789ABCDEFGHJKMNPQRSTVWXYZ"
        guard compact.utf8.count == 8,
              compact.utf8.allSatisfy({ $0.isASCII && alphabet.utf8.contains($0.asciiUppercase) }) else {
            throw MailError("Enter the eight-character pairing code shown by the server.")
        }
        return compact.uppercased()
    }

    static func pair(origin: URL, code: String) async throws -> MailServer {
        var request = URLRequest(url: origin.appending(path: "api/v1/session"))
        request.httpMethod = "POST"
        request.setValue(origin.absoluteString, forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["pairing_code": code])
        let (_, response) = try await send(request)
        switch response.statusCode {
        case 204: break
        case 401: throw MailError("The pairing code was rejected. Generate a new code and use the same Tailscale login.")
        default: throw responseError(response.statusCode)
        }

        guard let header = response.value(forHTTPHeaderField: "Set-Cookie"),
              let cookie = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: origin)
                  .first(where: { $0.name == cookieName && $0.isSecure }),
              cookie.value.utf8.count == 64,
              cookie.value.utf8.allSatisfy({ "0123456789abcdefABCDEF".utf8.contains($0) }) else {
            throw MailError("The server did not return a valid session. Generate a new pairing code and try again.")
        }
        return MailServer(origin: origin, token: cookie.value)
    }

    func search(_ scope: SearchScope, page: Int, size: Int) async throws -> MailSnapshot {
        var query: [URLQueryItem] = [
            .init(name: "q", value: scope.query),
            .init(name: "size", value: String(size)),
            .init(name: "page", value: String(page)),
            .init(name: "threaded", value: String(scope.threaded)),
            .init(name: "order", value: scope.order.rawValue)
        ]
        if let account = scope.account { query.append(.init(name: "account", value: account)) }
        let (data, response) = try await request(["search"], query: query)
        guard let revision = response.value(forHTTPHeaderField: "X-Db-Revision"), !revision.isEmpty else {
            throw MailError("The server did not return a database revision. Update the server and retry.")
        }
        return try MailSnapshot(page: Self.decode(MailPage.self, from: data), revision: revision)
    }

    func conversation(id: String) async throws -> (MailConversation, Data, String?) {
        let (data, response) = try await request(["threads", id])
        return (
            try Self.decode(MailConversation.self, from: data), data,
            response.value(forHTTPHeaderField: "X-Db-Revision")
        )
    }

    /// Tag names are dictionary keys: read them without the snake-case key strategy,
    /// which would rewrite a tag such as `to_do`.
    func tagColors() async throws -> [String: String] { try await tagPreferences().colors }

    /// `tag_colors` and `hidden_tags` from one preferences read.
    func tagPreferences() async throws -> (colors: [String: String], hidden: Set<String>) {
        let (data, _) = try await request(["preferences"])
        guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MailError("The server returned a response this app could not read. Check server compatibility.")
        }
        let colors = (document["tag_colors"] as? [String: String]) ?? (document["custom_tags"] as? [String: String])
        return (colors ?? [:], Set((document["hidden_tags"] as? [String]) ?? []))
    }

    func get<T: Decodable>(_ path: [String]) async throws -> T {
        let (data, _) = try await request(path)
        return try Self.decode(T.self, from: data)
    }

    func request(
        _ path: [String], query: [URLQueryItem] = [], method: String = "GET",
        body: Data? = nil, headers: [String: String] = [:]
    ) async throws -> (Data, HTTPURLResponse) {
        let request = try authenticatedRequest(path, query: query, method: method, body: body, headers: headers)
        let (data, response) = try await Self.send(request)
        try Self.validate(response, data: data)
        return (data, response)
    }

    /// Follows the live stream: `receive` gets each database revision and
    /// `newMail` each server-authorized new-mail announcement.
    func watchRevisions(
        newMail: () async -> Void = {}, _ receive: (String) async -> Void
    ) async throws {
        let request = try authenticatedRequest(["events"], headers: ["Accept": "text/event-stream"])
        let (bytes, response) = try await Self.transport.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw MailError("Invalid live update response.") }
        try Self.validate(http, data: Data())
        var event: String?
        var id: String?
        for try await line in bytes.lines {
            try Task.checkCancellation()
            if line.hasPrefix("event: ") { event = String(line.dropFirst(7)) }
            if line.hasPrefix("id: ") { id = String(line.dropFirst(4)) }
            // AsyncBytes.lines omits blank lines. The server emits one data line per event.
            if line.hasPrefix("data: ") {
                if event == "revision", let id { await receive(id) }
                if event == "new_mail" { await newMail() }
                if event == "unavailable" { throw MailError("The server database is temporarily unavailable.") }
                event = nil
                id = nil
            }
        }
        throw MailError("The live update connection ended.")
    }

    private func authenticatedRequest(
        _ path: [String], query: [URLQueryItem] = [], method: String = "GET",
        body: Data? = nil, headers: [String: String] = [:]
    ) throws -> URLRequest {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let segments = try path.map { part in
            guard !part.isEmpty, part != ".", part != "..",
                  let encoded = part.addingPercentEncoding(withAllowedCharacters: unreserved) else {
                throw MailError("The server resource identifier is invalid.")
            }
            return encoded
        }
        var components = URLComponents()
        components.percentEncodedPath = "/api/v1/" + segments.joined(separator: "/")
        if !query.isEmpty {
            components.queryItems = query
            // Form-style query decoding at the server treats a bare plus as space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url(relativeTo: origin) else {
            throw MailError("The server request URL is invalid.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("\(Self.cookieName)=\(token)", forHTTPHeaderField: "Cookie")
        if method != "GET" { request.setValue(origin.absoluteString, forHTTPHeaderField: "Origin") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw MailError("The server returned a response this app could not read. Check server compatibility.")
        }
    }

    private static func validate(_ response: HTTPURLResponse, data: Data) throws {
        if response.statusCode == 401 {
            throw MailError("Your session expired. Pair with the server again.", expired: true)
        }
        guard (200..<300).contains(response.statusCode) else {
            if let failure = MailError.server(data, status: response.statusCode) { throw failure }
            throw responseError(response.statusCode)
        }
    }

    private static let transport: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        #if DEBUG
        if UIFixtureMode.isActive { config.protocolClasses = [UIFixtureProtocol.self] }
        #endif
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    private static func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await transport.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MailError("The server did not return an HTTP response.")
        }
        return (data, http)
    }

    private static func responseError(_ status: Int) -> MailError {
        switch status {
        case 300..<400: return MailError("The server redirected the request. Enter its final HTTPS address.")
        case 403: return MailError("The server denied access. Check that your iPhone is connected to Tailscale with an allowed login.", status: 403)
        default: return MailError("The server returned HTTP \(status).", status: status)
        }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private extension UInt8 {
    var isASCII: Bool { self < 128 }
    var asciiUppercase: UInt8 { (97...122).contains(self) ? self - 32 : self }
}



struct SearchScope: Equatable, Sendable {
    var query = "tag:inbox"
    var account: String?
    var threaded = false
    var order: SearchOrder = .date
}

enum SearchOrder: String, CaseIterable, Sendable {
    case date, correspondent, subject
}

struct MailSnapshot {
    let page: MailPage
    let revision: String
}

struct MailPage: Decodable {
    let page: Int
    let size: Int
    let total: Int
    let slots: [SearchSlot]
    let threadStats: [ThreadStats]?
    let skipped: Int
    let messages: [MailSummary]
}

struct SearchSlot: Decodable {
    let start: Int
    let end: Int
}

struct ThreadStats: Decodable, Identifiable {
    let threadId: String
    let messages: Int
    let unread: Int
    var id: String { threadId }
}

struct AccountSummary: Codable, Identifiable {
    let name: String
    var id: String { name }
}

struct Mailbox: Codable, Identifiable {
    let name: String
    let query: String
    var id: String { name }
}

struct SmartFolders: Decodable {
    let folders: [Mailbox]
}

struct MailCapabilities: Codable {
    struct Limits: Codable {
        let searchPageSize: Int
        let queryBytes: Int
    }

    let apiVersion: Int
    let schemaVersion: Int
    let features: [String]
    let actions: [String]
    let permissions: [String]
    let limits: Limits
}

struct MailSummary: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let threadId: String
    let subject: String
    let sender: String
    let senderName: String
    let date: String?
    let tags: [String]
    let snippet: String?
}

struct MailConversation: Decodable, Identifiable {
    let id: String
    let subject: String
    let skipped: Int
    let messages: [OpenedMail]
}

struct OpenedMail: Decodable, Identifiable {
    let summary: MailSummary
    let body: String
    let foldedBody: String
    let hiddenLines: Int
    let details: MailDetails
    let hasHtml: Bool

    var id: String { summary.id }

    private enum CodingKeys: String, CodingKey {
        case body, foldedBody, hiddenLines, details, hasHtml
    }

    init(from decoder: Decoder) throws {
        summary = try MailSummary(from: decoder)
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        body = try fields.decode(String.self, forKey: .body)
        foldedBody = try fields.decode(String.self, forKey: .foldedBody)
        hiddenLines = try fields.decode(Int.self, forKey: .hiddenLines)
        details = try fields.decode(MailDetails.self, forKey: .details)
        hasHtml = try fields.decodeIfPresent(Bool.self, forKey: .hasHtml) ?? false
    }

    private init(summary: MailSummary, from other: OpenedMail) {
        self.summary = summary
        body = other.body
        foldedBody = other.foldedBody
        hiddenLines = other.hiddenLines
        details = other.details
        hasHtml = other.hasHtml
    }

    /// The same message with other labels (changes waiting to reach the server).
    func with(summary: MailSummary) -> OpenedMail {
        OpenedMail(summary: summary, from: self)
    }
}

struct MailDetails: Decodable {
    let to: [String]
    let cc: [String]
    let bodyError: String?
    let attachments: [MailAttachment]
    let hasUnsubscribe: Bool?
    /// Added by newer servers; nil on older servers and in offline copies saved before they existed.
    let messageId: String?
    let inReplyTo: String?
    let listId: String?
    let replyTo: [String]?
    let authHeaders: [AuthHeader]?
}

/// One `Authentication-Results` header as the server parsed it.
struct AuthHeader: Decodable, Hashable {
    let authservId: String?
    let results: [AuthResult]
    let raw: String?
}

struct AuthResult: Decodable, Hashable {
    let method: String
    let result: String
    let domain: String?
}

struct MailAttachment: Decodable, Identifiable {
    let index: Int
    let name: String
    let mimeType: String
    let size: Int

    var id: Int { index }
}

struct MailError: LocalizedError {
    let message: String
    let expired: Bool
    let status: Int?
    /// Machine-readable server code, such as `mail_selection_changed`.
    let code: String?
    /// JSON of the server's current resource sent with a conflict, such as the latest draft.
    let current: Data?

    init(_ message: String, expired: Bool = false, status: Int? = nil, code: String? = nil, current: Data? = nil) {
        self.message = message
        self.expired = expired
        self.status = status
        self.code = code
        self.current = current
    }

    var errorDescription: String? { message }

    var isConflict: Bool { status == 409 }
    /// The resource changed since it was read: a conflict (409) or a failed `If-Match` (412).
    var isStale: Bool { status == 409 || status == 412 }
    var selectionChanged: Bool { isConflict && code == "mail_selection_changed" }

    /// Reads the API error document `{error, code?, current?}`.
    static func server(_ data: Data, status: Int) -> MailError? {
        guard let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = document["error"] as? String else { return nil }
        let current = document["current"].flatMap { value -> Data? in
            guard JSONSerialization.isValidJSONObject(value) else { return nil }
            return try? JSONSerialization.data(withJSONObject: value)
        }
        return MailError(message, status: status, code: document["code"] as? String, current: current)
    }
}

enum KeychainReadOutcome: Equatable {
    case found, empty, failure

    static func classify(_ status: OSStatus) -> KeychainReadOutcome {
        switch status {
        case errSecSuccess: return .found
        case errSecItemNotFound, errSecMissingEntitlement: return .empty
        default: return .failure
        }
    }
}

enum SessionStore {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "org.notmuchrust.ios",
        kSecAttrAccount as String: "mail-session"
    ]

    static func load() throws -> MailServer? {
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        switch KeychainReadOutcome.classify(status) {
        case .empty:
            if status == errSecMissingEntitlement {
                Logger(subsystem: "org.notmuchrust.ios", category: "keychain")
                    .notice("Keychain unavailable (missing entitlement, \(status)); treating as no saved session.")
            }
            return nil
        case .failure: try check(status)
        case .found: break
        }
        guard let data = item as? Data else { throw MailError("The saved session could not be read.") }
        return try JSONDecoder().decode(MailServer.self, from: data)
    }

    static func save(_ server: MailServer) throws {
        let data = try JSONEncoder().encode(server)
        let status = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data, kSecAttrAccessible as String: accessibility] as CFDictionary
        )
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = accessibility
            try check(SecItemAdd(item as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    /// Background App Refresh (mail notifications, offline changes and sync) can run
    /// while the iPhone is locked, once it was unlocked after starting. The session
    /// stays on this device only.
    private static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    /// Moves a session saved by an earlier version to the background-readable class.
    static func allowBackgroundAccess() throws {
        let status = SecItemUpdate(
            query as CFDictionary, [kSecAttrAccessible as String: accessibility] as CFDictionary
        )
        if status != errSecItemNotFound { try check(status) }
    }

    static func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw MailError("The iPhone Keychain is unavailable (\(status)).")
        }
    }
}
