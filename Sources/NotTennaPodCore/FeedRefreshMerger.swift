import CryptoKit
import Foundation

public struct FeedRefreshOptions: Sendable {
    public var now: Date
    public var refreshAttempt: Date
    public var timeZone: TimeZone
    public var pageNumber = 0
    public var validator: String?
    public var isLocalFeed = false
    public var removeUnlistedItems = false
    public var globalNewEpisodesAction: NewEpisodesAction = .inbox
    public var globalAutoDownload = false

    public init(now: Date = Date(), timeZone: TimeZone = .current) {
        self.now = now
        self.refreshAttempt = now
        self.timeZone = timeZone
    }
}

public struct FeedRefreshResult: Equatable, Sendable {
    public enum Duplicate: Equatable, Codable, Sendable {
        case repeatedEpisode(ignored: ParsedEpisode, canonical: ParsedEpisode)
        case changedIdentifier(previous: ParsedEpisode, replacement: ParsedEpisode, episodeID: Int64)
    }

    public struct CompletedEpisodeSync: Equatable, Codable, Sendable {
        public var episodeID: Int64
        public var identifier: String?
        public var mediaURL: String?
        public var totalSeconds: Int32
    }

    public var feed: LibraryFeed
    public var queueEpisodeIDs: [Int64]
    public var removedEpisodes: [LibraryEpisode]
    public var duplicates: [Duplicate]
    public var completedEpisodeSync: [CompletedEpisodeSync]
    /// A server library's refresh: each kept item's local episode → its index in the record-level parse.
    var serverItems: [Int64: Int] = [:]
    /// A reconciling merge's state after it (`FeedReconciliation`): the flags and keys the store writes.
    var reconciliation: FeedReconciliation?
    /// The refresh was identical to the feed's last applied one: only its header was written, and
    /// `feed` holds the header alone (no episodes).
    public var itemsUnchanged = false
}

extension FeedRefreshResult.Duplicate {
    /// Source `FeedDatabaseWriter`'s Download log reason for a repaired duplicate (English there too), shown as the
    /// entry's technical details: what happened, then title, ID and media URL of both episodes.
    public var detail: String {
        switch self {
        case .repeatedEpisode(let ignored, let canonical):
            "The podcast host appears to have added the same episode twice. "
                + "NotTennaPod still refreshed the feed and attempted to repair it."
                + "\n\nOriginal episode:\n" + Self.details(ignored)
                + "\n\nSecond episode that is also in the feed:\n" + Self.details(canonical)
        case .changedIdentifier(let previous, let replacement, _):
            "The podcast host changed the ID of an existing episode instead of just "
                + "updating the episode itself. NotTennaPod still refreshed the feed and "
                + "attempted to repair it."
                + "\n\nOriginal episode:\n" + Self.details(previous)
                + "\n\nNow the feed contains:\n" + Self.details(replacement)
        }
    }

    /// Source `duplicateEpisodeDetails`: Java string concatenation writes a missing value as `null`.
    private static func details(_ episode: ParsedEpisode) -> String {
        "Title: " + (episode.title ?? "null") + "\nID: " + (episode.identifier ?? "null")
            + (episode.media.map { "\nURL: " + ($0.url ?? "null") } ?? "")
    }

    /// Only what the Download log shows of each episode (title, ID, media URL), for the stored log row.
    var logged: Self {
        func trimmed(_ episode: ParsedEpisode) -> ParsedEpisode {
            ParsedEpisode(identifier: episode.identifier, title: episode.title,
                          media: episode.media.map { ParsedMedia(url: $0.url, size: 0) })
        }
        return switch self {
        case .repeatedEpisode(let ignored, let canonical): .repeatedEpisode(ignored: trimmed(ignored), canonical: trimmed(canonical))
        case .changedIdentifier(let previous, let replacement, let id):
            .changedIdentifier(previous: trimmed(previous), replacement: trimmed(replacement), episodeID: id)
        }
    }
}

