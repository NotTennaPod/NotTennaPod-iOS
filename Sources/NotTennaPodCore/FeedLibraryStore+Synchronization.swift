import Foundation

/// Episode actions exchanged with the synchronization service.
extension FeedLibraryStore {
    /// Apply remote listening state without echoing sync actions, deleting files,
    /// fabricating listening statistics or triggering queue auto-download.
    @discardableResult
    public func applySynchronizationEpisodes(_ actions: [SynchronizationEpisodeAction], epoch: UUID,
                                             smartMarkAsPlayedSeconds: Int32 = 30) throws -> [Int64] {
        try Task.checkCancellation()
        return try write(.local) {
            _ = try requireSynchronization(epoch)
            let local = try synchronizationQueue().compactMap { change -> SynchronizationEpisodeAction? in
                if case .episode(let action) = change.value { action } else { nil }
            }
            let selected = SynchronizationActionPolicy.remoteOverridingLocal(actions, local: local)
            var queue = try loadQueue(), changed: [Int64] = []
            // The lowest-ID episode for each exact GUID and media URL, built once: matching each remote action by
            // scanning and decoding the library would take minutes on a first sync of a long history. Each action's GUID (or,
            // without a valid one, media URL) is matched by its key index, every action in one statement
            // (`LibrarySchema21.keys`, also while the background fill runs). Each value is a member of the actions' set,
            // built once: the unfilled episodes are read once per kind, whatever the number of actions.
            var byGUID: [[UInt16]: (id: Int64, feedID: Int64)] = [:], byURL: [[UInt16]: (id: Int64, feedID: Int64)] = [:]
            if !selected.isEmpty {
                let guids = selected.compactMap { SynchronizationActionPolicy.validGUID($0.guid) }
                let urls = selected.filter { SynchronizationActionPolicy.validGUID($0.guid) == nil }.map(\.episode)
                func list(_ values: [String]) -> LibrarySQLValue { .text(ContractJSON.array(values.map(ContractJSON.string)).canonicalText) }
                let matches = LibrarySchema21.keys {
                    "SELECT 'g' AS kind, k.guid AS value, k.id AS id, k.feed_id AS feed_id FROM \($0) k WHERE k.guid IN (SELECT value FROM json_each(?1)) AND k.hidden = 0"
                        + " UNION ALL SELECT 'u', k.media_url, k.id, k.feed_id FROM \($0) k WHERE k.media_url IN (SELECT value FROM json_each(?2)) AND k.hidden = 0"
                }
                // The lowest ID of each value; its feed is that row's (SQLite takes a bare column from the min row).
                for row in try database.rows("SELECT kind, value, min(id), feed_id FROM (\(matches)) GROUP BY kind, value", [list(guids), list(urls)]) {
                    guard let value = row[1].text, let id = row[2].integer, let feed = row[3].integer else { continue }
                    if row[0].text == "g" { byGUID[Array(value.utf16)] = (id, feed) } else { byURL[Array(value.utf16)] = (id, feed) }
                }
            }
            for action in selected {
                // Malformed wire positions and Java overflow must not create a
                // negative persisted playback position. No media is touched.
                let milliseconds = Int64(action.position) * 1_000
                guard milliseconds >= 0, milliseconds <= Int64(Int32.max) else { continue }
                let guid = SynchronizationActionPolicy.validGUID(action.guid)
                // A valid GUID matches only by GUID; otherwise the media URL is matched.
                let match = guid.map { byGUID[Array($0.utf16)] } ?? byURL[Array(action.episode.utf16)]
                guard let match, var episode = try loadEpisode(match.id), let media = episode.details.media else { continue }
                let id = match.id, feedID = match.feedID
                episode.userState.positionMilliseconds = Int32(milliseconds)
                if milliseconds > 0, episode.userState.playState == .new { episode.userState.playState = .unplayed }
                if media.durationMilliseconds > 0, milliseconds >= Int64(media.durationMilliseconds) - Int64(smartMarkAsPlayedSeconds) * 1_000 {
                    episode.userState.playState = .played
                    episode.userState.positionMilliseconds = 0
                    queue.removeAll { $0.id == id }
                }
                try saveEpisode(episode, feedID: feedID, explicitStateIntent: true)
                changed.append(id)
            }
            try saveQueue(queue)
            try Task.checkCancellation()
            return changed
        }
    }

    /// Source first sync appends a PLAY action for every subscribed played media
    /// item after applying remote changes. Queue IDs identify only persisted work.
    public func synchronizationEpisodeUpload(epoch: UUID, now: Date = Date()) throws
        -> (ids: [Int64], actions: [SynchronizationEpisodeAction]) {
        try database.transaction(write: false) {
            let state = try requireSynchronization(epoch)
            let queued = try synchronizationQueue().filter { $0.value.phase == .episodes }
            var actions = queued.compactMap { change -> SynchronizationEpisodeAction? in
                if case .episode(let action) = change.value { action } else { nil }
            }
            if state.episodeTimestamp == 0 {
                let feeds = try loadFeeds().filter { $0.subscriptionState == .subscribed }
                var items: [(LibraryFeed, LibraryEpisode)] = []
                for feed in feeds {
                    for episode in feed.episodes where episode.userState.playState == .played && episode.details.media != nil {
                        items.append((feed, episode))
                    }
                }
                items.sort { ($0.1.details.publicationDate ?? .distantPast) > ($1.1.details.publicationDate ?? .distantPast) }
                for (feed, episode) in items {
                    guard let media = episode.details.media, let url = media.url else { continue }
                    let seconds = media.durationMilliseconds / 1_000
                    actions.append(.init(podcast: feed.source, episode: url, guid: episode.details.identifier,
                        action: .play, timestamp: now, started: seconds, position: seconds, total: seconds))
                }
            }
            return (queued.map(\.id), actions)
        }
    }
}
