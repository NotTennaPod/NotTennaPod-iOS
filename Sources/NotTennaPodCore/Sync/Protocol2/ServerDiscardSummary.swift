import Foundation

/// What Use the server's library would discard (PROTOCOL §17.9): this device's unsent changes, computed locally, grouped and
/// counted, at most five names per group, with the episodes and podcasts they touch; after a restore, also the actions that
/// can't be recovered either way (PROTOCOL §17.14). The confirmation shows it; the Synchronization log keeps it once discarded.
public struct ServerDiscardSummary: Equatable, Sendable {
    /// One unsent change: its fact's type and payload, with the podcast's title when it names one.
    public struct Change: Equatable, Sendable {
        /// The fact's op ID: what the discard covers.
        public var op: String
        public var type: String
        public var payload: ContractJSON
        public var podcastTitle: String?
        /// The fact's targets, `{entity, id}`: what the state difference report counts.
        public var targets: [ContractJSON]

        public init(op: String, type: String, payload: ContractJSON, podcastTitle: String? = nil, targets: [ContractJSON] = []) {
            self.op = op; self.type = type; self.payload = payload; self.podcastTitle = podcastTitle; self.targets = targets
        }
    }

    public enum Group: Equatable, Sendable {
        /// Subscribed to and unsubscribed from, by name (at most five of each).
        case subscriptions(subscribed: [String], unsubscribed: [String], more: Int)
        case favourites(added: Int, removed: Int)
        case queue(added: Int, removed: Int, reordered: Bool, cleared: Bool)
        /// Episodes whose played state or position changed.
        case playedAndPositions(episodes: Int)
        /// Listening the server hasn't received, in milliseconds.
        case listeningTime(Int64)
        case historyAndStatistics(historyCleared: Bool, historyRemoved: Int, historyRestored: Int, statisticsReset: Bool)
        /// Anything else (a podcast's settings, the queue policy, …).
        case other(Int)
    }

    /// The number of changes (every unsent fact).
    public var count: Int
    /// The changes the confirmation lists: exactly what Discard covers, never a set read again after the person confirmed.
    public var ops: Set<String>
    public var groups: [Group]
    /// The episodes and podcasts the changes touch: after switching, what may differ from what this device showed.
    public var episodes: Int
    public var podcasts: Int
    /// After a restore: the actions merging couldn't recover, listed apart (their log lines).
    public var unrecoverable: [String]

    public static let namesPerGroup = 5

    public init(_ changes: [Change], unrecoverable: [String] = []) {
        count = changes.count
        ops = Set(changes.map(\.op))
        self.unrecoverable = unrecoverable
        var subscribed: [String] = [], unsubscribed: [String] = [], more = 0
        var favouritesAdded = 0, favouritesRemoved = 0
        var queueAdded = 0, queueRemoved = 0, reordered = false, queueCleared = false
        var episodes: Set<String> = []
        var listening: [String: (low: Int64, high: Int64, started: Bool)] = [:]
        var cleared = false, removed = 0, restored = 0, reset = false, other = 0
        var touchedEpisodes: Set<String> = [], touchedPodcasts: Set<String> = []
        func name(_ change: Change) -> String { change.podcastTitle ?? change.payload["feed_url"]?.stringValue ?? "?" }
        for change in changes {
            for target in change.targets {
                guard let id = target["id"]?.stringValue else { continue }
                if target["entity"]?.stringValue == "episode" { touchedEpisodes.insert(id) }
                if target["entity"]?.stringValue == "podcast" { touchedPodcasts.insert(id) }
            }
            // A subscription the server hasn't seen has no podcast yet: its address stands for it.
            if change.type == "podcast.subscribe", let url = change.payload["feed_url"]?.stringValue { touchedPodcasts.insert(url) }
            let episode = change.payload["episode"]?["episode_id"]?.stringValue ?? change.payload["episode"]?["local_id"]?.stringValue
            switch change.type {
            case "podcast.subscribe":
                if subscribed.count < Self.namesPerGroup { subscribed.append(name(change)) } else { more += 1 }
            case "podcast.unsubscribe":
                if unsubscribed.count < Self.namesPerGroup { unsubscribed.append(name(change)) } else { more += 1 }
            case "favorite.set":
                if change.payload["on"]?.boolValue == true { favouritesAdded += 1 } else { favouritesRemoved += 1 }
            case "queue.add": queueAdded += 1
            case "queue.remove": queueRemoved += 1
            case "queue.clear": queueCleared = true
            case "queue.move", "queue.reorder", "queue.restore": reordered = true
            case "episode.mark_played", "episode.mark_unplayed", "episode.reset_position", "episode.restore_state", "episode.leave",
                 "session.finalize":
                episodes.insert(episode ?? "\(episodes.count)")
            case "session.start", "session.checkpoint", "session.end":
                // A session's contribution grows with each save: what the server hasn't received is its latest unsent one less
                // the first (all of it when its start is unsent too).
                guard let session = change.payload["session_id"]?.stringValue else { other += 1; continue }
                let contribution = change.payload["contribution"]?.integerValue
                var span = listening[session] ?? (low: .max, high: 0, started: false)
                if change.type == "session.start" { span.started = true }
                if let contribution { span.low = min(span.low, contribution); span.high = max(span.high, contribution) }
                listening[session] = span
            case "history.clear": cleared = true
            case "history.remove": removed += 1
            case "history.restore": restored += 1
            case "statistics.reset": reset = true
            default: other += 1
            }
        }
        var groups: [Group] = []
        if !subscribed.isEmpty || !unsubscribed.isEmpty { groups.append(.subscriptions(subscribed: subscribed, unsubscribed: unsubscribed, more: more)) }
        if favouritesAdded + favouritesRemoved > 0 { groups.append(.favourites(added: favouritesAdded, removed: favouritesRemoved)) }
        if queueAdded + queueRemoved > 0 || reordered || queueCleared {
            groups.append(.queue(added: queueAdded, removed: queueRemoved, reordered: reordered, cleared: queueCleared))
        }
        if !episodes.isEmpty { groups.append(.playedAndPositions(episodes: episodes.count)) }
        let time = listening.values.reduce(Int64(0)) { total, span in
            span.high == 0 ? total : total + (span.started ? span.high : span.high - min(span.low, span.high))
        }
        if time > 0 { groups.append(.listeningTime(time)) }
        if cleared || removed + restored > 0 || reset {
            groups.append(.historyAndStatistics(historyCleared: cleared, historyRemoved: removed, historyRestored: restored, statisticsReset: reset))
        }
        if other > 0 { groups.append(.other(other)) }
        self.groups = groups
        self.episodes = touchedEpisodes.count
        podcasts = touchedPodcasts.count
    }
}

