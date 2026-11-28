import Foundation

/// What automatic download reads: keys, never records.
extension FeedLibraryStore {
    /// What one automatic download pass selects from, and the server library's pending releases (nil in a standalone
    /// library), from one read transaction: the feeds library-wide reads show (headers), and of their visible episodes only
    /// those a pass can act on, from their derived keys (`LibrarySchema21.keys`, also while the background fill runs): NEW
    /// (or the pending releases), queued and downloaded. Proportional to those collections; no episode record is read.
    public func automaticDownloadLibrary() throws -> (library: AutomaticDownloadPolicy.Library, releases: Set<Int64>?) {
        try database.transaction(write: false) {
            let releases: Set<Int64>? = isServerLibrary ? Set(try serverLedgerEntries(.pending).map(\.localID)) : nil
            return (try loadAutomaticDownloadLibrary(releases: releases), releases)
        }
    }

    /// `automaticDownloadLibrary()`'s library for the given releases, in the caller's read transaction.
    func loadAutomaticDownloadLibrary(releases: Set<Int64>?) throws -> AutomaticDownloadPolicy.Library {
        let feeds = try loadFeedHeaders(skippingPinnedRemovals: true)
        let columns = LibrarySchema21.keyColumns.map { "k.\($0)" }.joined(separator: ", ")
        var found: [Int64: EpisodeListKeys] = [:], order: [Int64] = []
        func add(_ rows: [[LibrarySQLValue]]) throws {
            for row in rows {
                let keys = try EpisodeListKeys(row: row)
                if found.updateValue(keys, forKey: keys.id) == nil { order.append(keys.id) }
            }
        }
        // Every input is a set built once, each episode a member of it: the episodes the fill has not reached are read once
        // per statement, whatever the number of releases or queued episodes.
        if let releases {
            let list = ContractJSON.array(releases.sorted().map(ContractJSON.integer)).canonicalText
            try add(database.rows(LibrarySchema21.keys { "SELECT \(columns) FROM \($0) k WHERE k.id IN (SELECT value FROM json_each(?1)) AND k.hidden = 0" }, [.text(list)]))
        } else {
            try add(database.rows(LibrarySchema21.keys { "SELECT \(columns) FROM \($0) k WHERE k.state = -1 AND k.hidden = 0" }))
        }
        try add(database.rows(LibrarySchema21.keys { "SELECT \(columns) FROM \($0) k WHERE k.downloaded = 1 AND k.hidden = 0" }))
        let shown = " AND " + LibraryVisibility.feedShown("k.feed_id")
        // In queue order: the position is the last column, after the keys.
        let queued = LibrarySchema21.keys {
            "SELECT \(columns), (SELECT q.position FROM queue q WHERE q.episode_id = k.id) FROM \($0) k WHERE k.id IN (SELECT episode_id FROM queue) AND k.hidden = 0\(shown)"
        }
            + " ORDER BY \(LibrarySchema21.keyColumns.count + 1)"
        let queue = try database.rows(queued).map { row in
            let keys = try EpisodeListKeys(row: Array(row.dropLast()))
            if found.updateValue(keys, forKey: keys.id) == nil { order.append(keys.id) }
            return keys.id
        }
        let episodes = order.compactMap { found[$0].map(AutomaticDownloadPolicy.Item.init) }
        return .init(feeds: feeds, episodes: episodes, queue: queue)
    }
}

extension FeedLibraryStore {
    /// Tests: `automaticDownloadLibrary()` with any release set, in one read.
    func automaticDownloadLibrary(releases: Set<Int64>?) throws -> AutomaticDownloadPolicy.Library {
        try database.transaction(write: false) { try loadAutomaticDownloadLibrary(releases: releases) }
    }
}
