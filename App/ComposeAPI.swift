import CryptoKit
import Foundation

struct ComposeTarget: Identifiable {
    let id = UUID()
    let mode: String
    var messageID: String?
    var account: String?
    var draftID: String?
}

struct Draft: Decodable, Identifiable {
    let id: String
    let status: String
    let error: String?
    let attachments: [DraftAttachment]
    var fields: DraftFields

    enum CodingKeys: String, CodingKey { case id, status, error, attachments }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        status = try values.decode(String.self, forKey: .status)
        error = try values.decodeIfPresent(String.self, forKey: .error)
        attachments = try values.decode([DraftAttachment].self, forKey: .attachments)
        fields = try DraftFields(from: decoder)
    }

    var editable: Bool { ["draft", "failed"].contains(status) }
    /// Sent with an undo-send delay: the server can still return it to the drafts.
    var cancellable: Bool { status == "pending" }

    /// The newer draft a 409 conflict carries, if any.
    static func conflict(_ error: Error) -> Draft? {
        guard let failure = error as? MailError, failure.isConflict, let current = failure.current else { return nil }
        return try? MailServer.decode(Draft.self, from: current)
    }
}

/// A save, attachment or send refused because the server holds a newer draft version.
struct DraftConflict {
    let server: Draft
    let local: DraftFields

    /// The local edits rebased on the server version, for an explicit "keep my edits".
    var keepingLocal: DraftFields {
        var fields = local
        fields.version = server.fields.version
        return fields
    }

    /// Field names whose server value differs from the local edits.
    var changedFields: [String] {
        let pairs: [(String, Bool)] = [
            ("From", server.fields.account != local.account), ("To", server.fields.to != local.to),
            ("Cc", server.fields.cc != local.cc), ("Bcc", server.fields.bcc != local.bcc),
            ("Subject", server.fields.subject != local.subject), ("Message", server.fields.body != local.body),
            ("Format", server.fields.bodyFormat != local.bodyFormat)
        ]
        return pairs.filter { $0.1 }.map { $0.0 }
    }
}

struct DraftFields: Codable, Equatable {
    var version: UInt64
    var account: String?
    var to: String
    var cc: String
    var bcc: String
    var subject: String
    var body: String
    var bodyFormat: String
}

/// Merges a save response with edits typed while the save was in flight.
enum DraftSaveMerge {
    /// `draft` is what to show, `saved` is what the server now holds (so `draft != saved` means dirty).
    static func apply(sent: DraftFields, current: DraftFields, response: Draft) -> (draft: Draft, saved: DraftFields) {
        guard current != sent else { return (response, response.fields) }
        var merged = response
        merged.fields = current
        merged.fields.version = response.fields.version
        var saved = sent
        saved.version = response.fields.version
        return (merged, saved)
    }
}

struct DraftAttachment: Decodable, Identifiable {
    let index: Int
    let name: String
    var id: Int { index }
}

struct PreparedDraft: Decodable {
    let draft: Draft
    let warning: String?
}

struct Preflight: Decodable {
    struct Question: Decodable {
        let message: String
        let blocking: Bool?
        let confirmation: Bool
    }

    struct Identity: Decodable {
        let email: String
    }

    let version: UInt64
    let identity: Identity?
    let configVersion: String?
    let questions: [Question]
}

/// `GET /drafts/{id}/preview`: the draft as the recipient's client will render it.
struct DraftPreview: Decodable {
    let version: UInt64
    let text: String
    let html: String?
}

struct OutboxItem: Decodable, Identifiable {
    let id: String
    let to: String
    let subject: String
    let state: String
    let version: String
    let error: String?
}

struct RecoveryPage: Decodable {
    let items: [OutboxItem]
    let nextOffset: Int?
    let snapshotVersion: String?
}

private struct PrepareInput: Encodable {
    let messageId: String?
    let account: String?
}

private struct SendInput: Encodable {
    let version: UInt64
    let expectedConfigVersion: String?
    let confirmed: Bool
}

private struct RetryInput: Encodable {
    let expectedConfigVersion: String?
    let confirmed = true
    let expectState: String
    let expectVersion: String
}

/// What `GET /operations/{id}` proves about a durable compose request whose response was lost.
enum OperationOutcome<T: Decodable> {
    /// Accepted or running: ask again later.
    case pending
    /// Completed with a successful response.
    case completed(T)
    /// Completed with a stored client error: the request was refused as reported.
    case rejected(MailError)
    /// Needs review, failed with a server error, or unreadable: never assume either way.
    case unknown

