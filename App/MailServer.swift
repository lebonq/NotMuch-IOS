import Foundation
import Security

struct MailServer: Codable {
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

    func recentMessages() async throws -> MailPage {
        var components = URLComponents()
        components.path = "/api/v1/search"
        components.queryItems = [
            .init(name: "q", value: "*"), .init(name: "size", value: "20"),
            .init(name: "page", value: "0"), .init(name: "threaded", value: "false"),
            .init(name: "order", value: "date"), .init(name: "reverse", value: "false")
        ]
        guard let url = components.url(relativeTo: origin) else {
            throw MailError("The inbox URL could not be created.")
        }
        var request = URLRequest(url: url)
        request.setValue("\(Self.cookieName)=\(token)", forHTTPHeaderField: "Cookie")
        let (data, response) = try await Self.send(request)
        if response.statusCode == 401 { throw MailError("Your session expired. Pair with the server again.", expired: true) }
        guard response.statusCode == 200 else { throw Self.responseError(response.statusCode) }
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(MailPage.self, from: data)
        } catch {
            throw MailError("The server returned an inbox response this app could not read.")
        }
    }

    func conversation(id: String) async throws -> MailConversation {
        let pathCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard !id.isEmpty, id != ".", id != "..",
              let encoded = id.addingPercentEncoding(withAllowedCharacters: pathCharacters) else {
            throw MailError("This conversation has an invalid ID.")
        }
        var components = URLComponents()
        components.percentEncodedPath = "/api/v1/threads/" + encoded
        guard let url = components.url(relativeTo: origin) else {
            throw MailError("The conversation URL could not be created.")
        }
        var request = URLRequest(url: url)
        request.setValue("\(Self.cookieName)=\(token)", forHTTPHeaderField: "Cookie")
        let (data, response) = try await Self.send(request)
        if response.statusCode == 401 {
            throw MailError("Your session expired. Go back and refresh to pair again.", expired: true)
        }
        if response.statusCode == 404 { throw MailError("This conversation is no longer available.") }
        guard response.statusCode == 200 else { throw Self.responseError(response.statusCode) }
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(MailConversation.self, from: data)
        } catch {
            throw MailError("The server returned a conversation this app could not read.")
        }
    }

    func tagColors() async throws -> [String: String] {
        var request = URLRequest(url: origin.appending(path: "api/v1/preferences"))
        request.setValue("\(Self.cookieName)=\(token)", forHTTPHeaderField: "Cookie")
        let (data, response) = try await Self.send(request)
        guard response.statusCode == 200 else { throw Self.responseError(response.statusCode) }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let preferences = try decoder.decode(TagPreferences.self, from: data)
        return preferences.tagColors ?? preferences.customTags ?? [:]
    }

    private static let transport: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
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
        case 403: return MailError("The server denied access. Check that your iPhone is connected to Tailscale with an allowed login.")
        default: return MailError("The server returned HTTP \(status).")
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

private struct TagPreferences: Decodable {
    let tagColors: [String: String]?
    let customTags: [String: String]?
}

struct MailPage: Decodable {
    let skipped: Int
    let messages: [MailSummary]
}

struct MailSummary: Decodable, Identifiable {
    let id: String
    let threadId: String
    let subject: String
    let sender: String
    let senderName: String
    let date: String?
    let tags: [String]
}

struct MailConversation: Decodable {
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

    var id: String { summary.id }

    private enum CodingKeys: String, CodingKey {
        case body, foldedBody, hiddenLines, details
    }

    init(from decoder: Decoder) throws {
        summary = try MailSummary(from: decoder)
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        body = try fields.decode(String.self, forKey: .body)
        foldedBody = try fields.decode(String.self, forKey: .foldedBody)
        hiddenLines = try fields.decode(Int.self, forKey: .hiddenLines)
        details = try fields.decode(MailDetails.self, forKey: .details)
    }
}

struct MailDetails: Decodable {
    let to: [String]
    let cc: [String]
    let bodyError: String?
    let attachments: [MailAttachment]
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

    init(_ message: String, expired: Bool = false) {
        self.message = message
        self.expired = expired
    }

    var errorDescription: String? { message }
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
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = item as? Data else { throw MailError("The saved session could not be read.") }
        return try JSONDecoder().decode(MailServer.self, from: data)
    }

    static func save(_ server: MailServer) throws {
        let data = try JSONEncoder().encode(server)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            try check(SecItemAdd(item as CFDictionary, nil))
        } else {
            try check(status)
        }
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
