import Foundation
@testable import NotTennaPodCore

enum HarnessError: Error, CustomStringConvertible {
    case server(String)
    case http(Int, String)
    var description: String {
        switch self {
        case .server(let message): message
        case .http(let status, let body): "HTTP \(status): \(body)"
        }
    }
}

/// JSON requests to the server with protocol JSON bodies (canonical, so facts keep their exact bytes).
struct NTPClient: Sendable {
    let base: URL
    var token: String?

    func send(_ method: String, _ path: String, _ body: ContractJSON? = nil, origin: Bool = false) async throws -> ContractJSON {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("1", forHTTPHeaderField: "NotTennaPod-Protocol")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try body.canonicalData()
        }
        if origin { request.setValue(base.absoluteString, forHTTPHeaderField: "Origin") }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw HarnessError.http(status, String(decoding: data, as: UTF8.self)) }
        return try ContractJSON.decode(data)
    }
}

/// An account on the server and an installation signed in to it.
struct NTPInstallation: Sendable {
    let client: NTPClient
    let installID: String
    let accountID: String
    let namespace: String

    /// An attach snapshot: its head cursor and every record, keyed by `entity/id/field_group`.
    func attachSnapshot() async throws -> (head: String, records: [String: ContractJSON]) {
        var records: [String: ContractJSON] = [:]
        var page: String?
        var head = ""
        repeat {
            var body: ContractObject = ["mode": "attach", "install_id": .string(installID), "acked_install_seq": 0]
            if let page { body["page"] = .string(page) }
            let answer = try await client.send("POST", "v1/snapshot", .object(body))
            head = answer["head"]?.stringValue ?? head
            for item in answer["items"]?.arrayValue ?? [] {
                guard item["item_part"] == nil else { throw HarnessError.server("a framed snapshot item") }
                if let record = item["record"], record["tombstone"] == nil,
                   let entity = record["entity"]?.stringValue, let id = record["id"]?.stringValue, let group = record["field_group"]?.stringValue {
                    records["\(entity)/\(id)/\(group)"] = record["value"]
                }
            }
            page = answer["has_more"]?.boolValue == true ? answer["next"]?.stringValue : nil
        } while page != nil
        return (head, records)
    }
}