    static func read(_ data: Data) -> OperationOutcome {
        guard let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let state = document["state"] as? String else { return .unknown }
        if ["accepted", "running"].contains(state) { return .pending }
        guard state == "succeeded" || state == "failed",
              let result = document["result"] as? [String: Any],
              let status = result["http_status"] as? Int else { return .unknown }
        let response = result["response"].flatMap { value -> Data? in
            guard JSONSerialization.isValidJSONObject(value) else { return nil }
            return try? JSONSerialization.data(withJSONObject: value)
        }
        if (200..<300).contains(status), let response, let value = try? MailServer.decode(T.self, from: response) {
            return .completed(value)
        }
        if (400..<500).contains(status) {
            return .rejected(response.flatMap { MailError.server($0, status: status) }
                ?? MailError("The server refused the request (HTTP \(status)).", status: status))
        }
        return .unknown
    }
}

struct DeliveryReceipt: Codable {
    let operationID: String
    let draftID: String
}

struct DeliveryReview {
    private let key: String

    init(origin: URL, login: String) {
        let identity = Data((origin.absoluteString + "\n" + login).utf8)
        let hash = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        key = "delivery-review." + hash
    }

    func receipt() throws -> DeliveryReceipt? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try JSONDecoder().decode(DeliveryReceipt.self, from: data)
    }

    func begin(draftID: String) throws -> DeliveryReceipt {
        guard try receipt() == nil else {
            throw MailError("Review the pending delivery in Outbox before sending another message.")
        }
        let receipt = DeliveryReceipt(operationID: UUID().uuidString.lowercased(), draftID: draftID)
        UserDefaults.standard.set(try JSONEncoder().encode(receipt), forKey: key)
        return receipt
    }

    func clear() { UserDefaults.standard.removeObject(forKey: key) }
}

extension MailServer {
    func deliveryReview() async throws -> DeliveryReview {
        struct Session: Decodable { let login: String }
        let session: Session = try await get(["session"])
        return DeliveryReview(origin: origin, login: session.login)
    }

    func prepare(_ target: ComposeTarget) async throws -> PreparedDraft {
        if let id = target.draftID { return PreparedDraft(draft: try await get(["drafts", id]), warning: nil) }
        return try await composeRequest(
            ["compose", target.mode], body: Self.json(PrepareInput(messageId: target.messageID, account: target.account))
        )
    }

    func saveDraft(_ draft: Draft) async throws -> Draft {
        try await composeRequest(["drafts", draft.id], method: "PUT", body: Self.json(draft.fields))
    }

    func preflight(_ draft: Draft) async throws -> Preflight {
        let (data, _) = try await request(["drafts", draft.id, "preflight"], method: "POST")
        let result = try Self.decode(Preflight.self, from: data)
        guard result.version == draft.fields.version else {
            throw MailError("The draft changed. Reopen and review it before sending.")
        }
        return result
    }

    func preview(_ draft: Draft) async throws -> DraftPreview {
        let result: DraftPreview = try await get(["drafts", draft.id, "preview"])
        guard result.version == draft.fields.version else {
            throw MailError("The draft changed. Open the preview again.")
        }
        return result
    }

    @MainActor func sendDraft(_ draft: Draft, preflight: Preflight) async throws -> Draft {
        let data = try Self.json(SendInput(
            version: preflight.version, expectedConfigVersion: preflight.configVersion, confirmed: true
        ))
        return try await deliveryRequest(["drafts", draft.id, "send"], draftID: draft.id, body: data)
    }

    @MainActor func retryDelivery(_ item: OutboxItem, preflight: Preflight) async throws -> Draft {
        let data = try Self.json(RetryInput(
            expectedConfigVersion: preflight.configVersion, expectState: item.state, expectVersion: item.version
        ))
        return try await deliveryRequest(["outbox", item.id, "retry"], draftID: item.id, body: data)
    }

    @MainActor private func deliveryRequest(_ path: [String], draftID: String, body: Data) async throws -> Draft {
        let review = try await deliveryReview()
        let receipt = try review.begin(draftID: draftID)
        do {
            let draft: Draft = try await composeRequest(path, body: body, id: receipt.operationID)
            review.clear()
            return draft
        } catch let failure as MailError where failure.status.map({ (400..<500).contains($0) }) == true {
            // A client error proves the server refused the delivery request.
            review.clear()
            throw failure
        } catch let failure as MailError where failure.expired {
            // `expired` is only built from an HTTP 401 of this request (MailServer.validate), which
            // proves the server refused it; a transport error never sets it.
            review.clear()
            throw failure
        } catch {
            throw MailError(
                "Delivery could not be confirmed and may already have happened. Open Outbox and review it before sending again. Reference \(receipt.operationID).",
                code: "delivery_unconfirmed"
            )
        }
    }

