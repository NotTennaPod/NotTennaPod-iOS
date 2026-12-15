import Foundation

/// A protocol-2 `state` snapshot (PROTOCOL §17.11): the device's checks before it applies one, and what applying it does
/// to its records, causal frontier and queue keys. A full snapshot replaces the records; a delta changes them by its items.
/// Either way the frontier and queue keys become the snapshot's, so nothing the device writes next depends on a node of a
/// timeline the server no longer holds.
enum ServerStateSnapshot {
    /// The order of item kinds (PROTOCOL §17.11): records and removals by key, frontier pages, queue keys, the evidence,
    /// then the floor last.
    private static let stage: [String: Int] = [
        "record": 0, "record_removed": 0, "frontier": 1, "queue_key": 2,
        "accepted": 3, "rejected": 3, "decision": 3, "seal": 3, "cut_coverage": 3, "floor": 5,
    ]

    /// What a device holds that a snapshot changes.
    struct Replica: Equatable, Sendable {
        var records: [ServerRecordKey: ContractJSON]
        var frontier: [String]
        var queueKeys: [ContractJSON]

        init(records: [ServerRecordKey: ContractJSON] = [:], frontier: [String] = [], queueKeys: [ContractJSON] = []) {
            self.records = records; self.frontier = frontier; self.queueKeys = queueKeys
        }
    }

    /// Refuses a snapshot whose manifest does not cover its items, or whose items are out of §17.11's order: records and
    /// removals strictly by key, frontier pages of 1 to 4,096 IDs, queue keys, evidence, and one floor last.
    static func check(_ items: [ContractJSON], manifest: ContractJSON) throws {
        guard manifest["item_count"]?.integerValue == Int64(items.count),
              manifest["snapshot_digest"]?.stringValue == ContractHex.encode(try ContractHash.chainDigest(items)) else {
            throw ServerSnapshotError.verificationFailed
        }
        var current = -1
        var lastKey: ServerRecordKey?
        for (index, item) in items.enumerated() {
            guard let object = item.objectValue, object.count == 1, let kind = object.names.first, let body = object[kind],
                  let rank = stage[kind] else { throw ServerSnapshotError.invalidSnapshot("an item of an unknown kind") }
            guard rank >= current, kind != "floor" || index == items.count - 1 else {
                throw ServerSnapshotError.invalidSnapshot("items out of order")
            }
            current = rank
            if rank == 0 {
                guard let key = ServerRecordKey(body) else { throw ServerSnapshotError.invalidSnapshot("a record without its key") }
                if let lastKey, !(lastKey < key) { throw ServerSnapshotError.invalidSnapshot("records out of order") }
                lastKey = key
            }
            if kind == "frontier" {
                guard let page = body.arrayValue, (1...ServerProtocol2.maxFrontierPage).contains(page.count) else {
                    throw ServerSnapshotError.invalidSnapshot("a frontier page holds 1 to 4,096 IDs")
                }
            }
        }
        guard items.last?["floor"] != nil else { throw ServerSnapshotError.invalidSnapshot("a snapshot ends with its floor") }
    }

    /// The replica once a checked snapshot is applied over `replica`: a delta changes its records by the items (a
    /// `{record}` sets one, a `{record_removed}` removes one); a full snapshot replaces them. The frontier and queue keys
    /// become the snapshot's.
    static func apply(_ items: [ContractJSON], delta: Bool, over replica: Replica) -> Replica {
        var result = Replica(records: delta ? replica.records : [:])
        for item in items {
            if let record = item["record"], let key = ServerRecordKey(record) {
                result.records[key] = record
            } else if let removed = item["record_removed"], let key = ServerRecordKey(removed) {
                result.records[key] = nil
            } else if let page = item["frontier"]?.arrayValue {
                result.frontier += page.compactMap(\.stringValue)
            } else if let key = item["queue_key"] {
                result.queueKeys.append(key)
            }
        }
        result.frontier.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        return result
    }

    /// The record keys a delta carried (records and removals): what the device records at the delta's head for a later fork
    /// (PROTOCOL §17.11, "What a snapshot leaves the device for a later fork").
    static func keys(_ items: [ContractJSON]) -> [ServerRecordKey] {
        items.compactMap { ServerRecordKey($0["record"] ?? $0["record_removed"] ?? .null) }
    }
}

extension ServerRecordKey {
    /// The key of a record or a `record_removed` body `{entity, id, field_group, …}`.
    init?(_ body: ContractJSON) {
        guard let entity = body["entity"]?.stringValue, let id = body["id"]?.stringValue,
              let group = body["field_group"]?.stringValue else { return nil }
        self.init(entity: entity, id: id, fieldGroup: group)
    }

    var json: ContractJSON { ["entity": .string(entity), "id": .string(id), "field_group": .string(fieldGroup)] }
}
