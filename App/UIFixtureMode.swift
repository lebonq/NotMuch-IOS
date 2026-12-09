#if DEBUG
import Foundation

/// Screenshot and UI-test mode: answers every API request from fixture JSON passed by the
/// UI test in `NOTMUCH_UI_FIXTURES`, so no server, credentials or real mail are involved.
/// Compiled only in Debug builds; release IPAs never contain it.
enum UIFixtureMode {
    static let environmentKey = "NOTMUCH_UI_FIXTURES"

    static var isActive: Bool { document != nil }

    /// A fixed fake session; the fixture protocol never sends it anywhere.
    static let server = MailServer(origin: URL(string: "https://fixtures.invalid")!, token: String(repeating: "f", count: 64))

    fileprivate static let document: [String: Any]? = {
        // NOTMUCH_UI_CONNECT=1 turns fixture mode off so the first-connection screen shows.
        guard ProcessInfo.processInfo.environment["NOTMUCH_UI_CONNECT"] != "1",
              let text = ProcessInfo.processInfo.environment[environmentKey] else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }()

    fileprivate static func route(method: String, path: String) -> [String: Any]? {
        guard let routes = document?["routes"] as? [String: [String: Any]] else { return nil }
        let parts = path.split(separator: "/").map(String.init)
        for (key, value) in routes {
            let pieces = key.split(separator: " ", maxSplits: 1).map(String.init)
            guard pieces.count == 2, pieces[0] == method else { continue }
            let expected = pieces[1].split(separator: "/").map(String.init)
            if expected.count == parts.count, zip(expected, parts).allSatisfy({ $0 == "*" || $0 == $1 }) {
                return value
            }
        }
        return nil
    }
}

final class UIFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { UIFixtureMode.isActive }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let path = url.path.hasPrefix("/api/v1") ? String(url.path.dropFirst(7)) : url.path
        let entry = UIFixtureMode.route(method: request.httpMethod ?? "GET", path: path)
        // `"unreachable": true` fails like a lost connection, so offline states can be captured.
        if entry?["unreachable"] as? Bool == true {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        var headers = ["X-Db-Revision": UIFixtureMode.document?["revision"] as? String ?? "fixture:1"]
        for (name, value) in entry?["headers"] as? [String: String] ?? [:] { headers[name] = value }
        let body: Data
        // `"status"` answers with that HTTP status, for server error states.
        var status = entry?["status"] as? Int ?? 200
        if entry?["sse"] as? Bool == true {
            headers["Content-Type"] = "text/event-stream"
            body = Data()
        } else if let html = entry?["html"] as? String {
            headers["Content-Type"] = "text/html; charset=utf-8"
            body = Data(html.utf8)
        } else if let entry, let json = entry["json"] {
            headers["Content-Type"] = "application/json"
            let answer = Self.metadataAnswer(for: request, fallback: json)
                ?? Self.actionAnswer(for: request, fallback: json)
                ?? Self.draftSaveAnswer(for: request, fallback: json) ?? json
            body = (try? JSONSerialization.data(withJSONObject: answer, options: [.fragmentsAllowed])) ?? Data()
        } else {
            status = 404
            headers["Content-Type"] = "application/json"
            body = Data(#"{"error":"No UI fixture for this request."}"#.utf8)
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        // An event stream stays open, as the server's does; other responses complete.
        if entry?["sse"] as? Bool != true { client?.urlProtocolDidFinishLoading(self) }
    }

    override func stopLoading() {}

    /// `POST /search/metadata` answers one entry per requested query, in request order, so the scope
    /// chips and mailbox counts line up with what the app asked. Unread-refined queries count 2 and
    /// attachment queries 1; the rest count 4. Requests without queries keep the fixture's static answer.
    private static func metadataAnswer(for request: URLRequest, fallback: Any) -> Any? {
        guard request.httpMethod == "POST", request.url?.path.hasSuffix("/search/metadata") == true,
              let data = requestBody(request),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let asked = object["queries"] as? [[String: Any]], !asked.isEmpty else { return nil }
        let queries: [[String: Any]] = asked.map { item in
            let query = item["query"] as? String ?? ""
            let unread = query.contains("is:unread")
            let total = unread ? 2 : (query.contains("tag:attachment") ? 1 : 4)
            return ["name": item["name"] as? String ?? "", "total": total, "unread": 2, "error": NSNull()]
        }
        var result = fallback as? [String: Any] ?? [:]
        result["queries"] = queries
        return result
    }

    /// `POST /actions/*` reports every requested id as updated and offers an undo token, so a
    /// swipe in a screenshot test shows the result toast.
    private static func actionAnswer(for request: URLRequest, fallback: Any) -> Any? {
        guard request.httpMethod == "POST", request.url?.path.contains("/actions/") == true,
              let data = requestBody(request),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ids = object["ids"] as? [String] else { return nil }
        var result = fallback as? [String: Any] ?? [:]
        result["updates"] = ids.map { ["id": $0, "errors": [String]()] as [String: Any] }
        return result
    }

    /// `PUT /drafts/*` (autosave) answers with the saved fields echoed back, so typing is kept.
    private static func draftSaveAnswer(for request: URLRequest, fallback: Any) -> Any? {
        guard request.httpMethod == "PUT", request.url?.path.contains("/drafts/") == true,
              let data = requestBody(request),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var result = fallback as? [String: Any] ?? [:]
        for (key, value) in fields { result[key] = value }
        return result
    }

    private static func requestBody(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
#endif