public enum FeedRefreshMerger {
    public static func merge(_ incoming: ParsedFeed, into saved: LibraryFeed,
                             options: FeedRefreshOptions = FeedRefreshOptions(),
                             allocateEpisodeID: () throws -> Int64) rethrows -> FeedRefreshResult {
        var feed = saved
        feed.updateMetadata(incoming, options: options)
        var episodes = saved.episodes.map(RefreshEpisode.init)
        let incomingEpisodes = sorted(incoming.episodes).map {
            RefreshEpisode(LibraryEpisode(id: 0, details: $0))
        }
        let incomingPool = EpisodeDuplicatePool(incomingEpisodes, timeZone: options.timeZone)
        let savedPool = EpisodeDuplicatePool(episodes, timeZone: options.timeZone)
        let priorMostRecent = saved.episodes.compactMap(\.details.publicationDate)
            .filter { $0 > Date(timeIntervalSince1970: 0) }.max() ?? options.now
        var queue: [RefreshEpisode] = []
        var duplicates: [FeedRefreshResult.Duplicate] = []
        var sync: [FeedRefreshResult.CompletedEpisodeSync] = []

        for (index, candidate) in incomingEpisodes.enumerated() {
            let item = candidate.value.details
            if !options.isLocalFeed, let duplicate = incomingPool.guess(item), duplicate !== candidate {
                duplicates.append(.repeatedEpisode(ignored: item, canonical: duplicate.value.details))
                continue
            }
            var previous = savedPool.findByID(item)
            if previous == nil && !options.isLocalFeed, let duplicate = savedPool.guess(item) {
                duplicates.append(.changedIdentifier(previous: duplicate.value.details,
                                                     replacement: item, episodeID: duplicate.value.id))
                duplicate.value.details.identifier = item.identifier
                if duplicate.value.userState.playState == .played,
                   let media = duplicate.value.details.media, saved.subscriptionState != .notSubscribed {
                    sync.append(.init(episodeID: duplicate.value.id, identifier: item.identifier,
                                      mediaURL: media.url, totalSeconds: media.durationMilliseconds / 1_000))
                }
                previous = duplicate
            }
            if let previous {
                previous.value.update(from: item)
            } else {
                candidate.value.id = try allocateEpisodeID()
                episodes.insert(candidate, at: min(index, episodes.count))
                savedPool.add(candidate)
                markNew(candidate, saved: saved, options: options, priorMostRecent: priorMostRecent, queue: &queue)
            }
        }

        var removed: [LibraryEpisode] = []
        if options.removeUnlistedItems {
            episodes.removeAll { episode in
                guard incomingPool.findByID(episode.value.details) == nil else { return false }
                removed.append(episode.value)
                return true
            }
        }
        for episode in episodes {
            if episode.value.details.publicationDate == nil { episode.value.details.publicationDate = options.now }
            if episode.value.details.chapters != nil { episode.value.hasStoredChapters = true }
        }
        feed.episodes = episodes.map(\.value)
        return FeedRefreshResult(feed: feed, queueEpisodeIDs: queue.map(\.value.id), removedEpisodes: removed,
                                 duplicates: duplicates, completedEpisodeSync: sync)
    }

    /// A new episode, as Android's new-episode handling decides: new when the feed is subscribed and the episode is
    /// dated no earlier than its newest stored one (or not dated), into the Inbox or the queue as the feed says.
    private static func markNew(_ candidate: RefreshEpisode, saved: LibraryFeed, options: FeedRefreshOptions,
                                priorMostRecent: Date, queue: inout [RefreshEpisode]) {
        let item = candidate.value.details
        guard saved.subscriptionState == .subscribed,
              item.publicationDate == nil || item.publicationDate! >= priorMostRecent else { return }
        var action = saved.newEpisodesAction == .global ? options.globalNewEpisodesAction : saved.newEpisodesAction
        if !options.isLocalFeed && (saved.autoDownload == .enabled || (saved.autoDownload == .global && options.globalAutoDownload)) {
            action = .inbox
        }
        switch action {
        case .inbox: candidate.value.userState.playState = .new
        case .queue: queue.append(candidate)
        case .global, .nothing: break
        }
    }

    public static func insert(_ incoming: ParsedFeed, feedID: Int64, source: String,
                              options: FeedRefreshOptions = FeedRefreshOptions(),
                              allocateEpisodeID: () throws -> Int64) rethrows -> LibraryFeed {
        let episodes = try incoming.episodes.map { item in
            var episode = item
            if episode.publicationDate == nil { episode.publicationDate = options.now }
            return LibraryEpisode(id: try allocateEpisodeID(), details: episode, hasStoredChapters: episode.chapters != nil)
        }
        var feed = LibraryFeed(id: feedID, source: source, metadata: incoming, episodes: episodes)
        feed.pageNumber = options.pageNumber
        feed.validator = options.validator
        feed.lastRefreshAttempt = options.refreshAttempt
        return feed
    }

    private static func sorted(_ episodes: [ParsedEpisode]) -> [ParsedEpisode] {
        sortedOrder(episodes).map { episodes[$0] }
    }