extension ServerDiscardSummary {
    /// "Discard 23 changes?"
    public var title: String { "Discard \(ServerReconnection.changes(count))?" }

    /// The confirmation's message: what happens, then the grouped list, then what can't be recovered either way.
    public func message(device: String) -> String {
        var text = "These changes on this \(device) haven't reached the server. They'll be discarded and this \(device) will show the server's library."
        if !lines.isEmpty { text += "\n\n" + lines.joined(separator: "\n") }
        if !unrecoverable.isEmpty {
            text += "\n\nCan't be recovered either way:\n" + unrecoverable.joined(separator: "\n")
        }
        return text
    }

    /// The Synchronization log's entry once discarded, as the web words it: "2 changes made on this iPhone were discarded.
    /// After switching, 1 episode and 1 subscription differ from what this iPhone showed.", then the grouped list and what
    /// can't be recovered either way.
    public func logEntry(device: String) -> String {
        let episodeCount = episodes == 1 ? "1 episode" : "\(episodes) episodes"
        let subscriptionCount = podcasts == 1 ? "1 subscription" : "\(podcasts) subscriptions"
        let text = "\(ServerReconnection.changes(count)) made on this \(device) \(count == 1 ? "was" : "were") discarded. "
            + "After switching, \(episodeCount) and \(subscriptionCount) differ from what this \(device) showed."
        return ([text] + lines + unrecoverable).joined(separator: "\n")
    }

    /// One line per group (PROTOCOL §17.9): "Subscriptions: subscribed to A; unsubscribed from B", "Favourites: 3 added, 1
    /// removed", "Queue: 4 added, 2 removed, reordered", "Played and positions: 12 episodes", "Listening time: 4 h 10 min",
    /// "History and statistics: history cleared".
    public var lines: [String] {
        groups.map { group in
            switch group {
            case .subscriptions(let subscribed, let unsubscribed, let more):
                var parts = subscribed.map { "subscribed to \($0)" } + unsubscribed.map { "unsubscribed from \($0)" }
                if more > 0 { parts.append("\(more) more") }
                return "Subscriptions: " + parts.joined(separator: "; ")
            case .favourites(let added, let removed):
                return "Favourites: " + [added > 0 ? "\(added) added" : nil, removed > 0 ? "\(removed) removed" : nil].compactMap { $0 }.joined(separator: ", ")
            case .queue(let added, let removed, let reordered, let cleared):
                return "Queue: " + [cleared ? "cleared" : nil, added > 0 ? "\(added) added" : nil, removed > 0 ? "\(removed) removed" : nil,
                                    reordered ? "reordered" : nil]
                    .compactMap { $0 }.joined(separator: ", ")
            case .playedAndPositions(let episodes):
                return "Played and positions: \(episodes) \(episodes == 1 ? "episode" : "episodes")"
            case .listeningTime(let milliseconds):
                let minutes = milliseconds / 60_000
                return "Listening time: " + (minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) min" : "\(max(1, minutes)) min")
            case .historyAndStatistics(let cleared, let removed, let restored, let reset):
                return "History and statistics: " + [cleared ? "history cleared" : nil,
                                                     removed > 0 ? "\(removed) removed from history" : nil,
                                                     restored > 0 ? "\(restored) put back in history" : nil,
                                                     reset ? "statistics reset" : nil].compactMap { $0 }.joined(separator: ", ")
            case .other(let count):
                return "Other: \(ServerReconnection.changes(count))"
            }
        }
    }
}