    func reconcile(_ receipt: DeliveryReceipt) async throws -> String {
        let state: String
        do {
            let operation: OperationStatus = try await get(["operations", receipt.operationID])
            state = operation.state
        } catch let failure as MailError where failure.status == 404 || failure.status == 410 {
            state = failure.status == 404 ? "not received by the server" : "record expired"
        }
        if ["accepted", "running"].contains(state) {
            throw MailError("The server is still processing this delivery. Check again in Outbox.")
        }
        do {
            let draft: Draft = try await get(["drafts", receipt.draftID])
            return "Request: \(state). Current delivery: \(draft.status). Check Sent if delivery is uncertain."
        } catch let failure as MailError where failure.status == 404 {
            return "Request: \(state). The draft is no longer on the server. Check Sent before writing it again."
        }
    }

    func savedDrafts() async throws -> [OutboxItem] {
        var entries: [OutboxItem] = []
        var offset = 0
        var version: String?
        repeat {
            var query = [URLQueryItem(name: "offset", value: String(offset))]
            if let version { query.append(.init(name: "expected_version", value: version)) }
            let (data, _) = try await request(["recovery"], query: query)
            let page = try Self.decode(RecoveryPage.self, from: data)
            entries += page.items.filter { $0.state == "recovery" }
            version = page.snapshotVersion
            guard let next = page.nextOffset else { return entries }
            guard next > offset, version != nil else { throw MailError("Invalid draft inventory page.") }
            offset = next
        } while true
    }

    func attach(_ url: URL, to draft: Draft) async throws -> Draft {
        let (data, mediaType) = try await Task.detached {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= 32 * 1024 * 1024 else { throw MailError("The attachment exceeds 32 MiB.") }
            let file = try Data(contentsOf: url)
            guard file.count <= 32 * 1024 * 1024 else { throw MailError("The attachment exceeds 32 MiB.") }
            let filename = url.lastPathComponent.unicodeScalars.filter {
                !CharacterSet.controlCharacters.contains($0) && $0 != "\"" && $0 != "\\"
            }
            let name = String(String.UnicodeScalarView(filename))
            let boundary = UUID().uuidString
            var data = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
            data.append(file)
            data.append(Data("\r\n--\(boundary)--\r\n".utf8))
            return (data, "multipart/form-data; boundary=\(boundary)")
        }.value
        return try await composeRequest(
            ["drafts", draft.id, "attachments"], query: versionQuery(draft), body: data, mediaType: mediaType
        )
    }

    func removeAttachment(_ index: Int, from draft: Draft) async throws -> Draft {
        try await composeRequest(["drafts", draft.id, "attachments", String(index)], query: versionQuery(draft), method: "DELETE")
    }

    func discardDraft(_ draft: Draft) async throws {
        let id = UUID().uuidString.lowercased()
        _ = try await request(
            ["drafts", draft.id], query: versionQuery(draft), method: "DELETE", headers: Self.operationHeaders(id)
        )
    }

    /// Returns a draft sent with an undo-send delay to the drafts. Only `pending` drafts qualify.
    func cancelQueued(_ draft: Draft) async throws -> Draft {
        try await composeRequest(["drafts", draft.id, "send"], query: versionQuery(draft), method: "DELETE")
    }

    private func versionQuery(_ draft: Draft) -> [URLQueryItem] {
        [.init(name: "version", value: String(draft.fields.version))]
    }

    private func composeRequest<T: Decodable>(
        _ path: [String], query: [URLQueryItem] = [], method: String = "POST",
        body: Data? = nil, mediaType: String? = nil, id: String = UUID().uuidString.lowercased()
    ) async throws -> T {
        var headers = Self.operationHeaders(id)
        if let mediaType { headers["Content-Type"] = mediaType }
        do {
            let (data, _) = try await request(path, query: query, method: method, body: body, headers: headers)
            return try Self.decode(T.self, from: data)
        } catch let failure as MailError where failure.expired || (failure.status.map { (400..<500).contains($0) } ?? false) {
            throw failure
        } catch {
            // The response was lost or the server failed: the side effect may have happened.
            // Read the durable operation record instead of submitting again.
            lookup: for attempt in 0..<4 {
                if attempt > 0 {
                    do { try await Task.sleep(for: .seconds(2)) } catch { break }
                }
                guard let record = try? await request(["operations", id]) else { continue }
                switch OperationOutcome<T>.read(record.0) {
                case .completed(let value): return value
                case .rejected(let failure): throw failure
                case .pending: continue
                case .unknown: break lookup
                }
            }
            throw MailError("The server operation could not be confirmed. Refresh drafts or Outbox before trying again. Reference \(id).")
        }
    }
}