    /// The items' positions in the order Android merges them: undated first, then newest first, ties in feed order.
    private static func sortedOrder(_ episodes: [ParsedEpisode]) -> [Int] {
        episodes.enumerated().sorted { lhs, rhs in
            switch (lhs.element.publicationDate, rhs.element.publicationDate) {
            case (nil, nil): return lhs.offset < rhs.offset
            case (nil, _): return true
            case (_, nil): return false
            case (let lhsDate?, let rhsDate?):
                return lhsDate == rhsDate ? lhs.offset < rhs.offset : lhsDate > rhsDate
            }
        }.map(\.offset)
    }
}

/// A standalone feed's upgrade reconciliation state (schema 24): an episode an earlier version stored without a
/// GUID is identified by a title that version's parser made, which today's parse may make otherwise.
/// Such rows are *flagged* (`legacy_parse_episodes`) until a merge identifies them by positive evidence; each row the
/// reconciliation identifies or holds keeps an *encounter key* (`episode_encounter_keys`): the digest of the item last
/// merged into it, and whether it was held conservatively. A feed with neither merges by Android's rule alone.
public struct FeedReconciliation: Equatable, Sendable {
    public struct Key: Equatable, Sendable {
        /// SHA-256 of the item's canonical encoding (`FeedRefreshMerger.encounterKey`).
        public var content: Data
        /// Inserted conservatively (a held item), rather than identified.
        public var conservative: Bool
    }

    public var flagged: Set<Int64> = []
    public var keys: [Int64: Key] = [:]
    /// Rows another table names as acted on (the queue, playback, downloads, swipe undo, statistics); a row whose user
    /// state differs from a fresh one is protected too.
    public var protected: Set<Int64> = []

    public init(flagged: Set<Int64> = [], keys: [Int64: Key] = [:], protected: Set<Int64> = []) {
        self.flagged = flagged; self.keys = keys; self.protected = protected
    }

    /// Whether the feed reconciles: it has a flagged or a keyed row.
    public var isActive: Bool { !flagged.isEmpty || !keys.isEmpty }
}

extension FeedRefreshMerger {
    /// An item's encounter key: SHA-256 of its canonical encoding (sorted keys, as the store encodes records).
    static func encounterKey(_ item: ParsedEpisode) -> Data {
        Data(SHA256.hash(data: (try? FeedLibraryStore.encodeRecord(item)) ?? Data()))
    }

    /// The merge of a feed that reconciles: metadata moves onto a stored row only on positive identity.
    /// Android's in-feed duplicate check first; then **pass 1**, reservations over the whole page, each kind of evidence
    /// before the next (GUID; encounter key; enclosure URL, a flagged row first; an eligible title that one item has,
    /// with a link choosing only among the rows that title makes eligible); then **pass 2**, every other item in feed
    /// order, never taking a reserved or flagged row: a GUID by Android's rule; an enclosure no flagged row ambiguously
    /// shares is a new episode (never a row without it); a text-only item is new on proof (in text reconciliation, an
    /// eligible title no row has), collapses onto an ordinary unkeyed row by Android's title rule (outside text
    /// reconciliation), reuses a slot (a conservative row nobody acted on, with its title), or is held in a conservative
    /// row (when keyed rows have its title, or in text reconciliation), else is new. A held row is never new.
    static func reconcile(_ incoming: ParsedFeed, into saved: LibraryFeed, options: FeedRefreshOptions, eligible: [Bool],
                          state: FeedReconciliation, allocateEpisodeID: () throws -> Int64) throws -> FeedRefreshResult {
        var feed = saved
        feed.updateMetadata(incoming, options: options)
        var episodes = saved.episodes.map(RefreshEpisode.init)
        let order = sortedOrder(incoming.episodes)
        let items = order.map { incoming.episodes[$0] }
        let eligibleItems = order.map { $0 < eligible.count && eligible[$0] }
        let itemKeys = items.map(encounterKey)
        let candidates = items.map { RefreshEpisode(LibraryEpisode(id: 0, details: $0)) }
        let incomingPool = EpisodeDuplicatePool(candidates, timeZone: options.timeZone)
        var flagged = state.flagged, keys = state.keys
        let savedPool = EpisodeDuplicatePool(episodes.filter { !flagged.contains($0.value.id) }, timeZone: options.timeZone)
        let priorMostRecent = saved.episodes.compactMap(\.details.publicationDate)
            .filter { $0 > Date(timeIntervalSince1970: 0) }.max() ?? options.now
        var queue: [RefreshEpisode] = []
        var duplicates: [FeedRefreshResult.Duplicate] = []
        var sync: [FeedRefreshResult.CompletedEpisodeSync] = []

        func units(_ text: String?) -> [UInt16]? { text.flatMap { $0.isEmpty ? nil : Array($0.utf16) } }
        func same(_ lhs: String?, _ rhs: String?) -> Bool {
            guard let lhs, let rhs else { return false }
            return lhs.utf16.elementsEqual(rhs.utf16)
        }
        func hasGUID(_ item: ParsedEpisode) -> Bool { !(item.identifier ?? "").isEmpty }
        func enclosure(_ item: ParsedEpisode) -> [UInt16]? { units(item.media?.url) }

        // Android's in-feed duplicate check, unchanged.
        var kept: [Int] = []
        for (index, candidate) in candidates.enumerated() {
            if let duplicate = incomingPool.guess(candidate.value.details), duplicate !== candidate {
                duplicates.append(.repeatedEpisode(ignored: candidate.value.details, canonical: duplicate.value.details))
                continue
            }
            kept.append(index)
        }

        var reserved = Set<ObjectIdentifier>()
        var assigned: [Int: RefreshEpisode] = [:]
        func isReserved(_ row: RefreshEpisode) -> Bool { reserved.contains(ObjectIdentifier(row)) }
        func reserve(_ index: Int, _ row: RefreshEpisode) {
            assigned[index] = row
            reserved.insert(ObjectIdentifier(row))
        }
        // The stored rows by key, by enclosure (flagged and ordinary apart) and by title, in row order.
        var byKey: [Data: [RefreshEpisode]] = [:], flaggedByURL: [[UInt16]: [RefreshEpisode]] = [:]
        var ordinaryByURL: [[UInt16]: [RefreshEpisode]] = [:], byTitle: [[UInt16]: [RefreshEpisode]] = [:]
        for row in episodes {
            let details = row.value.details
            if let key = keys[row.value.id] { byKey[key.content, default: []].append(row) }
            if let url = enclosure(details) {
                if flagged.contains(row.value.id) { flaggedByURL[url, default: []].append(row) } else { ordinaryByURL[url, default: []].append(row) }
            }
            if let title = units(details.title), !hasGUID(details) { byTitle[title, default: []].append(row) }
        }

        // Pass 1, reservations: positive identity only, each kind of evidence over the whole page before the next.
        for index in kept where hasGUID(items[index]) {
            if let row = savedPool.findByID(items[index], skip: isReserved) { reserve(index, row) }
        }
        for index in kept where assigned[index] == nil && !hasGUID(items[index]) {
            if let row = byKey[itemKeys[index]]?.first(where: { !isReserved($0) }) { reserve(index, row) }
        }
        for index in kept where assigned[index] == nil && !hasGUID(items[index]) {
            guard let url = enclosure(items[index]) else { continue }
            let shared = (flaggedByURL[url] ?? []).filter { !isReserved($0) }
            if shared.count == 1 {
                reserve(index, shared[0])
            } else if shared.count > 1 {
                let titled = shared.filter { same($0.value.details.title, items[index].title) }
                if titled.count == 1 { reserve(index, titled[0]) }
            } else if let row = ordinaryByURL[url]?.first(where: { !isReserved($0) }) {
                reserve(index, row)
            }
        }
        var unreservedTitles: [[UInt16]: Int] = [:]
        for index in kept where assigned[index] == nil {
            if let title = units(items[index].title) { unreservedTitles[title, default: 0] += 1 }
        }
        let feedLink = incoming.link ?? saved.metadata.link
        for index in kept where assigned[index] == nil && !hasGUID(items[index]) && enclosure(items[index]) == nil && eligibleItems[index] {
            guard let title = units(items[index].title), unreservedTitles[title] == 1 else { continue }
            let rows = (byTitle[title] ?? []).filter { !isReserved($0) }
            guard !rows.isEmpty, rows.allSatisfy({ enclosure($0.value.details) == nil }) else { continue }
            if rows.count == 1 {
                reserve(index, rows[0])
            } else if let link = items[index].link, !link.isEmpty, !same(link, feedLink) {
                // A link only chooses among the rows the title made eligible.
                let linked = rows.filter { same($0.value.details.link, link) }
                if linked.count == 1 { reserve(index, linked[0]) }
            }
        }
        // Reserved rows take the item's values; a flagged one is identified (its flag clears, it is keyed); a keyed one's
        // key is rewritten.
        for index in kept {
            guard let row = assigned[index] else { continue }
            let id = row.value.id
            row.value.update(from: items[index])
            if flagged.remove(id) != nil {
                keys[id] = .init(content: itemKeys[index], conservative: false)
            } else if let key = keys[id] {
                keys[id] = .init(content: itemKeys[index], conservative: key.conservative)
            }
        }

        // Pass 2, every other item in feed order, never taking a reserved or flagged row (flagged rows are not in the
        // ordinary pool).
        let textReconciliation = episodes.contains { flagged.contains($0.value.id) && enclosure($0.value.details) == nil }
        func isProtected(_ row: RefreshEpisode) -> Bool {
            row.value.userState != EpisodeUserState() || state.protected.contains(row.value.id)
        }
        func insert(_ index: Int) throws -> RefreshEpisode {
            let candidate = candidates[index]
            candidate.value.id = try allocateEpisodeID()
            episodes.insert(candidate, at: min(index, episodes.count))
            savedPool.add(candidate)
            return candidate
        }
        func insertNew(_ index: Int) throws {
            markNew(try insert(index), saved: saved, options: options, priorMostRecent: priorMostRecent, queue: &queue)
        }
        func hold(_ index: Int) throws {
            let row = try insert(index)
            keys[row.value.id] = .init(content: itemKeys[index], conservative: true)
            reserved.insert(ObjectIdentifier(row))
        }
        for index in kept where assigned[index] == nil {
            let item = items[index]
            if hasGUID(item) {
                // Android's changed-GUID repair (pass 1 found no row with the GUID), with the enclosure rule.
                if let duplicate = savedPool.guess(item, skip: isReserved) {
                    duplicates.append(.changedIdentifier(previous: duplicate.value.details, replacement: item, episodeID: duplicate.value.id))
                    duplicate.value.details.identifier = item.identifier
                    if duplicate.value.userState.playState == .played,
                       let media = duplicate.value.details.media, saved.subscriptionState != .notSubscribed {
                        sync.append(.init(episodeID: duplicate.value.id, identifier: item.identifier,
                                          mediaURL: media.url, totalSeconds: media.durationMilliseconds / 1_000))
                    }
                    duplicate.value.update(from: item)
                    if let key = keys[duplicate.value.id] {
                        keys[duplicate.value.id] = .init(content: itemKeys[index], conservative: key.conservative)
                    }
                } else {
                    try insertNew(index)
                }
                continue
            }
            if let url = enclosure(item) {
                // Flagged rows share the enclosure and pass 1 could not tell them apart: held. Otherwise a new enclosure
                // is a new episode (pass 1 took any row with it), never a row without one.
                if flaggedByURL[url]?.contains(where: { flagged.contains($0.value.id) && !isReserved($0) }) == true { try hold(index) }
                else { try insertNew(index) }
                continue
            }
            let title = item.title
            if textReconciliation, eligibleItems[index], !episodes.contains(where: { same($0.value.details.title, title) }) {
                try insertNew(index)  // proof of newness: its legacy row would carry this title
            } else if !textReconciliation,
                      let row = savedPool.findByID(item, skip: { isReserved($0) || keys[$0.value.id] != nil }) {
                row.value.update(from: item)  // Android's title collapse among ordinary rows; it moves no audio
            } else if let slot = episodes.first(where: {
                !isReserved($0) && keys[$0.value.id]?.conservative == true && !isProtected($0) && same($0.value.details.title, title)
            }) {
                slot.value.update(from: item)
                keys[slot.value.id] = .init(content: itemKeys[index], conservative: true)
                reserved.insert(ObjectIdentifier(slot))
            } else if textReconciliation || episodes.contains(where: { keys[$0.value.id] != nil && same($0.value.details.title, title) }) {
                try hold(index)
            } else {
                try insertNew(index)
            }
        }

        for episode in episodes {
            if episode.value.details.publicationDate == nil { episode.value.details.publicationDate = options.now }
            if episode.value.details.chapters != nil { episode.value.hasStoredChapters = true }
        }
        feed.episodes = episodes.map(\.value)
        var result = FeedRefreshResult(feed: feed, queueEpisodeIDs: queue.map(\.value.id), removedEpisodes: [],
                                       duplicates: duplicates, completedEpisodeSync: sync)
        result.reconciliation = FeedReconciliation(flagged: flagged, keys: keys, protected: state.protected)
        return result
    }
}
